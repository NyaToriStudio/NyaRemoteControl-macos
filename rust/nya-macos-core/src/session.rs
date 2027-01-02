//! One remote control session, owned by Swift through an opaque C FFI handle.
//! Runs its QUIC/TCP network tasks on a dedicated Tokio runtime while Swift
//! threads pull video frames, audio datagrams and JSON events and push input.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use crossbeam_channel::{bounded, unbounded, Receiver, RecvTimeoutError, Sender};
use nya_proto::frame::VideoFrameHeader;
use nya_proto::pb::{self, control_msg::Msg};
use nya_transport::Identity;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::mpsc;

use crate::config::SharedFolder;
use crate::gate::{Admit, MultiSlotGate};

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct StartConfig {
    pub address: String,
    pub addresses: Vec<String>,
    pub client_name: String,
    pub fingerprint: String,
    pub pairing_code: String,
    pub mode: String,
    pub display: u32,
    pub bitrate_kbps: u32,
    pub unlimited_bitrate: bool,
    pub bitrate_policy: String,
    pub max_fps: u32,
    pub encoder: String,
    pub codec: String,
    pub chroma: String,
    pub audio: bool,
    pub clipboard: bool,
    pub hdr: bool,
    pub multi_window: bool,
    pub vd_count: u32,
    pub physical_off: bool,
    pub block_input: bool,
    pub vd_width: u32,
    pub vd_height: u32,
    pub vd_scale_percent: u32,
    pub transport: String,
    pub route_mode: String,
    pub preferred_relay: String,
    pub last_direct_addr: String,
    pub relays: Vec<nya_transport::RelayNodeConfig>,
    pub video_transport: String,
    pub shared_folders: Vec<SharedFolder>,
    pub has_hevc: bool,
    pub has_av1: bool,
    pub has_444: bool,
    pub has_10bit: bool,
}

impl Default for StartConfig {
    fn default() -> Self {
        Self {
            address: String::new(),
            addresses: Vec::new(),
            client_name: crate::config::computer_name(),
            fingerprint: String::new(),
            pairing_code: String::new(),
            mode: "office".into(),
            display: 0,
            bitrate_kbps: 0,
            unlimited_bitrate: false,
            bitrate_policy: "auto".into(),
            max_fps: 60,
            encoder: "auto".into(),
            codec: "auto".into(),
            chroma: "auto".into(),
            audio: true,
            clipboard: true,
            hdr: false,
            multi_window: false,
            vd_count: 0,
            physical_off: false,
            block_input: false,
            vd_width: 1920,
            vd_height: 1080,
            vd_scale_percent: 0,
            transport: "auto".into(),
            route_mode: "auto".into(),
            preferred_relay: String::new(),
            last_direct_addr: String::new(),
            relays: Vec::new(),
            video_transport: "auto".into(),
            shared_folders: Vec::new(),
            has_hevc: true,
            has_av1: false,
            has_444: false,
            has_10bit: true,
        }
    }
}

pub enum NetCmd {
    Input(pb::InputMsg),
    Control(pb::ControlMsg),
    SwitchDisplay { slot: u32, display_id: u32 },
    StopStream(u32),
    SetDisplaySetup {
        vd_count: u32,
        physical_off: bool,
        block_input: bool,
        vd_width: u32,
        vd_height: u32,
        scale_percent: u32,
    },
    SetBitratePolicy(String),
    SetTransport(String),
    SetRoute {
        route_mode: String,
        preferred_relay: String,
    },
    ClientStats {
        decode_ms_p50: f32,
        render_ms_p50: f32,
        frames_dropped: u32,
        fps: u32,
    },
    Mic(Vec<u8>),
    SendTextClipboard(String),
    SendImage(Vec<u8>),
    SendFiles(Vec<PathBuf>),
    OfferFiles(Vec<PathBuf>),
    RequestFiles { transfer_id: u64, for_paste: bool },
    SetShares(nya_transport::folders::Shares),
    CancelTransfer(u64),
    Quit,
}

pub fn ctl(m: Msg) -> pb::ControlMsg {
    pb::ControlMsg { msg: Some(m) }
}

pub struct VideoOut {
    pub slot: u32,
    pub hdr: bool,
    pub header: VideoFrameHeader,
    pub buf: Vec<u8>,
    pub offset: usize,
}

impl VideoOut {
    pub fn payload(&self) -> &[u8] {
        &self.buf[self.offset..]
    }
}

const VIDEO_QUEUE: usize = 24;
const AUDIO_QUEUE: usize = 64;

