//! NyaRemoteControl macOS Host Daemon core library.
//!
//! Owns the QUIC (UDP + QUIC-over-TCP) server, pairing store, control Unix
//! socket, multi-client session hub, ABR + Reed-Solomon FEC video datagrams,
//! hardware cursor stream, ServerStats reporting, and binary Unix socket bridge
//! to `nya-host-agent`.

pub mod abr;
pub mod print_spool;
pub mod transfer;
pub mod webdav_mount;

use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use nya_host_core::install::{console_user_uid, is_root};
use nya_host_core::invite::build_invite_json;
use nya_host_core::update::{
    self as gh, Outcome as UpdateOutcome, Release as UpdateRelease, UpdateChannel, UpdateInfo,
};
use nya_host_core::{agent_tag, HostConfig, PairedClient, PairedStore, RecentEvent};
use nya_proto::frame::{datagram_type, stream_type, VideoFrameHeader};
use nya_proto::framing::{encode_msg, expect_msg, read_msg, read_varint, write_msg, write_varint};
use nya_proto::negotiate::{negotiate, LocalVersion};
use nya_proto::pb::{self, control_msg::Msg, cursor_msg, input_msg::Ev};
use nya_proto::{
    now_us, stream_priority, INLINE_CLIPBOARD_TEXT_MAX, LEGACY_CLIPBOARD_TEXT_MAX, MAX_MESSAGE_LEN,
    PROTO_MAJOR, PROTO_MINOR, RELAY_LEGACY_CLIPBOARD_TEXT_MAX,
};
use nya_transport::identity::{peer_fingerprint, Identity};
use nya_transport::pairing::{self, PairingKey, Transcript};
use nya_transport::relay_host::{HostRelayAgent, HostRelaySettings};
use nya_transport::{clipfiles, filechan, files, tcptunnel, videodgram, MuxUdpSocket, PathKind};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{broadcast, mpsc, watch, Mutex};

const MAX_RECENT_EVENTS: usize = 50;

#[derive(Clone)]
pub struct AgentVideoFrame {
    pub slot: u8,
    pub width: u16,
    pub height: u16,
    pub codec: u8,
    pub chroma: u8,
    pub flags: u16,
    pub capture_ts_us: u64,
    pub capture_us: u32,
    pub encode_us: u32,
    pub payload: Vec<u8>,
}

pub struct DaemonOptions {
    pub data_dir: PathBuf,
    pub control_sock: PathBuf,
    pub agent_sock: PathBuf,
    pub bind_override: Option<SocketAddr>,
}

#[derive(Clone)]
struct ActiveClient {
    id: u64,
    fingerprint: String,
    name: String,
    version: String,
    remote_addr: String,
    since_unix: u64,
    controlling: bool,
    multi_client_capable: bool,
    large_text_capable: bool,
    ctl_tx: mpsc::UnboundedSender<pb::ControlMsg>,
    file_link: Arc<files::FileLink>,
    kick_tx: mpsc::UnboundedSender<String>,
}

#[derive(Clone, Default)]
struct AgentInfo {
    session_type: String,
    uid: u32,
    downloads_dir: String,
    screen_recording: bool,
    accessibility: bool,
    av1_hw: bool,
    stream_desc: String,
}

struct DaemonState {
    data_dir: PathBuf,
    cfg: HostConfig,
    paired: PairedStore,
    identity: Identity,
    fingerprint: String,
    listen: String,
    listen_error: String,
    next_conn_id: u64,
    next_stream_id: u64,
    clients_connected: Vec<ActiveClient>,
    recent: VecDeque<RecentEvent>,
    agent_tx: Option<mpsc::UnboundedSender<(u8, Vec<u8>)>>,
    agent_info: Option<AgentInfo>,
    video_tx: broadcast::Sender<AgentVideoFrame>,
    audio_tx: broadcast::Sender<(u64, Vec<u8>)>,
    cursor_tx: broadcast::Sender<pb::CursorMsg>,
    cursor_shapes: HashMap<u32, pb::CursorShape>,
    last_cursor_state: Option<pb::CursorState>,
    last_caret_states: HashMap<u32, pb::CaretState>,
    displays: Vec<pb::DisplayInfo>,
    file_expected: Arc<filechan::Expected>,
    transfer_hub: Arc<transfer::TransferHub>,
    relay_agent: Option<HostRelayAgent>,
    update_info: UpdateInfo,
    update_release: Option<UpdateRelease>,
    update_wake: Arc<tokio::sync::Notify>,
}

impl DaemonState {
    fn push_event(&mut self, kind: &str, text: impl Into<String>) {
        let text = text.into();
        tracing::info!("[event:{kind}] {text}");
        self.recent.push_front(RecentEvent {
            unix: now_us() / 1_000_000,
            kind: kind.to_owned(),
            text,
        });
        while self.recent.len() > MAX_RECENT_EVENTS {
            self.recent.pop_back();
        }
    }

    fn operator(&self) -> Option<&ActiveClient> {
        self.clients_connected.iter().find(|c| c.controlling)
    }

    fn viewers(&self) -> Vec<&ActiveClient> {
        self.clients_connected.iter().filter(|c| !c.controlling).collect()
    }

    fn broadcast_roles(&self) {
        let controller_name = self.operator().map(|c| c.name.clone()).unwrap_or_default();
        let viewer_names: Vec<String> = self.viewers().into_iter().map(|c| c.name.clone()).collect();
        for c in &self.clients_connected {
            if c.multi_client_capable {
                let _ = c.ctl_tx.send(pb::ControlMsg {
                    msg: Some(Msg::SessionRole(pb::SessionRole {
                        controlling: c.controlling,
                        controller: controller_name.clone(),
                        viewers: viewer_names.clone(),
                    })),
                });
            }
        }
    }

    fn broadcast_displays(&self) {
        let msg = pb::ControlMsg {
            msg: Some(Msg::DisplayChanged(pb::DisplayChanged {
                displays: self.displays.clone(),
            })),
        };
        for c in &self.clients_connected {
            let _ = c.ctl_tx.send(msg.clone());
        }
    }

    fn build_gpus(&self) -> Vec<pb::GpuInfo> {
        let av1 = self.agent_info.as_ref().is_some_and(|a| a.av1_hw);
        let mut encoders = vec![
            pb::CodecCap {
                codec: pb::Codec::H264 as i32,
                chroma: pb::Chroma::Yuv420 as i32,
                max_width: 4096,
                max_height: 4096,
                hardware: true,
                ten_bit: false,
            },
            pb::CodecCap {
                codec: pb::Codec::Hevc as i32,
                chroma: pb::Chroma::Yuv420 as i32,
                max_width: 8192,
                max_height: 8192,
                hardware: true,
                ten_bit: true,
            },
            pb::CodecCap {
                codec: pb::Codec::Hevc as i32,
                chroma: pb::Chroma::Yuv444 as i32,
                max_width: 8192,
                max_height: 8192,
                hardware: true,
                ten_bit: false,
            },
        ];
        if av1 {
            encoders.push(pb::CodecCap {
                codec: pb::Codec::Av1 as i32,
                chroma: pb::Chroma::Yuv420 as i32,
                max_width: 8192,
                max_height: 8192,
                hardware: true,
                ten_bit: true,
            });
        }
        vec![pb::GpuInfo {
            index: 0,
            name: "Apple VideoToolbox GPU".into(),
            vendor_id: 0x106B,
            luid: 0,
            encoders,
            encoder_backend: "videotoolbox".into(),
        }]
    }

    fn build_public_status(&self) -> Value {
        let host = self.agent_tx.as_ref().map(|_| {
            let info = self.agent_info.clone().unwrap_or_default();
            json!({
                "running": true,
                "console_session": info.uid,
                "stream": info.stream_desc,
                "session_type": info.session_type,
                "screen_recording": info.screen_recording,
                "accessibility": info.accessibility,
            })
        });
        let session = self.operator().map(|c| {
            json!({
                "client_name": c.name,
                "client_version": c.version,
                "remote_addr": c.remote_addr,
                "since_unix": c.since_unix,
            })
        });
        let viewers: Vec<Value> = self
            .viewers()
            .into_iter()
            .map(|c| {
                json!({
                    "client_name": c.name,
                    "client_version": c.version,
                    "remote_addr": c.remote_addr,
                    "since_unix": c.since_unix,
                })
            })
            .collect();
        let recent: Vec<Value> = self
            .recent
            .iter()
            .take(30)
            .map(|e| json!({ "unix": e.unix, "kind": e.kind, "text": e.text }))
            .collect();
        let relay_status = self
            .relay_agent
            .as_ref()
            .map(|a| a.statuses())
            .unwrap_or_default();
        json!({
            "server_version": env!("CARGO_PKG_VERSION"),
            "server_name": self.cfg.display_name(),
            "fingerprint": self.fingerprint,
            "listen": self.listen,
            "listen_error": self.listen_error,
            "host": host,
            "session": session,
            "viewers": viewers,
            "recent": recent,
            "relay_status": relay_status,
            "sync_client_relays": self.cfg.sync_client_relays,
            "update": self.update_info,
        })
    }
}

pub struct RunningDaemon {
    pub local_addr: SocketAddr,
    pub fingerprint: String,
    pub pairing_code: String,
    shutdown_tx: watch::Sender<bool>,
}

impl RunningDaemon {
    pub fn stop(self) {
        let _ = self.shutdown_tx.send(true);
    }
}

fn configure_socket_permissions(path: &Path, is_agent_sock: bool) {
    let mode = if is_agent_sock { 0o666 } else { 0o660 };
    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode));
    if unsafe { libc::geteuid() == 0 } && !is_agent_sock {
        if let Ok(c_path) = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()) {
            unsafe {
                let _ = libc::chown(c_path.as_ptr(), 0, 80); // root:admin
            }
        }
    }
}

fn verify_agent_peer(stream: &UnixStream) -> Option<u32> {
    use std::os::fd::AsRawFd;
    let mut uid: libc::uid_t = 0;
    let mut gid: libc::gid_t = 0;
    let rc = unsafe { libc::getpeereid(stream.as_raw_fd(), &mut uid, &mut gid) };
    if rc != 0 {
        return None;
    }
    let my_uid = unsafe { libc::geteuid() };
    if uid == 0 || uid == my_uid || uid == 88 {
        return Some(uid);
    }
    if Some(uid) == console_user_uid() {
        return Some(uid);
    }
    tracing::warn!("rejected unauthorized agent socket connection from uid={uid}");
    None
}

