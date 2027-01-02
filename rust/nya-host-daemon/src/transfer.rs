//! Host-side bidirectional file transfer & clipboard file-offer coordinator
//! (supports both TLS/TCP `FileChannel` and QUIC `FILE` streams).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use nya_host_core::agent_tag;
use nya_proto::pb::{self, control_msg::Msg};
use nya_transport::{clipfiles, files};
use serde_json::json;
use tokio::io::AsyncRead;
use tokio::sync::{mpsc, oneshot};

struct SaveBatch {
    expected: u32,
    received: u32,
    top_paths: Vec<PathBuf>,
}

#[derive(Default)]
pub struct TransferHub {
    pub outgoing: Mutex<clipfiles::Outgoing>,
    pub incoming: clipfiles::Incoming,
    paste_waiters: Mutex<HashMap<u64, Vec<oneshot::Sender<bool>>>>,
    save_batches: Mutex<HashMap<u64, SaveBatch>>,
}

impl TransferHub {
    pub fn paste_cache_dir(uid: u32) -> PathBuf {
        // Use `/tmp` rather than `std::env::temp_dir()`: when `nya-host-daemon` runs as root,
        // `std::env::temp_dir()` points to `/var/folders/zz/.../T` (0700 root:wheel), which
        // Finder running as the logged-in user cannot traverse!
        let dir = PathBuf::from("/tmp").join(format!("nyaremote-clipcache-{uid}"));
        let _ = std::fs::create_dir_all(&dir);
        chown_for_user(&dir, &dir, uid);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
        }
        let prune_dir = dir.clone();
        std::thread::spawn(move || files::prune_cache(&prune_dir));
        dir
    }

    pub fn downloads_target_dir(agent_downloads: &str) -> PathBuf {
        let base = if !agent_downloads.is_empty() {
            PathBuf::from(agent_downloads)
        } else {
            std::env::var_os("HOME")
                .map(|h| PathBuf::from(h).join("Downloads"))
                .unwrap_or_else(|| PathBuf::from("/tmp"))
        };
        base.join("NyaRemoteControl")
    }

    /// Register an incoming `FileOffer` from the client and return the top-level target paths
    /// so `HostAgent` can put lazy `NSPasteboardItemDataProvider` promises on `NSPasteboard`.
    pub fn register_client_offer(&self, offer: &pb::FileOffer, uid: u32) -> Vec<String> {
        let cache = Self::paste_cache_dir(uid);
        self.incoming.register(offer, &cache);
        let offer_root = cache.join(format!("{:016x}", offer.transfer_id));
        files::top_level(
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

    /// Called when `HostAgent` hits `⌘V` on promised files (`PASTE_REQUEST_JSON`).
    /// Sends `FileRequest` to the controlling client if needed and awaits completion.
    pub async fn request_paste_and_wait(
        &self,
        transfer_id: u64,
        ctl_tx: &mpsc::UnboundedSender<pb::ControlMsg>,
    ) -> bool {
        let rx = {
            match self.incoming.paste(transfer_id) {
                clipfiles::Paste::Ready(_) => return true,
                clipfiles::Paste::Failed(_) | clipfiles::Paste::Unknown => return false,
                clipfiles::Paste::Request => {
                    let (tx, rx) = oneshot::channel();
                    self.paste_waiters
                        .lock()
                        .unwrap()
                        .entry(transfer_id)
                        .or_default()
                        .push(tx);
                    let _ = ctl_tx.send(pb::ControlMsg {
                        msg: Some(Msg::FileRequest(pb::FileRequest {
                            transfer_id,
                            purpose: pb::FilePurpose::Clipboard as i32,
                        })),
                    });
                    rx
                }
                clipfiles::Paste::Wait => {
                    let (tx, rx) = oneshot::channel();
                    self.paste_waiters
                        .lock()
                        .unwrap()
                        .entry(transfer_id)
                        .or_default()
                        .push(tx);
                    rx
                }
            }
        };
        tokio::time::timeout(std::time::Duration::from_secs(3600), rx)
            .await
            .ok()
            .and_then(|r| r.ok())
            .unwrap_or(false)
    }

    pub fn notify_paste_waiters(&self, transfer_id: u64, ok: bool) {
        if let Some(waiters) = self.paste_waiters.lock().unwrap().remove(&transfer_id) {
            for w in waiters {
                let _ = w.send(ok);
            }
        }
    }

    pub fn cancel_and_fail(&self, transfer_id: u64, reason: &str) {
        let _ = self.incoming.fail(transfer_id, reason.to_owned());
        self.notify_paste_waiters(transfer_id, false);
    }

    pub fn fail_all_on_disconnect(&self) {
        for tid in self.incoming.fail_all("连接已断开") {
            self.notify_paste_waiters(tid, false);
        }
    }
}

/// Handle one incoming file stream (from either TCP `FileChannel` or QUIC `stream_type::FILE`).
pub async fn receive_incoming_file<R: AsyncRead + Unpin>(
    hdr: pb::FileHeader,
    mut reader: R,
    file_link: Arc<files::FileLink>,
    hub: Arc<TransferHub>,
    ctl_tx: mpsc::UnboundedSender<pb::ControlMsg>,
    agent_tx: Option<mpsc::UnboundedSender<(u8, Vec<u8>)>>,
    agent_uid: u32,
    agent_downloads: String,
) {
    let purpose = pb::FilePurpose::try_from(hdr.purpose).unwrap_or(pb::FilePurpose::Unspecified);
    let cancel_flag = file_link.cancels().flag(hdr.transfer_id);
    let mut crx = files::Cancellable::new(&mut reader, cancel_flag);

    match purpose {
        pb::FilePurpose::ClipboardImage => {
            if let Ok(dib) = files::receive_to_vec(&mut crx, &hdr, files::MAX_IMAGE_BYTES).await {
                if let Some(tx) = agent_tx {
                    let _ = tx.send((agent_tag::SET_CLIPBOARD_IMAGE_DIB, dib));
                }
            }
        }
        pb::FilePurpose::ClipboardText => {
            if let Ok(bytes) = files::receive_to_vec(&mut crx, &hdr, files::MAX_TEXT_BYTES).await {
                if let Some(tx) = agent_tx {
                    let _ = tx.send((agent_tag::SET_CLIPBOARD_TEXT, bytes));
                }
            }
        }
        pb::FilePurpose::Clipboard => {
            let root = hub
                .incoming
                .root(hdr.transfer_id)
                .unwrap_or_else(|| TransferHub::paste_cache_dir(agent_uid).join(format!("{:016x}", hdr.transfer_id)));
            let res = files::receive_to_tree(&mut crx, &hdr, &root, |_| {}).await;
            if let Ok(ref saved) = res {
                chown_for_user(saved, &root, agent_uid);
            }
            if let Some(outcome) = hub.incoming.file_done(
                hdr.transfer_id,
                res.map(|_| ()).map_err(|e| format!("{e:#}")),
            ) {
                match outcome {
                    Ok(top_paths) => {
                        hub.notify_paste_waiters(hdr.transfer_id, true);
                        // If the client pushed clipboard files eagerly without waiting for NSPasteboard promise,
                        // also ensure they are placed on NSPasteboard when no waiter was active.
                        let _ = ctl_tx.send(pb::ControlMsg {
                            msg: Some(Msg::FileResult(pb::FileResult {
                                transfer_id: hdr.transfer_id,
                                ok: true,
                                message: String::new(),
                                saved_to: root.to_string_lossy().into_owned(),
                            })),
                        });
                        let _ = top_paths;
                    }
                    Err(msg) => {
                        hub.notify_paste_waiters(hdr.transfer_id, false);
                        let _ = ctl_tx.send(pb::ControlMsg {
                            msg: Some(Msg::FileResult(pb::FileResult {
                                transfer_id: hdr.transfer_id,
                                ok: false,
                                message: msg,
                                saved_to: String::new(),
                            })),
                        });
                    }
                }
            }
        }
        pb::FilePurpose::Save | pb::FilePurpose::Unspecified if hdr.purpose <= 1 => {
            // FilePurpose::Save (drag & drop / Send File to Host -> ~/Downloads/NyaRemoteControl)
            let dl_dir = TransferHub::downloads_target_dir(&agent_downloads);
            let is_tree = !hdr.path.is_empty() && (hdr.path.contains('/') || hdr.path.contains('\\'));
            let res = if is_tree {
                files::receive_to_tree(&mut crx, &hdr, &dl_dir, |_| {}).await
            } else {
                files::receive_to_dir(&mut crx, &hdr, &dl_dir, |_| {}).await
            };

            match res {
                Ok(saved) => {
                    chown_for_user(&saved, &dl_dir, agent_uid);
                    let top = if is_tree {
                        files::top_level(&dl_dir, [hdr.path.clone()])
                            .into_iter()
                            .next()
                            .unwrap_or(saved)
                    } else {
                        saved
                    };
                    let total_count = hdr.count.max(1);
                    let finished_paths = {
                        let mut batches = hub.save_batches.lock().unwrap();
                        let b = batches.entry(hdr.transfer_id).or_insert_with(|| SaveBatch {
                            expected: total_count,
                            received: 0,
                            top_paths: Vec::new(),
                        });
                        b.received += 1;
                        if !b.top_paths.contains(&top) {
                            b.top_paths.push(top);
                        }
                        if b.received >= b.expected {
                            batches.remove(&hdr.transfer_id).map(|done| done.top_paths)
                        } else {
                            None
                        }
                    };

                    if let Some(paths) = finished_paths {
                        if let Some(tx) = agent_tx {
                            let strs: Vec<String> =
                                paths.iter().map(|p| p.to_string_lossy().into_owned()).collect();
                            let payload = json!({ "paths": strs }).to_string().into_bytes();
                            let _ = tx.send((agent_tag::SET_CLIPBOARD_FILES_JSON, payload));
                        }
                        let _ = ctl_tx.send(pb::ControlMsg {
                            msg: Some(Msg::FileResult(pb::FileResult {
                                transfer_id: hdr.transfer_id,
                                ok: true,
                                message: String::new(),
                                saved_to: dl_dir.to_string_lossy().into_owned(),
                            })),
                        });
                    }
                }
                Err(e) => {
                    hub.save_batches.lock().unwrap().remove(&hdr.transfer_id);
                    let _ = ctl_tx.send(pb::ControlMsg {
                        msg: Some(Msg::FileResult(pb::FileResult {
                            transfer_id: hdr.transfer_id,
                            ok: false,
                            message: format!("{e:#}"),
                            saved_to: String::new(),
                        })),
                    });
                }
            }
        }
        _ => {}
    }
}

/// If the daemon runs as `root` while `agent_uid` is a logged-in user, ensure saved files
/// and intermediate directories belong to `agent_uid:staff` so the user can edit/delete them freely.
fn chown_for_user(leaf: &Path, stop_at: &Path, uid: u32) {
    if uid == 0 || unsafe { libc::geteuid() } != 0 {
        return;
    }
    let gid: libc::gid_t = 20; // `staff` on macOS
    let mut cur: Option<&Path> = Some(leaf);
    while let Some(p) = cur {
        if let Ok(c) = std::ffi::CString::new(p.as_os_str().as_encoded_bytes()) {
            unsafe {
                let _ = libc::chown(c.as_ptr(), uid, gid);
            }
        }
        if p == stop_at {
            break;
        }
        cur = p.parent();
    }
}