pub struct Shared {
    events: Sender<Value>,
    video: Sender<VideoOut>,
    audio: Sender<Vec<u8>>,
    gate: Mutex<MultiSlotGate>,
    slot_hdr: Mutex<HashMap<u32, bool>>,
    pub cmds: mpsc::UnboundedSender<NetCmd>,
    pair_reply: Mutex<Option<std::sync::mpsc::Sender<Option<String>>>>,
    verify_reply: Mutex<Option<std::sync::mpsc::Sender<bool>>>,
    pub shares: Mutex<Arc<nya_transport::folders::Shares>>,
    pub pending_offers: Mutex<HashMap<u64, Vec<nya_transport::files::Item>>>,
    pub incoming_clip: nya_transport::clipfiles::Incoming,
    clip_progress: Mutex<HashMap<u64, (u64, u64, String)>>,
    paste_waiters: Mutex<HashMap<u64, Vec<std::sync::mpsc::Sender<bool>>>>,
    dgram_stats: Mutex<nya_transport::videodgram::DgramStats>,
    next_transfer_id: std::sync::atomic::AtomicU64,
}

impl Shared {
    pub fn record_dgram_stats(&self, s: nya_transport::videodgram::DgramStats) {
        let mut g = self.dgram_stats.lock().unwrap();
        g.shards_received = g.shards_received.saturating_add(s.shards_received);
        g.shards_lost = g.shards_lost.saturating_add(s.shards_lost);
        g.frames_completed = g.frames_completed.saturating_add(s.frames_completed);
        g.frames_recovered = g.frames_recovered.saturating_add(s.frames_recovered);
        g.frames_lost = g.frames_lost.saturating_add(s.frames_lost);
    }

    pub fn take_dgram_stats(&self) -> nya_transport::videodgram::DgramStats {
        std::mem::take(&mut *self.dgram_stats.lock().unwrap())
    }

    pub fn alloc_transfer_id(&self) -> u64 {
        self.next_transfer_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    }
    pub fn emit(&self, ev: Value) {
        let _ = self.events.send(ev);
    }

    pub fn control(&self, m: Msg) {
        let _ = self.cmds.send(NetCmd::Control(ctl(m)));
    }

    pub fn set_slot_hdr(&self, slot: u32, hdr: bool) {
        self.slot_hdr.lock().unwrap().insert(slot, hdr);
    }

    pub fn deliver_video(&self, slot: u32, stream_id: u64, buf: Vec<u8>) {
        let (header, offset) = match VideoFrameHeader::parse(&buf) {
            Ok((h, payload)) => (h, buf.len() - payload.len()),
            Err(e) => {
                tracing::warn!("bad video frame: {e}");
                return;
            }
        };
        let now = Instant::now();
        let admit = self.gate.lock().unwrap().admit(slot, stream_id, &header, now);
        match admit {
            Admit::Pass => {
                let hdr = self.slot_hdr.lock().unwrap().get(&slot).copied().unwrap_or(false);
                if self.video.try_send(VideoOut { slot, hdr, header, buf, offset }).is_err() {
                    if self.gate.lock().unwrap().lost(slot, now) {
                        self.control(Msg::RequestKeyframe(pb::RequestKeyframe { slot }));
                    }
                }
            }
            Admit::Drop => {}
            Admit::DropAndRequestKeyframe => {
                self.control(Msg::RequestKeyframe(pb::RequestKeyframe { slot }));
            }
        }
    }

    pub fn deliver_audio(&self, pkt: Vec<u8>) {
        let _ = self.audio.try_send(pkt);
    }

    pub async fn ask_pairing_code(&self, label: &str) -> Option<String> {
        let (tx, rx) = std::sync::mpsc::channel();
        *self.pair_reply.lock().unwrap() = Some(tx);
        self.emit(json!({ "type": "need_pairing_code", "label": label }));
        tokio::task::spawn_blocking(move || rx.recv().ok().flatten())
            .await
            .ok()
            .flatten()
    }

    pub fn submit_pairing_code(&self, code: Option<String>) {
        if let Some(tx) = self.pair_reply.lock().unwrap().take() {
            let _ = tx.send(code);
        }
    }

    pub async fn ask_verify_fingerprint(&self, label: &str, fp: &str) -> bool {
        let (tx, rx) = std::sync::mpsc::channel();
        *self.verify_reply.lock().unwrap() = Some(tx);
        self.emit(json!({ "type": "verify_fingerprint", "label": label, "fingerprint": fp }));
        tokio::task::spawn_blocking(move || rx.recv().unwrap_or(false))
            .await
            .unwrap_or(false)
    }