pub async fn start_daemon(opts: DaemonOptions) -> Result<RunningDaemon> {
    let cfg = HostConfig::load(&opts.data_dir)?;
    let paired = PairedStore::load_or_init(&opts.data_dir)?;
    let identity = Identity::load_or_create(&opts.data_dir)?;
    let fingerprint = identity.fingerprint().to_hex();
    let pairing_code = paired.pairing_code.clone();

    let bind_addr: SocketAddr = opts.bind_override.unwrap_or_else(|| {
        format!("[{}]:{}", cfg.bind, cfg.port)
            .parse()
            .or_else(|_| format!("{}:{}", cfg.bind, cfg.port).parse())
            .unwrap_or_else(|_| ([0, 0, 0, 0], cfg.port).into())
    });

    let mut listen_str = String::new();
    let mut listen_error = String::new();
    let mut local_addr = bind_addr;

    let mut udp_mux: Option<Arc<MuxUdpSocket>> = None;
    let mut relay_agent: Option<HostRelayAgent> = None;
    let udp_endpoint = match MuxUdpSocket::bind(bind_addr).and_then(|m| {
        let ep = m.server_endpoint(&identity)?;
        Ok((m, ep))
    }) {
        Ok((mux, ep)) => {
            local_addr = ep.local_addr()?;
            listen_str = local_addr.to_string();
            let agent = HostRelayAgent::spawn(
                mux.clone(),
                identity.clone(),
                HostRelaySettings {
                    relays: cfg.relays.clone(),
                    discovery_key: cfg.discovery_key.clone(),
                    server_name: cfg.display_name(),
                    platform: "macos".into(),
                    listen_port: local_addr.port(),
                    transport: nya_transport::RelayTransport::parse(&cfg.relay_transport),
                },
            );
            udp_mux = Some(mux);
            relay_agent = Some(agent);
            Some(ep)
        }
        Err(e) => {
            listen_error = format!("无法绑定 UDP {bind_addr}：{e}");
            tracing::error!("{listen_error}");
            None
        }
    };

    let file_expected = Arc::new(filechan::Expected::default());
    let transfer_hub = Arc::new(transfer::TransferHub::default());

    let tcp_endpoint = if udp_endpoint.is_some() {
        let sock = tcptunnel::TunnelSocket::new(local_addr);
        match tcptunnel::server_endpoint(sock.clone(), &identity) {
            Ok(ep) => {
                let exp_c = file_expected.clone();
                let id_c = identity.clone();
                let sock_c = sock.clone();
                tokio::spawn(async move {
                    if let Err(e) = filechan::listen(local_addr, &id_c, exp_c, Some(sock_c)).await {
                        tracing::warn!("TCP file channel + tunnel listener on {local_addr} unavailable: {e}");
                    }
                });
                Some(ep)
            }
            Err(e) => {
                tracing::warn!("TCP tunnel endpoint failed: {e}");
                None
            }
        }
    } else {
        None
    };

    let (video_tx, _) = broadcast::channel(8);
    let (audio_tx, _) = broadcast::channel(128);
    let (cursor_tx, _) = broadcast::channel(128);
    let update_wake = Arc::new(tokio::sync::Notify::new());
    let mut init_state = DaemonState {
        data_dir: opts.data_dir.clone(),
        cfg,
        paired,
        identity,
        fingerprint: fingerprint.clone(),
        listen: listen_str.clone(),
        listen_error,
        next_conn_id: 1,
        next_stream_id: 1,
        clients_connected: Vec::new(),
        recent: VecDeque::new(),
        agent_tx: None,
        agent_info: None,
        video_tx,
        audio_tx,
        cursor_tx,
        cursor_shapes: HashMap::new(),
        last_cursor_state: None,
        last_caret_states: HashMap::new(),
        displays: vec![pb::DisplayInfo {
            id: 0,
            name: "Mac Display".into(),
            width: 1920,
            height: 1080,
            x: 0,
            y: 0,
            refresh_hz: 60,
            primary: true,
            gpu_index: 0,
            is_virtual: false,
            hdr: false,
            virtual_index: 0,
        }],
        file_expected,
        transfer_hub,
        relay_agent: relay_agent.clone(),
        update_info: UpdateInfo::default(),
        update_release: None,
        update_wake: update_wake.clone(),
    };
    if !listen_str.is_empty() {
        init_state.push_event("service", format!("服务已启动，监听 UDP/TCP {listen_str}"));
    }
    if let Some(outcome) = UpdateOutcome::take_system() {
        let kind = if outcome.ok { "service" } else { "other" };
        init_state.push_event(kind, outcome.message.clone());
        init_state.update_info.message = outcome.message;
    }
    let state = Arc::new(Mutex::new(init_state));

    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);

    // Periodic 12-hour GitHub release update check when `cfg.check_updates` is enabled.
    spawn_daemon_update_checker(state.clone(), update_wake, shutdown_rx.clone());

    // 0. CUPS Virtual PDF Printer spool watcher (`print-spool` -> active operator `FilePurpose::Print`).
    {
        let st_print = state.clone();
        let sh_print = shutdown_rx.clone();
        let spool_base = opts.data_dir.clone();
        print_spool::spawn_spool_watcher(spool_base, sh_print, move || {
            st_print
                .try_lock()
                .ok()
                .and_then(|s| s.operator().map(|c| c.file_link.clone()))
        });
    }

    // 1. Control Unix domain socket.
    let _ = std::fs::remove_file(&opts.control_sock);
    if let Some(p) = opts.control_sock.parent() {
        let _ = std::fs::create_dir_all(p);
    }
    let ctl_listener = UnixListener::bind(&opts.control_sock)?;
    configure_socket_permissions(&opts.control_sock, false);
    {
        let st = state.clone();
        let mut sh = shutdown_rx.clone();
        let sock_path = opts.control_sock.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = sh.changed() => break,
                    res = ctl_listener.accept() => {
                        let Ok((stream, _)) = res else { break };
                        let st = st.clone();
                        tokio::spawn(async move {
                            let (r, mut w) = stream.into_split();
                            let mut reader = BufReader::new(r);
                            let mut line = String::new();
                            while reader.read_line(&mut line).await.unwrap_or(0) > 0 {
                                let resp = handle_control_line(&st, line.trim()).await;
                                let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                                line.clear();
                            }
                        });
                    }
                }
            }
            let _ = std::fs::remove_file(&sock_path);
        });
    }

    // 2. Agent Unix domain socket.
    let _ = std::fs::remove_file(&opts.agent_sock);
    if let Some(p) = opts.agent_sock.parent() {
        let _ = std::fs::create_dir_all(p);
    }
    let agent_listener = UnixListener::bind(&opts.agent_sock)?;
    configure_socket_permissions(&opts.agent_sock, true);
    {
        let st = state.clone();
        let mut sh = shutdown_rx.clone();
        let sock_path = opts.agent_sock.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = sh.changed() => break,
                    res = agent_listener.accept() => {
                        let Ok((stream, _)) = res else { break };
                        let Some(peer_uid) = verify_agent_peer(&stream) else { continue };
                        let st = st.clone();
                        tokio::spawn(async move {
                            handle_agent_connection(st, stream, peer_uid).await;
                        });
                    }
                }
            }
            let _ = std::fs::remove_file(&sock_path);
        });
    }

    // 3. QUIC accept loops (UDP + optional TCP tunnel).
    if let Some(udp_ep) = udp_endpoint {
        let st = state.clone();
        let mut sh = shutdown_rx.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = sh.changed() => {
                        if let Some(a) = &relay_agent {
                            a.stop();
                        }
                        break;
                    }
                    incoming = udp_ep.accept() => {
                        let Some(inc) = incoming else { break };
                        let st = st.clone();
                        let mux_c = udp_mux.clone();
                        tokio::spawn(async move {
                            if let Ok(conn) = inc.await {
                                let path = mux_c
                                    .as_ref()
                                    .map(|m| m.path_of(conn.remote_address()))
                                    .unwrap_or(PathKind::DirectUdp);
                                let _ = handle_quic_client(st, conn, path).await;
                            }
                        });
                    }
                }
            }
        });
    }
    if let Some(tcp_ep) = tcp_endpoint {
        let st = state.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = shutdown_rx.changed() => break,
                    incoming = tcp_ep.accept() => {
                        let Some(inc) = incoming else { break };
                        let st = st.clone();
                        tokio::spawn(async move {
                            if let Ok(conn) = inc.await {
                                let _ = handle_quic_client(st, conn, PathKind::DirectTcp).await;
                            }
                        });
                    }
                }
            }
        });
    }

    Ok(RunningDaemon {
        local_addr,
        fingerprint,
        pairing_code,
        shutdown_tx,
    })
}