    pub fn submit_verify(&self, accept: bool) {
        if let Some(tx) = self.verify_reply.lock().unwrap().take() {
            let _ = tx.send(accept);
        }
    }

    pub fn paste_cache_dir() -> PathBuf {
        let dir = std::env::temp_dir().join("nyaremote-client-clipcache");
        let _ = std::fs::create_dir_all(&dir);
        let prune_dir = dir.clone();
        std::thread::spawn(move || nya_transport::files::prune_cache(&prune_dir));
        dir
    }

    /// Register a remote `FileOffer` into the lazy paste cache without requesting any bytes yet,
    /// returning the top-level target paths for `NSPasteboardItemDataProvider`.
    pub fn register_remote_offer(&self, offer: &pb::FileOffer) -> Vec<String> {
        let cache = Self::paste_cache_dir();
        self.incoming_clip.register(offer, &cache);
        let total_bytes: u64 = offer
            .files
            .iter()
            .filter(|f| !f.is_dir)
            .map(|f| f.size)
            .sum();
        let file_count = offer.files.iter().filter(|f| !f.is_dir).count();
        let first_name = offer
            .files
            .iter()
            .find(|f| !f.is_dir)
            .or_else(|| offer.files.first())
            .map(|f| f.name.clone())
            .unwrap_or_else(|| "文件".into());
        let label = if file_count > 1 {
            format!("{first_name} 等 {file_count} 个文件")
        } else {
            first_name
        };
        {
            let mut prog = self.clip_progress.lock().unwrap();
            if prog.len() >= 32 {
                if let Some(oldest) = prog.keys().min().copied() {
                    prog.remove(&oldest);
                }
            }
            prog.insert(offer.transfer_id, (total_bytes, 0, label));
        }
        let offer_root = cache.join(format!("{:016x}", offer.transfer_id));
        nya_transport::files::top_level(
            &offer_root,
            offer.files.iter().map(|f| {
                if f.path.is_empty() {
                    f.name.clone()
                } else {
                    f.path.clone()
                }
            }),
        )
        .into_iter()
        .map(|p| p.to_string_lossy().into_owned())
        .collect()
    }

    pub fn clip_progress_add(&self, transfer_id: u64, delta: u64) -> (u64, u64) {
        let mut prog = self.clip_progress.lock().unwrap();
        if let Some(entry) = prog.get_mut(&transfer_id) {
            entry.1 = entry.1.saturating_add(delta);
            (entry.1, entry.0)
        } else {
            (delta, 0)
        }
    }

    pub fn clip_progress_finish(&self, transfer_id: u64) -> (u64, u64, String) {
        self.clip_progress
            .lock()
            .unwrap()
            .remove(&transfer_id)
            .map(|(total, done, label)| (done, total, label))
            .unwrap_or_else(|| (0, 0, "文件".into()))
    }

    /// Synchronously request and wait for a promised clipboard file offer when macOS actually pastes.
    pub fn fetch_clipboard_offer(&self, transfer_id: u64, timeout: Duration) -> bool {
        use nya_transport::clipfiles::Paste;
        let rx = match self.incoming_clip.paste(transfer_id) {
            Paste::Ready(_) => return true,
            Paste::Failed(_) | Paste::Unknown => return false,
            Paste::Request => {
                if let Some(entry) = self.clip_progress.lock().unwrap().get_mut(&transfer_id) {
                    entry.1 = 0;
                    self.emit(json!({
                        "type": "file_progress",
                        "transfer_id": transfer_id,
                        "direction": "recv",
                        "name": entry.2,
                        "done": 0,
                        "total": entry.0,
                        "finished": false,
                        "ok": true,
                    }));
                }
                let (tx, rx) = std::sync::mpsc::channel();
                self.paste_waiters
                    .lock()
                    .unwrap()
                    .entry(transfer_id)
                    .or_default()
                    .push(tx);
                let _ = self.cmds.send(NetCmd::RequestFiles {
                    transfer_id,
                    for_paste: true,
                });
                rx
            }
            Paste::Wait => {
                let (tx, rx) = std::sync::mpsc::channel();
                self.paste_waiters
                    .lock()
                    .unwrap()
                    .entry(transfer_id)
                    .or_default()
                    .push(tx);
                rx
            }
        };
        rx.recv_timeout(timeout).unwrap_or(false)
    }

    pub fn notify_paste_waiters(&self, transfer_id: u64, ok: bool) {
        if let Some(waiters) = self.paste_waiters.lock().unwrap().remove(&transfer_id) {
            for w in waiters {
                let _ = w.send(ok);
            }
        }
    }