async fn handle_agent_connection(state: Arc<Mutex<DaemonState>>, stream: UnixStream, peer_uid: u32) {
    let (mut r, mut w) = stream.into_split();
    let (tx, mut rx) = mpsc::unbounded_channel::<(u8, Vec<u8>)>();
    {
        let mut st = state.lock().await;
        let cfg_payload = json!({
            "swap_cmd_ctrl": st.cfg.swap_cmd_ctrl,
            "audio": st.cfg.audio,
            "max_fps": st.cfg.max_fps,
        })
        .to_string()
        .into_bytes();
        let _ = tx.send((agent_tag::HOST_CONFIG_JSON, cfg_payload));
        st.agent_tx = Some(tx.clone());
        st.agent_info = Some(AgentInfo {
            session_type: if peer_uid == 0 || peer_uid == 88 {
                "loginwindow".into()
            } else {
                "aqua".into()
            },
            uid: peer_uid,
            downloads_dir: String::new(),
            screen_recording: false,
            accessibility: false,
            av1_hw: false,
            stream_desc: String::new(),
        });
    }

    let writer = tokio::spawn(async move {
        while let Some((tag, payload)) = rx.recv().await {
            let mut hdr = [0u8; 5];
            hdr[0] = tag;
            hdr[1..5].copy_from_slice(&(payload.len() as u32).to_le_bytes());
            if w.write_all(&hdr).await.is_err() || w.write_all(&payload).await.is_err() {
                break;
            }
        }
    });

    let mut hdr = [0u8; 5];
    while r.read_exact(&mut hdr).await.is_ok() {
        let tag = hdr[0];
        let len = u32::from_le_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
        if len > 64 * 1024 * 1024 {
            break;
        }
        let mut buf = vec![0u8; len];
        if r.read_exact(&mut buf).await.is_err() {
            break;
        }
        match tag {
            agent_tag::AGENT_HELLO_JSON => {
                if let Ok(v) = serde_json::from_slice::<Value>(&buf) {
                    let mut st = state.lock().await;
                    if let Some(info) = &mut st.agent_info {
                        if let Some(s) = v.get("session_type").and_then(Value::as_str) {
                            info.session_type = s.to_owned();
                        }
                        if let Some(dl) = v.get("downloads_dir").and_then(Value::as_str) {
                            info.downloads_dir = dl.to_owned();
                        }
                        if let Some(sr) = v.get("screen_recording").and_then(Value::as_bool) {
                            info.screen_recording = sr;
                        }
                        if let Some(ax) = v.get("accessibility").and_then(Value::as_bool) {
                            info.accessibility = ax;
                        }
                        if let Some(av1) = v.get("av1_hw").and_then(Value::as_bool) {
                            info.av1_hw = av1;
                        }
                    }
                }
            }
            agent_tag::DISPLAY_INFO_JSON => {
                if let Ok(arr) = serde_json::from_slice::<Vec<Value>>(&buf) {
                    let mut parsed = Vec::new();
                    for d in arr {
                        parsed.push(pb::DisplayInfo {
                            id: d.get("id").and_then(Value::as_u64).unwrap_or(0) as u32,
                            name: d.get("name").and_then(Value::as_str).unwrap_or("Display").to_owned(),
                            width: d.get("width").and_then(Value::as_u64).unwrap_or(1920) as u32,
                            height: d.get("height").and_then(Value::as_u64).unwrap_or(1080) as u32,
                            x: d.get("x").and_then(Value::as_i64).unwrap_or(0) as i32,
                            y: d.get("y").and_then(Value::as_i64).unwrap_or(0) as i32,
                            refresh_hz: d.get("refresh_hz").and_then(Value::as_u64).unwrap_or(60) as u32,
                            primary: d.get("primary").and_then(Value::as_bool).unwrap_or(false),
                            gpu_index: 0,
                            is_virtual: d.get("is_virtual").and_then(Value::as_bool).unwrap_or(false),
                            hdr: d.get("hdr").and_then(Value::as_bool).unwrap_or(false),
                            virtual_index: d.get("virtual_index").and_then(Value::as_u64).unwrap_or(0) as u32,
                        });
                    }
                    if !parsed.is_empty() {
                        let mut st = state.lock().await;
                        if st.displays != parsed {
                            st.displays = parsed;
                            st.broadcast_displays();
                        }
                    }
                }
            }
            agent_tag::VIDEO_FRAME => {
                let frame = if buf.len() >= 26 && buf[0] == 0xFE {
                    // V2 header (26 bytes): [0xFE][u8 slot][u16 w][u16 h][u8 codec][u8 chroma][u16 flags][u64 ts][u32 capUs][u32 encUs][payload]
                    Some(AgentVideoFrame {
                        slot: buf[1],
                        width: u16::from_le_bytes([buf[2], buf[3]]),
                        height: u16::from_le_bytes([buf[4], buf[5]]),
                        codec: buf[6],
                        chroma: buf[7],
                        flags: u16::from_le_bytes([buf[8], buf[9]]),
                        capture_ts_us: u64::from_le_bytes(buf[10..18].try_into().unwrap()),
                        capture_us: u32::from_le_bytes(buf[18..22].try_into().unwrap()),
                        encode_us: u32::from_le_bytes(buf[22..26].try_into().unwrap()),
                        payload: buf[26..].to_vec(),
                    })
                } else if buf.len() >= 18 {
                    // Legacy V1 header: [u32 w][u32 h][u8 codec][u8 flags][u64 ts][payload]
                    Some(AgentVideoFrame {
                        slot: 0,
                        width: u32::from_le_bytes(buf[0..4].try_into().unwrap()) as u16,
                        height: u32::from_le_bytes(buf[4..8].try_into().unwrap()) as u16,
                        codec: buf[8],
                        chroma: pb::Chroma::Yuv420 as u8,
                        flags: buf[9] as u16,
                        capture_ts_us: u64::from_le_bytes(buf[10..18].try_into().unwrap()),
                        capture_us: 350,
                        encode_us: 1500,
                        payload: buf[18..].to_vec(),
                    })
                } else {
                    None
                };
                if let Some(f) = frame {
                    let st = state.lock().await;
                    let _ = st.video_tx.send(f);
                }
            }
            agent_tag::AUDIO_OPUS if buf.len() >= 8 => {
                let ts = u64::from_le_bytes(buf[0..8].try_into().unwrap());
                let st = state.lock().await;
                if st.cfg.audio {
                    let _ = st.audio_tx.send((ts, buf[8..].to_vec()));
                }
            }
            agent_tag::CURSOR_SHAPE if buf.len() >= 12 => {
                let id = u32::from_le_bytes(buf[0..4].try_into().unwrap());
                let width = u16::from_le_bytes([buf[4], buf[5]]) as u32;
                let height = u16::from_le_bytes([buf[6], buf[7]]) as u32;
                let hot_x = i16::from_le_bytes([buf[8], buf[9]]) as i32;
                let hot_y = i16::from_le_bytes([buf[10], buf[11]]) as i32;
                let rgba = buf[12..].to_vec();
                let shape = pb::CursorShape {
                    id,
                    width,
                    height,
                    hot_x,
                    hot_y,
                    rgba,
                };
                let mut st = state.lock().await;
                if st.cursor_shapes.len() > 64 {
                    st.cursor_shapes.clear();
                }
                st.cursor_shapes.insert(id, shape.clone());
                let _ = st.cursor_tx.send(pb::CursorMsg {
                    msg: Some(cursor_msg::Msg::Shape(shape)),
                });
            }
            agent_tag::CURSOR_STATE if buf.len() >= 17 => {
                let shape_id = u32::from_le_bytes(buf[0..4].try_into().unwrap());
                let visible = buf[4] != 0;
                let x = i32::from_le_bytes(buf[5..9].try_into().unwrap());
                let y = i32::from_le_bytes(buf[9..13].try_into().unwrap());
                let slot = u32::from_le_bytes(buf[13..17].try_into().unwrap());
                let cs = pb::CursorState {
                    shape_id,
                    visible,
                    x,
                    y,
                    slot,
                };
                let mut st = state.lock().await;
                st.last_cursor_state = Some(cs);
                let _ = st.cursor_tx.send(pb::CursorMsg {
                    msg: Some(cursor_msg::Msg::State(cs)),
                });
            }
            agent_tag::CARET_STATE if buf.len() >= 21 => {
                let visible = buf[0] != 0;
                let x = u32::from_le_bytes(buf[1..5].try_into().unwrap());
                let y = u32::from_le_bytes(buf[5..9].try_into().unwrap());
                let width = u32::from_le_bytes(buf[9..13].try_into().unwrap());
                let height = u32::from_le_bytes(buf[13..17].try_into().unwrap());
                let slot = u32::from_le_bytes(buf[17..21].try_into().unwrap());
                let cs = pb::CaretState {
                    visible,
                    x,
                    y,
                    width,
                    height,
                    slot,
                };
                let mut st = state.lock().await;
                st.last_caret_states.insert(slot, cs);
                let _ = st.cursor_tx.send(pb::CursorMsg {
                    msg: Some(cursor_msg::Msg::Caret(cs)),
                });
            }
            agent_tag::CLIPBOARD_TEXT => {
                if let Ok(text) = String::from_utf8(buf) {
                    let st = state.lock().await;
                    if let Some(op) = st.operator() {
                        let len = text.len();
                        let legacy_max = if op.file_link.path().is_relayed() {
                            RELAY_LEGACY_CLIPBOARD_TEXT_MAX
                        } else {
                            LEGACY_CLIPBOARD_TEXT_MAX
                        };
                        if len <= INLINE_CLIPBOARD_TEXT_MAX
                            || (!op.large_text_capable && len <= legacy_max)
                        {
                            let _ = op.ctl_tx.send(pb::ControlMsg {
                                msg: Some(Msg::ClipboardText(pb::ClipboardText { text })),
                            });
                        } else if op.large_text_capable && (len as u64) <= files::MAX_TEXT_BYTES {
                            let fl = op.file_link.clone();
                            let tid = rand::random::<u64>();
                            let bytes = text.into_bytes();
                            tokio::spawn(async move {
                                let hdr = pb::FileHeader {
                                    transfer_id: tid,
                                    name: "clipboard.txt".into(),
                                    size: bytes.len() as u64,
                                    purpose: pb::FilePurpose::ClipboardText as i32,
                                    index: 0,
                                    count: 1,
                                    path: String::new(),
                                };
                                let _ = fl.send_bytes(hdr, &bytes).await;
                            });
                        }
                    }
                }
            }
            agent_tag::CLIPBOARD_IMAGE_DIB => {
                let st = state.lock().await;
                if let Some(op) = st.operator() {
                    let fl = op.file_link.clone();
                    let tid = rand::random::<u64>();
                    tokio::spawn(async move {
                        let hdr = pb::FileHeader {
                            transfer_id: tid,
                            name: "clipboard.dib".into(),
                            size: buf.len() as u64,
                            purpose: pb::FilePurpose::ClipboardImage as i32,
                            index: 0,
                            count: 1,
                            path: String::new(),
                        };
                        let _ = fl.send_bytes(hdr, &buf).await;
                    });
                }
            }
            agent_tag::CLIPBOARD_FILES_JSON => {
                if let Ok(paths) = serde_json::from_slice::<Vec<String>>(&buf) {
                    let pbufs: Vec<PathBuf> = paths.into_iter().map(PathBuf::from).collect();
                    let st = state.lock().await;
                    if let Some(op) = st.operator() {
                        let ctl_tx = op.ctl_tx.clone();
                        let hub = st.transfer_hub.clone();
                        tokio::spawn(async move {
                            let items = tokio::task::spawn_blocking(move || {
                                clipfiles::Outgoing::expand(&pbufs, true)
                            })
                            .await
                            .unwrap_or_default();
                            let offer = hub.outgoing.lock().unwrap().offer_items(items);
                            if let Some(o) = offer {
                                let _ = ctl_tx.send(pb::ControlMsg {
                                    msg: Some(Msg::FileOffer(o)),
                                });
                            }
                        });
                    }
                }
            }
            agent_tag::PASTE_REQUEST_JSON => {
                if let Ok(v) = serde_json::from_slice::<Value>(&buf) {
                    let tid = v.get("transfer_id").and_then(Value::as_u64).unwrap_or(0);
                    let (hub, op_ctl, agent_reply_tx) = {
                        let st = state.lock().await;
                        (
                            st.transfer_hub.clone(),
                            st.operator().map(|c| c.ctl_tx.clone()),
                            st.agent_tx.clone(),
                        )
                    };
                    tokio::spawn(async move {
                        let ok = if let Some(ctl_tx) = op_ctl {
                            hub.request_paste_and_wait(tid, &ctl_tx).await
                        } else {
                            false
                        };
                        if let Some(atx) = agent_reply_tx {
                            let resp = json!({ "transfer_id": tid, "ok": ok }).to_string().into_bytes();
                            let _ = atx.send((agent_tag::PASTE_READY_JSON, resp));
                        }
                    });
                }
            }
            agent_tag::MOUNT_STATUS_JSON => {
                if let Ok(v) = serde_json::from_slice::<Value>(&buf) {
                    let mounted = v.get("mounted").and_then(Value::as_bool).unwrap_or(false);
                    let mount_point = v.get("mount_point").and_then(Value::as_str).unwrap_or("").to_owned();
                    let message = v.get("message").and_then(Value::as_str).unwrap_or("").to_owned();
                    let st = state.lock().await;
                    if let Some(op) = st.operator() {
                        let _ = op.ctl_tx.send(pb::ControlMsg {
                            msg: Some(Msg::FolderMountStatus(pb::FolderMountStatus {
                                mounted,
                                mount_point,
                                message,
                            })),
                        });
                    }
                }
            }
            _ => {}
        }
    }

    writer.abort();
    let mut st = state.lock().await;
    if st.agent_tx.as_ref().is_some_and(|cur| cur.same_channel(&tx)) {
        st.agent_tx = None;
        st.agent_info = None;
    }
}

/// Metrics accumulated per slot between 1 Hz `ServerStats` reports.
struct SlotMetrics {
    frames_sent: AtomicU32,
    bytes_sent: AtomicU64,
    total_bytes_written: AtomicU64,
    throttled_ms: AtomicU64,
    fec_percent: AtomicU32,
    encode_us_samples: std::sync::Mutex<Vec<u32>>,
    capture_us_samples: std::sync::Mutex<Vec<u32>>,
}

impl SlotMetrics {
    fn new(initial_fec: u32) -> Self {
        Self {
            frames_sent: AtomicU32::new(0),
            bytes_sent: AtomicU64::new(0),
            total_bytes_written: AtomicU64::new(0),
            throttled_ms: AtomicU64::new(0),
            fec_percent: AtomicU32::new(initial_fec),
            encode_us_samples: std::sync::Mutex::new(Vec::with_capacity(128)),
            capture_us_samples: std::sync::Mutex::new(Vec::with_capacity(128)),
        }
    }
}

fn backlog_estimate(written: u64, udp_tx: u64, baseline: &mut i64) -> u64 {
    let backlog = written as i64 - (udp_tx as i64 - *baseline);
    if backlog < 0 {
        *baseline -= backlog;
        0
    } else {
        backlog as u64
    }
}

struct ActiveSlotTask {
    video_handle: tokio::task::JoinHandle<()>,
    stats_handle: tokio::task::JoinHandle<()>,
    metrics: Arc<SlotMetrics>,
}

impl ActiveSlotTask {
    fn abort(self) {
        self.video_handle.abort();
        self.stats_handle.abort();
    }
}

async fn handle_quic_client(
    state: Arc<Mutex<DaemonState>>,
    conn: nya_transport::quinn::Connection,
    path_kind: PathKind,
) -> Result<()> {
    let remote_addr = conn.remote_address().to_string();
    let Some(client_fp) = peer_fingerprint(&conn) else {
        return Ok(());
    };
    let (mut ctl_send, mut ctl_rx) = conn.accept_bi().await?;
    let _ = ctl_send.set_priority(stream_priority::CONTROL);
    let hello: pb::Hello = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await?;

    let local_ver = LocalVersion::current();
    let neg = match negotiate(&hello, &local_ver) {
        Ok(n) => n,
        Err(reject) => {
            {
                let mut st = state.lock().await;
                st.push_event(
                    "rejected",
                    format!("拒绝了 {}（{}）：{}", hello.client_name, remote_addr, reject.message),
                );
            }
            let _ = write_msg(
                &mut ctl_send,
                &pb::HelloReply {
                    reply: Some(pb::hello_reply::Reply::Reject(reject)),
                },
            )
            .await;
            return Ok(());
        }
    };

    let (server_name, server_fp, already_paired, pairing_code) = {
        let st = state.lock().await;
        let name = st.cfg.display_name();
        let fp_hex = client_fp.to_hex();
        let paired = st.paired.clients.iter().any(|c| c.fingerprint == fp_hex);
        (name, st.identity.fingerprint(), paired, st.paired.pairing_code.clone())
    };

    let welcome = pb::Welcome {
        proto_major: PROTO_MAJOR,
        proto_minor: PROTO_MINOR,
        server_name: server_name.clone(),
        server_version: env!("CARGO_PKG_VERSION").into(),
        features: neg.features.iter().copied().collect(),
        needs_pairing: !already_paired,
    };
    write_msg(
        &mut ctl_send,
        &pb::HelloReply {
            reply: Some(pb::hello_reply::Reply::Welcome(welcome)),
        },
    )
    .await?;

    if !already_paired {
        let server_nonce = pairing::nonce();
        write_msg(
            &mut ctl_send,
            &pb::ControlMsg {
                msg: Some(Msg::AuthChallenge(pb::AuthChallenge {
                    server_nonce: server_nonce.to_vec(),
                })),
            },
        )
        .await?;

        let resp: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await?;
        let Some(Msg::AuthResponse(auth)) = resp.msg else {
            return Ok(());
        };
        let Some(key) = PairingKey::from_code(&pairing_code) else {
            return Ok(());
        };
        let tr = Transcript {
            server_nonce: &server_nonce,
            client_nonce: &auth.client_nonce,
            server_fp,
            client_fp,
        };
        if !tr.verify_client(&key, &auth.mac) {
            {
                let mut st = state.lock().await;
                st.push_event(
                    "pairing_failed",
                    format!("{}（{}）配对码验证失败", hello.client_name, remote_addr),
                );
            }
            let _ = write_msg(
                &mut ctl_send,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthResult(pb::AuthResult {
                        ok: false,
                        server_mac: Vec::new(),
                        message: "配对码错误".into(),
                    })),
                },
            )
            .await;
            return Ok(());
        }
        write_msg(
            &mut ctl_send,
            &pb::ControlMsg {
                msg: Some(Msg::AuthResult(pb::AuthResult {
                    ok: true,
                    server_mac: tr.server_mac(&key),
                    message: String::new(),
                })),
            },
        )
        .await?;

        let mut st = state.lock().await;
        let now_sec = now_us() / 1_000_000;
        st.paired.clients.push(PairedClient {
            fingerprint: client_fp.to_hex(),
            name: hello.client_name.clone(),
            paired_at: format_date_short(now_sec),
        });
        let _ = st.paired.save(&st.data_dir);
        st.push_event(
            "paired",
            format!("{}（{}）已完成配对", hello.client_name, remote_addr),
        );
    } else {
        let mut st = state.lock().await;
        let fp_hex = client_fp.to_hex();
        if let Some(existing) = st.paired.clients.iter_mut().find(|c| c.fingerprint == fp_hex) {
            if existing.name != hello.client_name && !hello.client_name.is_empty() {
                existing.name = hello.client_name.clone();
                let _ = st.paired.save(&st.data_dir);
            }
        }
    }

    // Dedicated writer task for outgoing ControlMsgs on `ctl_send`.
    let (ctl_out_tx, mut ctl_out_rx) = mpsc::unbounded_channel::<pb::ControlMsg>();
    let conn_ctl = conn.clone();
    let path_ctl = path_kind.clone();
    let ctl_writer = tokio::spawn(async move {
        while let Some(m) = ctl_out_rx.recv().await {
            let needs_pacing = matches!(
                &m.msg,
                Some(Msg::ClipboardText(ct)) if ct.text.len() > INLINE_CLIPBOARD_TEXT_MAX
            );
            let res = if needs_pacing {
                let encoded = encode_msg(&m);
                files::write_paced_stream(&conn_ctl, &path_ctl, &mut ctl_send, &encoded).await
            } else {
                write_msg(&mut ctl_send, &m).await.map_err(Into::into)
            };
            if res.is_err() {
                break;
            }
        }
    });

    let multi_client_cap = neg.features.contains(&(pb::Feature::MultiClient as u32));
    let multi_stream_cap = neg.features.contains(&(pb::Feature::MultiStream as u32));
    let video_dgram_cap = neg.features.contains(&(pb::Feature::VideoDatagram as u32));
    let local_cursor_cap = neg.features.contains(&(pb::Feature::LocalCursor as u32));
    let ime_caret_cap = neg.features.contains(&(pb::Feature::ImeCaret as u32));
    let tcp_files_cap = neg.features.contains(&(pb::Feature::TcpFiles as u32));
    let large_text_cap = neg.features.contains(&(pb::Feature::ClipboardLargeText as u32));

    let file_link = Arc::new(files::FileLink::with_path(conn.clone(), path_kind.clone()));

    let (kick_tx, mut kick_rx) = mpsc::unbounded_channel::<String>();
    let (conn_id, displays, gpus, video_rx, mut audio_rx, mut cursor_rx, cached_shapes, cached_cstate, cached_carets, file_expect, transfer_hub) = {
        let mut st = state.lock().await;
        let id = st.next_conn_id;
        st.next_conn_id += 1;
        let controlling = st.operator().is_none();
        st.clients_connected.push(ActiveClient {
            id,
            fingerprint: client_fp.to_hex(),
            name: hello.client_name.clone(),
            version: hello.client_version.clone(),
            remote_addr: remote_addr.clone(),
            since_unix: now_us() / 1_000_000,
            controlling,
            multi_client_capable: multi_client_cap,
            large_text_capable: large_text_cap,
            ctl_tx: ctl_out_tx.clone(),
            file_link: file_link.clone(),
            kick_tx,
        });
        st.push_event(
            "connected",
            format!(
                "{}（{}）已连接{}",
                hello.client_name,
                remote_addr,
                if controlling { "" } else { "（观看模式）" }
            ),
        );
        let displays = st.displays.clone();
        let gpus = st.build_gpus();
        let vrx = st.video_tx.subscribe();
        let arx = st.audio_tx.subscribe();
        let crx = st.cursor_tx.subscribe();
        let shapes: Vec<pb::CursorShape> = st.cursor_shapes.values().cloned().collect();
        let cstate = st.last_cursor_state;
        let carets: Vec<pb::CaretState> = st.last_caret_states.values().copied().collect();
        let fexp = (tcp_files_cap && path_kind.is_direct()).then(|| st.file_expected.expect(client_fp));
        let thub = st.transfer_hub.clone();
        st.broadcast_roles();
        (id, displays, gpus, vrx, arx, crx, shapes, cstate, carets, fexp, thub)
    };

    // Set up optional high-speed TLS/TCP FileChannel if negotiated.
    if let Some(expect) = file_expect {
        let token = expect.token.clone();
        let _ = ctl_out_tx.send(pb::ControlMsg {
            msg: Some(Msg::FileChannel(pb::FileChannel { token })),
        });
        let fl_tcp = file_link.clone();
        let thub_tcp = transfer_hub.clone();
        let ctl_tcp = ctl_out_tx.clone();
        let st_tcp = state.clone();
        tokio::spawn(async move {
            let fl_cb = fl_tcp.clone();
            let on_file: filechan::OnFile = Arc::new(move |hdr, reader| {
                let fl = fl_cb.clone();
                let hub = thub_tcp.clone();
                let ctl = ctl_tcp.clone();
                let st = st_tcp.clone();
                tokio::spawn(async move {
                    let (allowed, atx, uid, dl) = {
                        let s = st.lock().await;
                        let op = s.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                        let uid = s.agent_info.as_ref().map(|a| a.uid).unwrap_or(0);
                        let dl = s.agent_info.as_ref().map(|a| a.downloads_dir.clone()).unwrap_or_default();
                        (op, s.agent_tx.clone(), uid, dl)
                    };
                    if allowed {
                        transfer::receive_incoming_file(hdr, reader, fl, hub, ctl, atx, uid, dl).await;
                    }
                });
            });
            if let Ok(ch) = expect.accept(Duration::from_secs(12), on_file).await {
                fl_tcp.set_tcp(Some(ch));
            }
        });
    }

    let has_virtual_mic = Path::new("/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver").exists()
        || Path::new("/Library/Audio/Plug-Ins/HAL/NyaVirtualMic.driver").exists();

    let _ = ctl_out_tx.send(pb::ControlMsg {
        msg: Some(Msg::SessionInfo(pb::SessionInfo {
            host_name: server_name,
            displays,
            gpus,
            mic_device: if has_virtual_mic { "BlackHole 2ch".into() } else { String::new() },
            usb_available: false,
            gamepad_available: false,
            virtual_display_available: true,
        })),
    });

    // Forward incoming client INPUT and FILE uni streams.
    let input_task = {
        let conn_in = conn.clone();
        let st = state.clone();
        let fl_uni = file_link.clone();
        let hub_uni = transfer_hub.clone();
        let ctl_uni = ctl_out_tx.clone();
        tokio::spawn(async move {
            while let Ok(mut rx) = conn_in.accept_uni().await {
                let st = st.clone();
                let fl = fl_uni.clone();
                let hub = hub_uni.clone();
                let ctl = ctl_uni.clone();
                tokio::spawn(async move {
                    let Ok(Some(ty)) = read_varint(&mut rx).await else { return };
                    match ty {
                        stream_type::INPUT => {
                            while let Ok(Some(inp)) = read_msg::<pb::InputMsg, _>(&mut rx, MAX_MESSAGE_LEN).await {
                                if let Some(ev) = inp.ev {
                                    let j = input_event_to_json(ev);
                                    let s = st.lock().await;
                                    let allowed = s
                                        .clients_connected
                                        .iter()
                                        .any(|c| c.id == conn_id && c.controlling);
                                    if allowed {
                                        if let Some(tx) = &s.agent_tx {
                                            let _ = tx.send((agent_tag::INPUT_JSON, j.to_string().into_bytes()));
                                        }
                                    }
                                }
                            }
                        }
                        stream_type::FILE => {
                            let Ok(hdr) = files::read_header(&mut rx).await else { return };
                            let (allowed, atx, uid, dl) = {
                                let s = st.lock().await;
                                let op = s.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                                let uid = s.agent_info.as_ref().map(|a| a.uid).unwrap_or(0);
                                let dl = s.agent_info.as_ref().map(|a| a.downloads_dir.clone()).unwrap_or_default();
                                (op, s.agent_tx.clone(), uid, dl)
                            };
                            if allowed {
                                transfer::receive_incoming_file(hdr, rx, fl, hub, ctl, atx, uid, dl).await;
                            }
                        }
                        _ => {}
                    }
                });
            }
        })
    };

    // Forward audio packets from agent -> client as QUIC datagrams, and client MIC datagrams -> agent.
    let audio_task = {
        let conn_a = conn.clone();
        tokio::spawn(async move {
            let mut seq: u32 = 0;
            while let Ok((ts, opus)) = audio_rx.recv().await {
                let mut dg = Vec::with_capacity(13 + opus.len());
                dg.push(datagram_type::AUDIO);
                dg.extend_from_slice(&seq.to_le_bytes());
                dg.extend_from_slice(&ts.to_le_bytes());
                dg.extend_from_slice(&opus);
                seq = seq.wrapping_add(1);
                if conn_a.send_datagram(dg.into()).is_err() {
                    break;
                }
            }
        })
    };

    let mic_task = {
        let conn_m = conn.clone();
        let st = state.clone();
        tokio::spawn(async move {
            while let Ok(dg) = conn_m.read_datagram().await {
                if dg.len() > 13 && dg[0] == datagram_type::MIC {
                    // [u8 type=MIC][u32 seq][u64 ts_us][opus...]
                    let s = st.lock().await;
                    let allowed = s
                        .clients_connected
                        .iter()
                        .any(|c| c.id == conn_id && c.controlling);
                    if allowed {
                        if let Some(tx) = &s.agent_tx {
                            let _ = tx.send((agent_tag::MIC_OPUS, dg[5..].to_vec()));
                        }
                    }
                }
            }
        })
    };

    // Forward hardware cursor shapes/positions and optional IME caret rects on `stream_type::CURSOR`.
    let cursor_task = if local_cursor_cap || ime_caret_cap {
        let conn_c = conn.clone();
        Some(tokio::spawn(async move {
            let Ok(mut ctx) = conn_c.open_uni().await else { return };
            let _ = ctx.set_priority(10); // above video & file streams
            if write_varint(&mut ctx, stream_type::CURSOR).await.is_err() {
                return;
            }
            if local_cursor_cap {
                for sh in cached_shapes {
                    let m = pb::CursorMsg { msg: Some(cursor_msg::Msg::Shape(sh)) };
                    if write_msg(&mut ctx, &m).await.is_err() {
                        return;
                    }
                }
                if let Some(cs) = cached_cstate {
                    let m = pb::CursorMsg { msg: Some(cursor_msg::Msg::State(cs)) };
                    let _ = write_msg(&mut ctx, &m).await;
                }
            }
            if ime_caret_cap {
                for cs in cached_carets {
                    let m = pb::CursorMsg { msg: Some(cursor_msg::Msg::Caret(cs)) };
                    let _ = write_msg(&mut ctx, &m).await;
                }
            }
            while let Ok(cm) = cursor_rx.recv().await {
                let allowed = match &cm.msg {
                    Some(cursor_msg::Msg::Shape(_)) | Some(cursor_msg::Msg::State(_)) => local_cursor_cap,
                    Some(cursor_msg::Msg::Caret(_)) => ime_caret_cap,
                    None => false,
                };
                if !allowed {
                    continue;
                }
                if write_msg(&mut ctx, &cm).await.is_err() {
                    break;
                }
            }
        }))
    } else {
        None
    };

    let mut slot_tasks: HashMap<u32, ActiveSlotTask> = HashMap::new();
    let mut client_caps: Option<pb::ClientCaps> = None;
    let mut active_webdav: Option<webdav_mount::RunningWebDav> = None;

    let mut clean_disconnect = false;
    loop {
        tokio::select! {
            Some(reason) = kick_rx.recv() => {
                let _ = ctl_out_tx.send(pb::ControlMsg {
                    msg: Some(Msg::Bye(pb::Bye { reason: reason.clone() })),
                });
                tokio::time::sleep(Duration::from_millis(40)).await;
                conn.close(0u32.into(), reason.as_bytes());
                clean_disconnect = true;
                break;
            }
            read_res = read_msg::<pb::ControlMsg, _>(&mut ctl_rx, MAX_MESSAGE_LEN) => {
                let Ok(Some(msg)) = read_res else { break };
                let Some(m) = msg.msg else { continue };
                match m {
                    Msg::Ping(p) => {
                        let _ = ctl_out_tx.send(pb::ControlMsg {
                            msg: Some(Msg::Pong(pb::Pong {
                                t_us: p.t_us,
                                server_t_us: now_us(),
                            })),
                        });
                    }
                    Msg::ClientCaps(caps) => {
                        client_caps = Some(caps);
                    }
                    Msg::StartStream(req) => {
                        let slot = req.slot;
                        if let Some(old) = slot_tasks.remove(&slot) {
                            old.abort();
                        }
                        let mut cfg_req = req.config.unwrap_or_default();
                        let (is_operator, stream_id, src_w, src_h, max_fps_cfg, office_kbps_cfg, game_kbps_cfg, enc_cfg, av1_hw, disp_hdr) = {
                            let mut st = state.lock().await;
                            let is_op = st.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                            let sid = st.next_stream_id;
                            st.next_stream_id += 1;
                            let disp = st
                                .displays
                                .iter()
                                .find(|d| d.id == req.display_id)
                                .or_else(|| {
                                    if req.display_id == 0 {
                                        st.displays.iter().find(|d| d.is_virtual)
                                    } else {
                                        None
                                    }
                                })
                                .or_else(|| st.displays.first())
                                .cloned();
                            let req_virt = if req.display_id == 0 {
                                req.display_setup.as_ref().and_then(|ds| ds.virtual_screens.first())
                            } else {
                                None
                            };
                            let w = req_virt
                                .map(|v| if v.width == 0 { 1920 } else { v.width })
                                .or_else(|| disp.as_ref().map(|d| d.width))
                                .unwrap_or(1920);
                            let h = req_virt
                                .map(|v| if v.height == 0 { 1080 } else { v.height })
                                .or_else(|| disp.as_ref().map(|d| d.height))
                                .unwrap_or(1080);
                            let dhdr = disp.as_ref().is_some_and(|d| d.hdr);
                            let av1 = st.agent_info.as_ref().is_some_and(|a| a.av1_hw);
                            (
                                is_op,
                                sid,
                                w,
                                h,
                                st.cfg.max_fps,
                                st.cfg.office_bitrate_kbps,
                                st.cfg.game_bitrate_kbps,
                                st.cfg.encoder.clone(),
                                av1,
                                dhdr,
                            )
                        };

                        // Negotiate codec, chroma, HDR, FPS, bitrate, and video transport.
                        let is_game = cfg_req.mode == pb::StreamMode::Game as i32;
                        let fps = {
                            let req_fps = if cfg_req.fps == 0 {
                                if is_game { 120 } else { 60 }
                            } else {
                                cfg_req.fps
                            };
                            req_fps.clamp(15, max_fps_cfg.max(30))
                        };
                        let chosen_codec = {
                            let client_has_hevc = client_caps
                                .as_ref()
                                .map(|c| c.decoders.iter().any(|d| d.codec == pb::Codec::Hevc as i32))
                                .unwrap_or(true);
                            let client_has_av1 = client_caps
                                .as_ref()
                                .map(|c| c.decoders.iter().any(|d| d.codec == pb::Codec::Av1 as i32))
                                .unwrap_or(false);
                            match pb::Codec::try_from(cfg_req.codec).unwrap_or(pb::Codec::Unspecified) {
                                pb::Codec::Av1 if av1_hw && client_has_av1 => pb::Codec::Av1,
                                pb::Codec::H264 => pb::Codec::H264,
                                pb::Codec::Hevc if client_has_hevc => pb::Codec::Hevc,
                                _ if client_has_hevc => pb::Codec::Hevc,
                                _ => pb::Codec::H264,
                            }
                        };
                        let use_hdr = cfg_req.hdr && disp_hdr && chosen_codec != pb::Codec::H264;
                        let chosen_chroma = if use_hdr || is_game || chosen_codec == pb::Codec::H264 {
                            pb::Chroma::Yuv420
                        } else if cfg_req.chroma == pb::Chroma::Yuv444 as i32 {
                            pb::Chroma::Yuv444
                        } else if cfg_req.chroma == 0 {
                            let client_444 = client_caps
                                .as_ref()
                                .is_some_and(|c| c.decoders.iter().any(|d| d.codec == chosen_codec as i32 && d.chroma == pb::Chroma::Yuv444 as i32));
                            if client_444 { pb::Chroma::Yuv444 } else { pb::Chroma::Yuv420 }
                        } else {
                            pb::Chroma::Yuv420
                        };

                        let auto_kbps = {
                            let mpix = (src_w as f64 * src_h as f64) / (1920.0 * 1080.0);
                            let base = if is_game { 16_000.0 } else { 10_000.0 };
                            ((base * mpix.clamp(0.5, 4.0) * (fps as f64 / 60.0).sqrt()) as u32).clamp(3_000, 80_000)
                        };
                        let max_kbps = if cfg_req.bitrate_kbps > 0 {
                            cfg_req.bitrate_kbps
                        } else if is_game && game_kbps_cfg > 0 {
                            game_kbps_cfg
                        } else if !is_game && office_kbps_cfg > 0 {
                            office_kbps_cfg
                        } else {
                            auto_kbps
                        };
                        let use_datagram = video_dgram_cap
                            && match pb::VideoTransport::try_from(cfg_req.video_transport)
                                .unwrap_or(pb::VideoTransport::Auto)
                            {
                                pb::VideoTransport::Datagram => true,
                                pb::VideoTransport::Stream => false,
                                pb::VideoTransport::Auto => is_game,
                            };
                        let max_kbps = path_kind.clamp_video_kbps_with_fec(max_kbps, use_datagram);

                        cfg_req.codec = chosen_codec as i32;
                        cfg_req.chroma = chosen_chroma as i32;
                        cfg_req.width = src_w;
                        cfg_req.height = src_h;
                        cfg_req.fps = fps;
                        cfg_req.bitrate_kbps = max_kbps;
                        cfg_req.hdr = use_hdr;
                        cfg_req.video_transport = if use_datagram {
                            pb::VideoTransport::Datagram as i32
                        } else {
                            pb::VideoTransport::Stream as i32
                        };

                        // Only the controlling operator drives HostAgent capture & DisplaySetup changes.
                        if is_operator {
                            let mut st = state.lock().await;
                            if slot == 0 {
                                if let Some(tx) = &st.agent_tx {
                                    let setup_cmd = if let Some(ds) = &req.display_setup {
                                        let vscreens: Vec<Value> = ds
                                            .virtual_screens
                                            .iter()
                                            .map(|v| {
                                                json!({
                                                    "width": if v.width == 0 { 1920 } else { v.width },
                                                    "height": if v.height == 0 { 1080 } else { v.height },
                                                    "refresh_hz": if v.refresh_hz == 0 { 60 } else { v.refresh_hz },
                                                    "scale_percent": v.scale_percent,
                                                })
                                            })
                                            .collect();
                                        json!({
                                            "virtual_screens": vscreens,
                                            "physical_off": ds.physical_off,
                                            "block_local_input": ds.block_local_input,
                                            "restore_now": false,
                                        })
                                    } else {
                                        json!({
                                            "virtual_screens": [],
                                            "physical_off": false,
                                            "block_local_input": false,
                                            "restore_now": false,
                                        })
                                    };
                                    let _ = tx.send((agent_tag::DISPLAY_SETUP_JSON, setup_cmd.to_string().into_bytes()));
                                }
                                if let Some(info) = &mut st.agent_info {
                                    let codec_label = match chosen_codec {
                                        pb::Codec::Av1 => "AV1",
                                        pb::Codec::Hevc => "HEVC",
                                        _ => "H.264",
                                    };
                                    let chroma_label = if use_hdr {
                                        " HDR10"
                                    } else if chosen_chroma == pb::Chroma::Yuv444 {
                                        " 4:4:4"
                                    } else {
                                        ""
                                    };
                                    info.stream_desc = format!(
                                        "{codec_label}{chroma_label} {src_w}x{src_h} @ {fps}fps · {:.1} Mbps",
                                        max_kbps as f64 / 1000.0
                                    );
                                }
                            }
                            if let Some(tx) = &st.agent_tx {
                                let cmd = json!({
                                    "slot": slot,
                                    "display_id": req.display_id,
                                    "fps": fps,
                                    "codec": chosen_codec as i32,
                                    "hevc": chosen_codec != pb::Codec::H264,
                                    "chroma": chosen_chroma as i32,
                                    "hdr": use_hdr,
                                    "bitrate_bps": max_kbps as u64 * 1000,
                                    "encoder": enc_cfg,
                                });
                                let _ = tx.send((agent_tag::START_CAPTURE, cmd.to_string().into_bytes()));
                            }
                        }

                        let _ = ctl_out_tx.send(pb::ControlMsg {
                            msg: Some(Msg::StreamStarted(pb::StreamStarted {
                                display_id: req.display_id,
                                config: Some(cfg_req),
                                stream_id,
                                encoder_name: "videotoolbox".into(),
                                capture_gpu_index: 0,
                                encode_gpu_index: 0,
                                cross_gpu: false,
                                source_width: src_w,
                                source_height: src_h,
                                hdr_tonemapped: disp_hdr && !use_hdr,
                                slot,
                            })),
                        });

                        let initial_fec = if use_datagram { videodgram::DEFAULT_FEC_PERCENT } else { 0 };
                        let metrics = Arc::new(SlotMetrics::new(initial_fec));

                        let conn_v = conn.clone();
                        let mut vrx = video_rx.resubscribe();
                        let metrics_v = metrics.clone();
                        let st_v = state.clone();
                        let video_handle = tokio::spawn(async move {
                            let mut uni_stream = if !use_datagram {
                                let Ok(mut vtx) = conn_v.open_uni().await else { return };
                                let _ = vtx.set_priority(stream_priority::VIDEO);
                                if write_varint(&mut vtx, stream_type::VIDEO).await.is_err() { return; }
                                if write_varint(&mut vtx, stream_id).await.is_err() { return; }
                                if multi_stream_cap && write_varint(&mut vtx, slot as u64).await.is_err() { return; }
                                Some(vtx)
                            } else {
                                None
                            };

                            let mut frame_id: u64 = 1;
                            let mut wire_baseline: i64 = conn_v.stats().udp_tx.bytes as i64;
                            let mut needs_keyframe_after_lag = false;
                            let mut last_kf_req = Instant::now() - Duration::from_secs(2);
                            loop {
                                let f = match vrx.recv().await {
                                    Ok(f) => f,
                                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                                        // Network drained slower than capture: skip stale buffered frames so
                                        // animations stay real-time instead of slow-motion, and request a fresh IDR.
                                        needs_keyframe_after_lag = true;
                                        if last_kf_req.elapsed() >= Duration::from_millis(300) {
                                            last_kf_req = Instant::now();
                                            let s = st_v.lock().await;
                                            if let Some(tx) = &s.agent_tx {
                                                let cmd = json!({ "slot": slot });
                                                let _ = tx.send((agent_tag::FORCE_KEYFRAME, cmd.to_string().into_bytes()));
                                            }
                                        }
                                        continue;
                                    }
                                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                                };
                                if f.slot as u32 != slot {
                                    continue;
                                }
                                if needs_keyframe_after_lag {
                                    if (f.flags & nya_proto::frame::frame_flags::KEYFRAME) == 0 {
                                        if last_kf_req.elapsed() >= Duration::from_millis(350) {
                                            last_kf_req = Instant::now();
                                            let s = st_v.lock().await;
                                            if let Some(tx) = &s.agent_tx {
                                                let cmd = json!({ "slot": slot });
                                                let _ = tx.send((agent_tag::FORCE_KEYFRAME, cmd.to_string().into_bytes()));
                                            }
                                        }
                                        continue;
                                    }
                                    needs_keyframe_after_lag = false;
                                }
                                let hdr = VideoFrameHeader {
                                    flags: f.flags,
                                    frame_id,
                                    capture_ts_us: f.capture_ts_us,
                                    width: f.width,
                                    height: f.height,
                                    codec: f.codec,
                                    chroma: f.chroma,
                                };
                                frame_id += 1;
                                let mut packet = Vec::with_capacity(VideoFrameHeader::LEN_V1 + f.payload.len());
                                hdr.write(&mut packet);
                                packet.extend_from_slice(&f.payload);

                                metrics_v.frames_sent.fetch_add(1, Ordering::Relaxed);
                                metrics_v.bytes_sent.fetch_add(packet.len() as u64, Ordering::Relaxed);
                                if let Ok(mut enc_s) = metrics_v.encode_us_samples.lock() {
                                    if enc_s.len() < 512 {
                                        enc_s.push(f.encode_us);
                                    }
                                }
                                if let Ok(mut cap_s) = metrics_v.capture_us_samples.lock() {
                                    if cap_s.len() < 512 {
                                        cap_s.push(f.capture_us);
                                    }
                                }

                                let mut wire_bytes = packet.len() as u64 + 4;
                                if let Some(vtx) = &mut uni_stream {
                                    let len = (packet.len() as u32).to_le_bytes();
                                    if vtx.write_all(&len).await.is_err() || vtx.write_all(&packet).await.is_err() {
                                        break;
                                    }
                                } else {
                                    let max_dg = conn_v.max_datagram_size().unwrap_or(1200).max(256);
                                    let fec = metrics_v.fec_percent.load(Ordering::Relaxed);
                                    wire_bytes = 0;
                                    if let Ok(shards) = videodgram::split(
                                        slot as u8,
                                        stream_id,
                                        hdr.frame_id,
                                        &packet,
                                        max_dg,
                                        fec,
                                    ) {
                                        for sh in shards {
                                            wire_bytes += sh.len() as u64;
                                            if let Err(nya_transport::quinn::SendDatagramError::ConnectionLost(_)) =
                                                conn_v.send_datagram_wait(sh.into()).await
                                            {
                                                return;
                                            }
                                        }
                                    }
                                }

                                let total_written = metrics_v
                                    .total_bytes_written
                                    .fetch_add(wire_bytes, Ordering::Relaxed)
                                    + wire_bytes;
                                let limit = (wire_bytes.saturating_mul(2)).clamp(96 * 1024, 320 * 1024);
                                if backlog_estimate(total_written, conn_v.stats().udp_tx.bytes, &mut wire_baseline) > limit {
                                    let t0 = Instant::now();
                                    let deadline = tokio::time::Instant::now() + Duration::from_millis(160);
                                    while tokio::time::Instant::now() < deadline {
                                        tokio::time::sleep(Duration::from_millis(4)).await;
                                        if backlog_estimate(total_written, conn_v.stats().udp_tx.bytes, &mut wire_baseline) <= limit {
                                            break;
                                        }
                                    }
                                    let waited = t0.elapsed().as_millis() as u64;
                                    if waited > 0 {
                                        metrics_v.throttled_ms.fetch_add(waited, Ordering::Relaxed);
                                    }
                                }
                            }
                        });

                        // 1 Hz ServerStats & ABR controller task for this slot.
                        let conn_s = conn.clone();
                        let ctl_s = ctl_out_tx.clone();
                        let st_s = state.clone();
                        let metrics_s = metrics.clone();
                        let resolved_policy = abr::resolve(cfg_req.bitrate_policy, cfg_req.mode);
                        let stats_handle = tokio::spawn(async move {
                            let mut abr_ctl = abr::Abr::new(max_kbps, resolved_policy, Instant::now());
                            let mut prev_sent_pkts = 0u64;
                            let mut prev_lost_pkts = 0u64;
                            let mut abr_baseline: i64 = conn_s.stats().udp_tx.bytes as i64;
                            let mut tick = tokio::time::interval(Duration::from_secs(1));
                            tick.tick().await; // skip immediate tick
                            loop {
                                tick.tick().await;
                                let qstats = conn_s.stats();
                                let rtt = conn_s.rtt();
                                let sent_pkts = qstats.path.sent_packets;
                                let lost_pkts = qstats.path.lost_packets;
                                let d_sent = sent_pkts.saturating_sub(prev_sent_pkts);
                                let d_lost = lost_pkts.saturating_sub(prev_lost_pkts);
                                prev_sent_pkts = sent_pkts;
                                prev_lost_pkts = lost_pkts;
                                let loss_pct = if d_sent > 0 {
                                    (d_lost as f32 * 100.0 / d_sent as f32).clamp(0.0, 100.0)
                                } else {
                                    0.0
                                };

                                let backlog = backlog_estimate(
                                    metrics_s.total_bytes_written.load(Ordering::Relaxed),
                                    qstats.udp_tx.bytes,
                                    &mut abr_baseline,
                                );
                                let throttled = metrics_s.throttled_ms.swap(0, Ordering::Relaxed);
                                let now = Instant::now();
                                let mut target_kbps = max_kbps;
                                let mut note = String::new();
                                if let Some(a) = &mut abr_ctl {
                                    if let Some(new_kbps) = a.update(abr::Sample {
                                        now,
                                        rtt,
                                        lost_packets: lost_pkts,
                                        sent_packets: sent_pkts,
                                        sent_bytes: qstats.udp_tx.bytes,
                                        backlog_bytes: backlog,
                                        throttled_ms: throttled,
                                    }) {
                                        let s = st_s.lock().await;
                                        let is_op = s.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                                        if is_op {
                                            if let Some(tx) = &s.agent_tx {
                                                let cmd = json!({
                                                    "slot": slot,
                                                    "bitrate_bps": new_kbps as u64 * 1000,
                                                });
                                                let _ = tx.send((agent_tag::SET_BITRATE, cmd.to_string().into_bytes()));
                                            }
                                        }
                                    }
                                    target_kbps = a.current_target();
                                    note = a.summary(now);
                                }

                                let fps_now = metrics_s.frames_sent.swap(0, Ordering::Relaxed);
                                let bytes_now = metrics_s.bytes_sent.swap(0, Ordering::Relaxed);
                                let measured_kbps = ((bytes_now * 8) / 1000) as u32;
                                let fec_pct = if use_datagram {
                                    metrics_s.fec_percent.load(Ordering::Relaxed)
                                } else {
                                    0
                                };

                                let (enc_p50, enc_p99) = {
                                    let mut v = metrics_s
                                        .encode_us_samples
                                        .lock()
                                        .map(|mut g| std::mem::take(&mut *g))
                                        .unwrap_or_default();
                                    percentiles_ms(&mut v)
                                };
                                let (cap_p50, _) = {
                                    let mut v = metrics_s
                                        .capture_us_samples
                                        .lock()
                                        .map(|mut g| std::mem::take(&mut *g))
                                        .unwrap_or_default();
                                    percentiles_ms(&mut v)
                                };

                                if ctl_s
                                    .send(pb::ControlMsg {
                                        msg: Some(Msg::ServerStats(pb::ServerStats {
                                            capture_ms_p50: cap_p50,
                                            encode_ms_p50: enc_p50,
                                            transfer_ms_p50: 0.0,
                                            fps: fps_now,
                                            bitrate_kbps: measured_kbps,
                                            target_kbps,
                                            bitrate_note: note,
                                            slot,
                                            encode_ms_p99: enc_p99,
                                            fec_percent: fec_pct,
                                            path_loss_pct: loss_pct,
                                            path_rtt_ms: rtt.as_secs_f32() * 1000.0,
                                            capture_note: String::new(),
                                        })),
                                    })
                                    .is_err()
                                {
                                    break;
                                }
                            }
                        });

                        slot_tasks.insert(
                            slot,
                            ActiveSlotTask {
                                video_handle,
                                stats_handle,
                                metrics,
                            },
                        );
                    }
                    Msg::StopStream(stop) => {
                        if let Some(old) = slot_tasks.remove(&stop.slot) {
                            old.abort();
                        }
                        let st = state.lock().await;
                        let is_op = st.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                        if is_op {
                            if let Some(tx) = &st.agent_tx {
                                let cmd = json!({ "slot": stop.slot });
                                let _ = tx.send((agent_tag::STOP_CAPTURE, cmd.to_string().into_bytes()));
                            }
                        }
                    }
                    Msg::RequestKeyframe(rk) => {
                        let st = state.lock().await;
                        if let Some(tx) = &st.agent_tx {
                            let cmd = json!({ "slot": rk.slot });
                            let _ = tx.send((agent_tag::FORCE_KEYFRAME, cmd.to_string().into_bytes()));
                        }
                    }
                    Msg::ClientStats(cs) => {
                        if cs.video_shards_received > 0 || cs.video_shards_lost > 0 || cs.video_frames_lost > 0 {
                            if let Some(slot0) = slot_tasks.get(&0) {
                                let cur = slot0.metrics.fec_percent.load(Ordering::Relaxed);
                                if cur > 0 {
                                    let next = videodgram::next_fec_percent(
                                        cur,
                                        cs.video_shards_received,
                                        cs.video_shards_lost,
                                        cs.video_frames_lost,
                                    );
                                    slot0.metrics.fec_percent.store(next, Ordering::Relaxed);
                                }
                            }
                        }
                    }
                    Msg::ClipboardText(ct) => {
                        let st = state.lock().await;
                        let is_op = st.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                        if is_op {
                            if let Some(tx) = &st.agent_tx {
                                let _ = tx.send((agent_tag::SET_CLIPBOARD_TEXT, ct.text.into_bytes()));
                            }
                        }
                    }
                    Msg::FileOffer(offer) => {
                        let st = state.lock().await;
                        let is_op = st.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                        if is_op {
                            let uid = st.agent_info.as_ref().map(|a| a.uid).unwrap_or(0);
                            let top_paths = transfer_hub.register_client_offer(&offer, uid);
                            if let Some(tx) = &st.agent_tx {
                                let payload = json!({
                                    "offer_id": offer.transfer_id,
                                    "paths": top_paths,
                                })
                                .to_string()
                                .into_bytes();
                                let _ = tx.send((agent_tag::SET_CLIPBOARD_FILES_JSON, payload));
                            }
                        }
                    }
                    Msg::FileRequest(req) => {
                        let st = state.lock().await;
                        let is_op = st.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                        drop(st);
                        if is_op {
                            if let Some(items) = transfer_hub.outgoing.lock().unwrap().items(req.transfer_id) {
                                let fl = file_link.clone();
                                let ctl = ctl_out_tx.clone();
                                let purpose = if req.purpose == pb::FilePurpose::Clipboard as i32 {
                                    pb::FilePurpose::Clipboard
                                } else {
                                    pb::FilePurpose::Save
                                };
                                let tid = req.transfer_id;
                                tokio::spawn(async move {
                                    if let Err(e) = clipfiles::send_items_with(&fl, tid, &items, purpose, None, |_, _| {}).await {
                                        let _ = ctl.send(pb::ControlMsg {
                                            msg: Some(Msg::FileResult(pb::FileResult {
                                                transfer_id: tid,
                                                ok: false,
                                                message: format!("{e:#}"),
                                                saved_to: String::new(),
                                            })),
                                        });
                                    }
                                });
                            }
                        }
                    }
                    Msg::FileCancel(fc) => {
                        file_link.cancels().cancel(fc.transfer_id);
                        transfer_hub.cancel_and_fail(fc.transfer_id, "已取消");
                    }
                    Msg::SharedFolders(sf) => {
                        let st = state.lock().await;
                        let is_op = st.clients_connected.iter().any(|c| c.id == conn_id && c.controlling);
                        let agent_tx = st.agent_tx.clone();
                        drop(st);
                        if is_op {
                            if sf.folders.is_empty() {
                                if let Some(dav) = active_webdav.take() {
                                    dav.stop();
                                }
                                if let Some(tx) = agent_tx {
                                    let cmd = json!({ "unmount": true }).to_string().into_bytes();
                                    let _ = tx.send((agent_tag::MOUNT_WEBDAV_JSON, cmd));
                                }
                            } else {
                                if active_webdav.is_none() {
                                    match webdav_mount::start_for_connection(conn.clone()).await {
                                        Ok(dav) => {
                                            if let Some(tx) = agent_tx {
                                                let cmd = json!({
                                                    "unmount": false,
                                                    "url": dav.url,
                                                })
                                                .to_string()
                                                .into_bytes();
                                                let _ = tx.send((agent_tag::MOUNT_WEBDAV_JSON, cmd));
                                            }
                                            active_webdav = Some(dav);
                                        }
                                        Err(e) => {
                                            let _ = ctl_out_tx.send(pb::ControlMsg {
                                                msg: Some(Msg::FolderMountStatus(pb::FolderMountStatus {
                                                    mounted: false,
                                                    mount_point: String::new(),
                                                    message: format!("启动本地挂载服务失败：{e}"),
                                                })),
                                            });
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Msg::TakeControl(tc) => {
                        let mut st = state.lock().await;
                        let mut kicked = Vec::new();
                        for c in &mut st.clients_connected {
                            if c.id == conn_id {
                                c.controlling = true;
                            } else if c.controlling {
                                c.controlling = false;
                                if tc.kick {
                                    kicked.push(c.kick_tx.clone());
                                }
                            }
                        }
                        for k in kicked {
                            let _ = k.send("另一位客户端接管并断开了连接".into());
                        }
                        st.broadcast_roles();
                    }
                    Msg::Bye(_) => {
                        clean_disconnect = true;
                        break;
                    }
                    _ => {}
                }
            }
        }
    }

    if !clean_disconnect {
        if let Some(nya_transport::quinn::ConnectionError::ApplicationClosed(ac)) = conn.close_reason() {
            if ac.reason.as_ref() == b"bye" {
                clean_disconnect = true;
            }
        }
    }

    for (_, task) in slot_tasks {
        task.abort();
    }
    if let Some(dav) = active_webdav.take() {
        dav.stop();
        let st = state.lock().await;
        if let Some(tx) = &st.agent_tx {
            let cmd = json!({ "unmount": true }).to_string().into_bytes();
            let _ = tx.send((agent_tag::MOUNT_WEBDAV_JSON, cmd));
        }
    }
    if let Some(ch) = file_link.tcp() {
        ch.close().await;
    }
    if let Some(c) = cursor_task {
        c.abort();
    }
    audio_task.abort();
    mic_task.abort();
    input_task.abort();
    ctl_writer.abort();

    {
        let mut st = state.lock().await;
        let was_operator = st
            .clients_connected
            .iter()
            .any(|c| c.id == conn_id && c.controlling);
        if was_operator {
            transfer_hub.fail_all_on_disconnect();
        }
        st.clients_connected.retain(|c| c.id != conn_id);
        if st.operator().is_none() {
            if let Some(first) = st.clients_connected.first_mut() {
                first.controlling = true;
            }
        }
        st.broadcast_roles();
        st.push_event(
            "disconnected",
            format!("{}（{}）已断开连接", hello.client_name, remote_addr),
        );
        if st.clients_connected.is_empty() {
            if let Some(info) = &mut st.agent_info {
                info.stream_desc.clear();
            }
            if let Some(tx) = &st.agent_tx {
                let cmd = json!({ "restore_now": clean_disconnect }).to_string().into_bytes();
                let _ = tx.send((agent_tag::STOP_CAPTURE, cmd));
            }
        }
    }
    Ok(())
}

fn percentiles_ms(samples_us: &mut [u32]) -> (f32, f32) {
    if samples_us.is_empty() {
        return (0.0, 0.0);
    }
    samples_us.sort_unstable();
    let p50 = samples_us[samples_us.len() / 2] as f32 / 1000.0;
    let p99_idx = ((samples_us.len() * 99) / 100).min(samples_us.len() - 1);
    let p99 = samples_us[p99_idx] as f32 / 1000.0;
    (p50, p99)
}

fn input_event_to_json(ev: Ev) -> Value {
    match ev {
        Ev::MouseAbs(m) => json!({ "kind": "mouse_abs", "x": m.x, "y": m.y, "slot": m.slot }),
        Ev::MouseRel(m) => json!({ "kind": "mouse_rel", "dx": m.dx, "dy": m.dy }),
        Ev::MouseButton(b) => json!({ "kind": "mouse_btn", "button": b.button, "down": b.down }),
        Ev::Wheel(w) => json!({ "kind": "wheel", "dx": w.dx, "dy": w.dy }),
        Ev::Key(k) => json!({ "kind": "key", "scancode": k.scancode, "extended": k.extended, "down": k.down }),
        Ev::Text(t) => json!({ "kind": "text", "text": t.text }),
        Ev::ReleaseAll(_) => json!({ "kind": "release_all" }),
        Ev::Gamepad(_) => json!({ "kind": "noop" }),
    }
}

async fn handle_control_line(state: &Arc<Mutex<DaemonState>>, line: &str) -> Value {
    let req: Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(e) => return json!({ "ok": false, "error": e.to_string() }),
    };
    let cmd = req.get("cmd").and_then(Value::as_str).unwrap_or("");
    match cmd {
        "update_check" => {
            let channel_override = match req.get("channel").and_then(Value::as_str).map(str::trim) {
                Some(raw) if !raw.is_empty() => match UpdateChannel::parse(raw) {
                    Some(c) => Some(c),
                    None => {
                        return json!({
                            "ok": false,
                            "error": format!("未知更新通道 {raw:?}（可选：stable / beta）")
                        });
                    }
                },
                _ => None,
            };
            let info = daemon_check_update(state, channel_override).await;
            return json!({ "ok": true, "data": info });
        }
        "update_apply" => {
            return match daemon_apply_update(state).await {
                Ok(msg) => json!({ "ok": true, "data": msg }),
                Err(e) => json!({ "ok": false, "error": format!("{e:#}") }),
            };
        }
        "update_apply_dmg" => {
            return match daemon_apply_verified_dmg(state, &req).await {
                Ok(msg) => json!({ "ok": true, "data": msg }),
                Err(e) => json!({ "ok": false, "error": format!("{e:#}") }),
            };
        }
        _ => {}
    }
    let mut st = state.lock().await;
    match cmd {
        "status_public" => json!({
            "ok": true,
            "data": st.build_public_status(),
        }),
        "status" => {
            let pub_status = st.build_public_status();
            let invite = build_invite_json(
                &st.cfg,
                Some(st.identity.fingerprint()),
                &st.paired.pairing_code,
            );
            json!({
                "ok": true,
                "data": {
                    "server_version": env!("CARGO_PKG_VERSION"),
                    "listen": st.listen,
                    "listen_error": st.listen_error,
                    "fingerprint": st.fingerprint,
                    "pairing_code": st.paired.pairing_code,
                    "invite": invite,
                    "status": pub_status,
                    "clients": st.paired.clients,
                    "config": st.cfg,
                }
            })
        }
        "reset_pairing_code" => {
            st.paired.pairing_code = PairingKey::generate().to_code();
            let _ = st.paired.save(&st.data_dir);
            st.push_event("service", "已重新生成配对码");
            let invite = build_invite_json(
                &st.cfg,
                Some(st.identity.fingerprint()),
                &st.paired.pairing_code,
            );
            json!({
                "ok": true,
                "data": {
                    "pairing_code": st.paired.pairing_code,
                    "fingerprint": st.fingerprint,
                    "invite": invite,
                }
            })
        }
        "remove_client" => {
            if let Some(fp) = req.get("fingerprint").and_then(Value::as_str) {
                let mut removed_names = Vec::new();
                st.paired.clients.retain(|c| {
                    let hit = c.fingerprint.starts_with(fp);
                    if hit {
                        removed_names.push(c.name.clone());
                    }
                    !hit
                });
                let _ = st.paired.save(&st.data_dir);
                let kicks: Vec<_> = st
                    .clients_connected
                    .iter()
                    .filter(|c| c.fingerprint.starts_with(fp))
                    .map(|c| c.kick_tx.clone())
                    .collect();
                for k in kicks {
                    let _ = k.send("该设备已被被控端取消配对".into());
                }
                if !removed_names.is_empty() {
                    st.push_event(
                        "service",
                        format!("移除了已配对客户端：{}", removed_names.join("、")),
                    );
                }
            }
            json!({ "ok": true, "data": { "clients": st.paired.clients } })
        }
        "disconnect" => {
            let reason = req
                .get("reason")
                .and_then(Value::as_str)
                .unwrap_or("被控端管理员断开了连接")
                .to_owned();
            let count = st.clients_connected.len();
            let kicks: Vec<_> = st.clients_connected.iter().map(|c| c.kick_tx.clone()).collect();
            for k in kicks {
                let _ = k.send(reason.clone());
            }
            let msg = if count == 0 {
                "当前没有客户端连接".to_owned()
            } else {
                format!("已断开 {count} 个客户端连接")
            };
            json!({ "ok": true, "data": msg })
        }
        "set_config" => {
            if let Some(c) = req.get("config") {
                match serde_json::from_value::<HostConfig>(c.clone()) {
                    Ok(mut new_cfg) => {
                        new_cfg.sync_client_relays = true;
                        if let Err(e) = new_cfg.validate() {
                            return json!({ "ok": false, "error": e.to_string() });
                        }
                        let port_changed = new_cfg.port != st.cfg.port || new_cfg.bind != st.cfg.bind;
                        let wake_updates = new_cfg.check_updates
                            && (!st.cfg.check_updates
                                || new_cfg.effective_update_channel()
                                    != st.cfg.effective_update_channel());
                        st.cfg = new_cfg;
                        let _ = st.cfg.save(&st.data_dir);
                        if wake_updates {
                            st.update_wake.notify_one();
                        }
                        if let Some(agent) = &st.relay_agent {
                            let port = st
                                .listen
                                .parse::<SocketAddr>()
                                .map(|a| a.port())
                                .unwrap_or(st.cfg.port);
                            agent.update(HostRelaySettings {
                                relays: st.cfg.relays.clone(),
                                discovery_key: st.cfg.discovery_key.clone(),
                                server_name: st.cfg.display_name(),
                                platform: "macos".into(),
                                listen_port: port,
                                transport: nya_transport::RelayTransport::parse(&st.cfg.relay_transport),
                            });
                        }
                        if let Some(tx) = &st.agent_tx {
                            let cfg_payload = json!({
                                "swap_cmd_ctrl": st.cfg.swap_cmd_ctrl,
                                "audio": st.cfg.audio,
                                "max_fps": st.cfg.max_fps,
                            })
                            .to_string()
                            .into_bytes();
                            let _ = tx.send((agent_tag::HOST_CONFIG_JSON, cfg_payload));
                        }
                        st.push_event("service", "已更新被控端设置");
                        let note = if port_changed {
                            "设置已保存（端口或监听地址已更改，重启服务后生效）"
                        } else {
                            "设置已保存并立即生效"
                        };
                        return json!({ "ok": true, "data": { "config": st.cfg, "message": note } });
                    }
                    Err(e) => return json!({ "ok": false, "error": format!("设置格式不对：{e}") }),
                }
            }
            json!({ "ok": false, "error": "缺少 config 参数" })
        }
        "sync_client_relays" => {
            // Client and local host share one unified relay & discovery configuration on the same machine.
            let mut changed = !st.cfg.sync_client_relays;
            st.cfg.sync_client_relays = true;
            if let Some(r_val) = req.get("relays") {
                if let Ok(relays) =
                    serde_json::from_value::<Vec<nya_transport::RelayNodeConfig>>(r_val.clone())
                {
                    if st.cfg.relays != relays {
                        st.cfg.relays = relays;
                        changed = true;
                    }
                }
            }
            if let Some(dk) = req.get("discovery_key").and_then(Value::as_str) {
                let dk = dk.trim().to_owned();
                if st.cfg.discovery_key != dk {
                    st.cfg.discovery_key = dk;
                    changed = true;
                }
            }
            if changed {
                let _ = st.cfg.save(&st.data_dir);
                if let Some(agent) = &st.relay_agent {
                    let port = st
                        .listen
                        .parse::<SocketAddr>()
                        .map(|a| a.port())
                        .unwrap_or(st.cfg.port);
                    agent.update(HostRelaySettings {
                        relays: st.cfg.relays.clone(),
                        discovery_key: st.cfg.discovery_key.clone(),
                        server_name: st.cfg.display_name(),
                        platform: "macos".into(),
                        listen_port: port,
                        transport: nya_transport::RelayTransport::parse(&st.cfg.relay_transport),
                    });
                }
                st.push_event("service", "已同步本机客户端的中继与设备发现配置");
            }
            json!({
                "ok": true,
                "data": {
                    "synced": true,
                    "changed": changed,
                    "sync_client_relays": true,
                }
            })
        }
        _ => json!({ "ok": false, "error": format!("未知命令: {cmd}") }),
    }
}

fn format_date_short(unix_sec: u64) -> String {
    unsafe {
        let tt = unix_sec as libc::time_t;
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&tt, &mut tm).is_null() {
            return format!("{unix_sec}");
        }
        format!("{}-{:02}-{:02}", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday)
    }
}

fn spawn_daemon_update_checker(
    state: Arc<Mutex<DaemonState>>,
    wake: Arc<tokio::sync::Notify>,
    mut shutdown: watch::Receiver<bool>,
) {
    const FIRST_CHECK_AFTER: Duration = Duration::from_secs(60);
    const CHECK_EVERY: Duration = Duration::from_secs(12 * 3600);
    tokio::spawn(async move {
        tokio::select! {
            _ = shutdown.changed() => return,
            _ = tokio::time::sleep(FIRST_CHECK_AFTER) => {}
        }
        loop {
            let should_check = state.lock().await.cfg.check_updates;
            if should_check {
                let _ = daemon_check_update(&state, None).await;
            }
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tokio::time::sleep(CHECK_EVERY) => {}
                _ = wake.notified() => {}
            }
        }
    });
}

async fn daemon_check_update(
    state: &Arc<Mutex<DaemonState>>,
    channel_override: Option<UpdateChannel>,
) -> UpdateInfo {
    let channel = {
        let mut st = state.lock().await;
        if st.update_info.busy() {
            return st.update_info.clone();
        }
        st.update_info.state = "checking".into();
        st.update_info.current = env!("CARGO_PKG_VERSION").into();
        st.update_info.message.clear();
        channel_override.unwrap_or_else(|| st.cfg.effective_update_channel())
    };

    let res = tokio::task::spawn_blocking(move || gh::latest_for_channel(&gh::effective_repo(), channel))
        .await
        .map_err(anyhow::Error::from)
        .and_then(|r| r);

    let mut st = state.lock().await;
    st.update_info.current = env!("CARGO_PKG_VERSION").into();
    match res {
        Ok(rel) => {
            let newer = gh::is_newer(&rel.version, env!("CARGO_PKG_VERSION"));
            let prev_latest = st.update_info.latest.clone();
            st.update_info.state = if newer { "available" } else { "up_to_date" }.into();
            st.update_info.latest = rel.version.clone();
            st.update_info.notes = rel.notes.clone();
            st.update_info.page = rel.page.clone();
            st.update_info.checked_unix = gh::unix_now();
            st.update_info.progress = 0;
            st.update_info.message.clear();
            if newer && prev_latest != rel.version {
                st.push_event("service", format!("发现新版本 {}（当前 {}）", rel.version, env!("CARGO_PKG_VERSION")));
            }
            st.update_release = newer.then_some(rel);
        }
        Err(e) => {
            tracing::warn!("daemon update check failed: {e:#}");
            st.update_info.state = "failed".into();
            st.update_info.message = format!("检查更新失败：{e:#}");
        }
    }
    st.update_info.clone()
}

async fn daemon_apply_update(state: &Arc<Mutex<DaemonState>>) -> Result<String> {
    if !is_root() {
        anyhow::bail!("后台服务未以管理员（root）身份运行，无法静默替换系统服务");
    }
    let Some(app_bundle) = gh::installed_service_app_bundle() else {
        anyhow::bail!("未找到已安装的 NyaRemoteControl.app 应用包，请从发布页下载 DMG 安装");
    };
    if gh::is_on_dmg_volume(&app_bundle) {
        anyhow::bail!("当前程序位于只读 DMG 卷宗（{}），请先拖入“应用程序”文件夹", app_bundle.display());
    }

    let rel = {
        let mut st = state.lock().await;
        if st.update_info.busy() {
            anyhow::bail!("正在检查或安装更新，请稍候");
        }
        let Some(rel) = st.update_release.clone() else {
            anyhow::bail!("没有可安装的新版本（请先检查更新）");
        };
        st.update_info.state = "downloading".into();
        st.update_info.progress = 0;
        st.update_info.message.clear();
        st.push_event("service", format!("开始下载新版本 {}", rel.version));
        rel
    };

    let from = env!("CARGO_PKG_VERSION").to_owned();
    let to = rel.version.clone();
    let to_bg = to.clone();
    let st_bg = state.clone();
    tokio::task::spawn_blocking(move || {
        let work_dir = gh::system_update_dir();
        let dl_dir = work_dir.join("download");
        let fallback_total = rel.installer.size.max(1);
        let mut last_pct = 0u32;
        let res = gh::download_installer(&rel, &dl_dir, &mut |done, total| {
            let pct = (done * 100 / total.unwrap_or(fallback_total).max(1)).min(100) as u32;
            if pct != last_pct {
                last_pct = pct;
                if let Ok(mut guard) = st_bg.try_lock() {
                    guard.update_info.progress = pct;
                }
            }
        })
        .and_then(|dmg| {
            if let Ok(mut guard) = st_bg.try_lock() {
                guard.update_info.state = "installing".into();
                guard.update_info.progress = 100;
                guard.update_info.message = format!("正在静默安装 {to_bg}，服务即将重启");
                guard.push_event("service", format!("安装 {to_bg}：服务即将重启"));
            }
            gh::launch_detached_updater(&gh::LaunchOptions {
                installer: dmg,
                app_bundle,
                work_dir,
                from,
                to: to_bg.clone(),
                service: true,
                wait_pid: None,
                relaunch_gui: false,
                relaunch_uid: None,
                status_file: None,
                lock_file: None,
            })
        });

        if let Err(e) = res {
            tracing::warn!("daemon apply update failed: {e:#}");
            if let Ok(mut guard) = st_bg.try_lock() {
                guard.update_info.state = "failed".into();
                guard.update_info.message = format!("更新失败：{e:#}");
                guard.push_event("other", format!("更新到 {to_bg} 失败：{e:#}"));
            }
        }
    });

    Ok(format!("正在后台下载并静默更新到 {to}（完成后服务会自动重启）"))
}

/// Apply an already-downloaded DMG handed over by the local GUI:
/// copies the DMG into a root-owned `0700` staging directory FIRST and re-verifies its SHA-256
/// against GitHub Releases before launching `nya-updater`, eliminating `/tmp` TOCTOU risks.
async fn daemon_apply_verified_dmg(state: &Arc<Mutex<DaemonState>>, req: &Value) -> Result<String> {
    if !is_root() {
        anyhow::bail!("后台服务未以 root 身份运行");
    }
    let dmg_src = PathBuf::from(
        req.get("dmg_path")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow::anyhow!("缺少 dmg_path"))?,
    );
    let req_bundle = PathBuf::from(
        req.get("app_bundle")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow::anyhow!("缺少 app_bundle"))?,
    );
    let wait_pid = req.get("wait_pid").and_then(Value::as_u64).map(|n| n as u32);
    let relaunch_uid = req.get("relaunch_uid").and_then(Value::as_u64).map(|n| n as u32);
    let status_file = req
        .get("status_file")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);
    let channel = match req.get("channel").and_then(Value::as_str).map(str::trim) {
        Some(raw) if !raw.is_empty() => UpdateChannel::parse(raw)
            .ok_or_else(|| anyhow::anyhow!("未知更新通道 {raw:?}（可选：stable / beta）"))?,
        _ => state.lock().await.cfg.effective_update_channel(),
    };

    let Some(expected_bundle) = gh::installed_service_app_bundle() else {
        anyhow::bail!("未找到已安装的服务应用包");
    };
    let canon_req = req_bundle.canonicalize().unwrap_or(req_bundle);
    let canon_exp = expected_bundle.canonicalize().unwrap_or(expected_bundle);
    if canon_req != canon_exp {
        anyhow::bail!(
            "当前运行的应用 ({}) 与后台服务绑定的应用 ({}) 不一致",
            canon_req.display(),
            canon_exp.display()
        );
    }
    if gh::is_on_dmg_volume(&canon_exp) {
        anyhow::bail!("不能更新只读 DMG 卷宗中的应用");
    }

    let to_ver = tokio::task::spawn_blocking(move || -> Result<String> {
        let work_dir = gh::system_update_dir();
        let stage_dir = work_dir.join("staged");
        std::fs::create_dir_all(&stage_dir)?;
        let _ = std::fs::set_permissions(&work_dir, std::fs::Permissions::from_mode(0o700));
        let _ = std::fs::set_permissions(&stage_dir, std::fs::Permissions::from_mode(0o700));

        let rel = gh::latest_for_channel(&gh::effective_repo(), channel)?;
        if !gh::is_newer(&rel.version, env!("CARGO_PKG_VERSION")) {
            anyhow::bail!("当前已是最新版本");
        }
        let want_sha = gh::fetch_expected_sha256(&rel)?;

        let staged_dmg = stage_dir.join(&rel.installer.name);
        std::fs::copy(&dmg_src, &staged_dmg)
            .map_err(|e| anyhow::anyhow!("复制安装包到受保护目录失败：{e}"))?;
        let _ = std::fs::set_permissions(&staged_dmg, std::fs::Permissions::from_mode(0o600));
        let got_sha = gh::sha256_file(&staged_dmg)?;
        if got_sha != want_sha {
            let _ = std::fs::remove_file(&staged_dmg);
            anyhow::bail!("安装包 SHA-256 校验未通过（实际 {got_sha}，期望 {want_sha}）");
        }

        gh::write_status_file(
            status_file.as_deref(),
            env!("CARGO_PKG_VERSION"),
            &rel.version,
            15,
            "正在等待旧版本退出…",
            false,
            true,
        );
        gh::launch_detached_updater(&gh::LaunchOptions {
            installer: staged_dmg,
            app_bundle: canon_exp,
            work_dir,
            from: env!("CARGO_PKG_VERSION").into(),
            to: rel.version.clone(),
            service: true,
            wait_pid,
            relaunch_gui: true,
            relaunch_uid,
            status_file,
            lock_file: None,
        })?;
        Ok(rel.version)
    })
    .await
    .map_err(anyhow::Error::from)??;

    {
        let mut st = state.lock().await;
        st.update_info.state = "installing".into();
        st.update_info.progress = 100;
        st.update_info.message = format!("正在静默安装 {to_ver}，服务即将重启");
        st.push_event("service", format!("安装 {to_ver}：服务即将重启"));
    }
    Ok(format!("正在静默安装 {to_ver}"))
}