    pub fn fail_all_paste_waiters(&self, reason: &str) {
        for tid in self.incoming_clip.fail_all(reason) {
            self.notify_paste_waiters(tid, false);
        }
        let mut all = self.paste_waiters.lock().unwrap();
        for (_, waiters) in all.drain() {
            for w in waiters {
                let _ = w.send(false);
            }
        }
    }
}

pub enum Next<T> {
    Item(T),
    Timeout,
    Closed,
}

pub struct Session {
    pub shared: Arc<Shared>,
    events_rx: Receiver<Value>,
    video_rx: Receiver<VideoOut>,
    audio_rx: Receiver<Vec<u8>>,
    putback_video: Mutex<Option<VideoOut>>,
    pub mic_seq: std::sync::atomic::AtomicU32,
    _runtime: tokio::runtime::Runtime,
}

impl Session {
    pub fn start(data_dir: &Path, cfg: StartConfig) -> Result<Self> {
        std::fs::create_dir_all(data_dir)?;
        let identity = Identity::load_or_create(data_dir).context("loading client identity")?;

        let (events_tx, events_rx) = unbounded();
        let (video_tx, video_rx) = bounded(VIDEO_QUEUE);
        let (audio_tx, audio_rx) = bounded(AUDIO_QUEUE);
        let (cmd_tx, cmd_rx) = mpsc::unbounded_channel();

        let initial_shares = build_shares(&cfg.shared_folders);
        let shared = Arc::new(Shared {
            events: events_tx,
            video: video_tx,
            audio: audio_tx,
            gate: Mutex::new(MultiSlotGate::default()),
            slot_hdr: Mutex::new(HashMap::new()),
            cmds: cmd_tx,
            pair_reply: Mutex::new(None),
            verify_reply: Mutex::new(None),
            shares: Mutex::new(Arc::new(initial_shares)),
            pending_offers: Mutex::new(HashMap::new()),
            incoming_clip: nya_transport::clipfiles::Incoming::default(),
            clip_progress: Mutex::new(HashMap::new()),
            paste_waiters: Mutex::new(HashMap::new()),
            dgram_stats: Mutex::new(nya_transport::videodgram::DgramStats::default()),
            next_transfer_id: std::sync::atomic::AtomicU64::new(1),
        });

        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .context("creating tokio runtime")?;

        let net_shared = shared.clone();
        let dir = data_dir.to_path_buf();
        runtime.spawn(async move {
            crate::net::run(dir, identity, cfg, net_shared, cmd_rx).await;
        });

        Ok(Self {
            shared,
            events_rx,
            video_rx,
            audio_rx,
            putback_video: Mutex::new(None),
            mic_seq: std::sync::atomic::AtomicU32::new(1),
            _runtime: runtime,
        })
    }

    pub fn stop(&self) {
        self.shared.submit_pairing_code(None);
        self.shared.submit_verify(false);
        self.shared.fail_all_paste_waiters("会话已结束");
        let _ = self.shared.cmds.send(NetCmd::Quit);
    }

    pub fn poll_event(&self, timeout: Duration) -> Next<Value> {
        match self.events_rx.recv_timeout(timeout) {
            Ok(v) => Next::Item(v),
            Err(RecvTimeoutError::Timeout) => Next::Timeout,
            Err(RecvTimeoutError::Disconnected) => Next::Closed,
        }
    }

    pub fn next_video(&self, timeout: Duration) -> Next<VideoOut> {
        if let Some(v) = self.putback_video.lock().unwrap().take() {
            return Next::Item(v);
        }
        match self.video_rx.recv_timeout(timeout) {
            Ok(v) => Next::Item(v),
            Err(RecvTimeoutError::Timeout) => Next::Timeout,
            Err(RecvTimeoutError::Disconnected) => Next::Closed,
        }
    }

    pub fn put_back_video(&self, v: VideoOut) {
        *self.putback_video.lock().unwrap() = Some(v);
    }

    pub fn next_audio(&self, timeout: Duration) -> Next<Vec<u8>> {
        match self.audio_rx.recv_timeout(timeout) {
            Ok(a) => Next::Item(a),
            Err(RecvTimeoutError::Timeout) => Next::Timeout,
            Err(RecvTimeoutError::Disconnected) => Next::Closed,
        }
    }
}

pub fn build_shares(folders: &[SharedFolder]) -> nya_transport::folders::Shares {
    let entries = folders
        .iter()
        .map(|f| nya_transport::folders::Share {
            name: f.name.clone(),
            root: PathBuf::from(&f.path),
            read_only: f.read_only,
        })
        .collect();
    nya_transport::folders::Shares(entries)
}
