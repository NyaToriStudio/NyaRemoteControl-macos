//! C FFI surface for `NyaRemoteControl-macos` Swift app.

pub mod config;
pub mod gate;
pub mod launcher;
pub mod net;
pub mod session;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;
use std::time::Duration;

use nya_proto::frame::datagram_type;
use nya_proto::pb::{self, control_msg::Msg, input_msg::Ev};
use serde_json::json;

use crate::config::SharedFolder;
use crate::launcher::AppController;
use crate::session::{build_shares, NetCmd, Next, Session, StartConfig};

#[repr(C)]
pub struct NyaVideoFrameMeta {
    pub length: u32,
    pub flags: u32,
    pub frame_id: u64,
    pub capture_ts_us: u64,
    pub width: u32,
    pub height: u32,
    pub codec: u32,
    pub slot: u32,
    pub chroma: u32,
    pub hdr: bool,
}

fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned()
}

fn into_c_string(s: String) -> *mut c_char {
    CString::new(s).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn nya_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[no_mangle]
pub extern "C" fn nya_is_update_in_progress() -> bool {
    nya_host_core::update::is_update_in_progress()
}

#[no_mangle]
pub extern "C" fn nya_app_create(
    data_dir: *const c_char,
    decode_summary: *const c_char,
) -> *mut AppController {
    let dir = PathBuf::from(cstr_to_string(data_dir));
    let dec = cstr_to_string(decode_summary);
    Box::into_raw(Box::new(AppController::new(dir, dec)))
}

#[no_mangle]
pub extern "C" fn nya_app_free(app: *mut AppController) {
    if !app.is_null() {
        unsafe {
            let _ = Box::from_raw(app);
        }
    }
}

#[no_mangle]
pub extern "C" fn nya_app_call_json(
    app: *mut AppController,
    cmd: *const c_char,
    args_json: *const c_char,
) -> *mut c_char {
    if app.is_null() {
        return into_c_string(json!({ "ok": false, "error": "null app handle" }).to_string());
    }
    let app = unsafe { &*app };
    let cmd = cstr_to_string(cmd);
    let args_str = cstr_to_string(args_json);
    let args = if args_str.is_empty() {
        serde_json::Value::Null
    } else {
        serde_json::from_str(&args_str).unwrap_or(serde_json::Value::Null)
    };
    let resp = match app.call(&cmd, args) {
        Ok(data) => json!({ "ok": true, "data": data }),
        Err(err) => json!({ "ok": false, "error": err }),
    };
    into_c_string(resp.to_string())
}

#[no_mangle]
pub extern "C" fn nya_app_poll_event(app: *mut AppController, timeout_ms: i32) -> *mut c_char {
    if app.is_null() {
        return std::ptr::null_mut();
    }
    let app = unsafe { &*app };
    match app.poll_event(Duration::from_millis(timeout_ms.max(0) as u64)) {
        Some(v) => into_c_string(v.to_string()),
        None => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn nya_parse_invite(text: *const c_char) -> *mut c_char {
    let text = cstr_to_string(text);
    let Some(inv) = nya_transport::invite::Invite::parse(&text) else {
        return std::ptr::null_mut();
    };
    let relays = nya_transport::invite::Invite::parse_relays(&text);
    let out = json!({
        "name": inv.name,
        "addresses": inv.addresses,
        "fingerprint": inv.fingerprint.map(|f| f.to_hex()).unwrap_or_default(),
        "relays": relays,
        "code": inv.code,
        "link": inv.to_link_with_relays(&relays),
    });
    into_c_string(out.to_string())
}

#[no_mangle]
pub extern "C" fn nya_session_start(
    data_dir: *const c_char,
    config_json: *const c_char,
    err_out: *mut *mut c_char,
) -> *mut Session {
    let dir = PathBuf::from(cstr_to_string(data_dir));
    let cfg_raw = cstr_to_string(config_json);
    let res = serde_json::from_str::<StartConfig>(&cfg_raw)
        .map_err(anyhow::Error::from)
        .and_then(|cfg| Session::start(&dir, cfg));
    match res {
        Ok(s) => Box::into_raw(Box::new(s)),
        Err(e) => {
            if !err_out.is_null() {
                unsafe {
                    *err_out = into_c_string(format!("{e:#}"));
                }
            }
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn nya_session_stop(session: *mut Session) {
    if !session.is_null() {
        unsafe { (*session).stop() };
    }
}

#[no_mangle]
pub extern "C" fn nya_session_free(session: *mut Session) {
    if !session.is_null() {
        let s = unsafe { Box::from_raw(session) };
        s.stop();
    }
}

#[no_mangle]
pub extern "C" fn nya_session_poll_event(session: *mut Session, timeout_ms: i32) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    let s = unsafe { &*session };
    match s.poll_event(Duration::from_millis(timeout_ms.max(0) as u64)) {
        Next::Item(v) => into_c_string(v.to_string()),
        Next::Timeout | Next::Closed => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn nya_session_submit_pairing_code(session: *mut Session, code: *const c_char) {
    if session.is_null() {
        return;
    }
    let s = unsafe { &*session };
    let c = cstr_to_string(code);
    s.shared.submit_pairing_code(if c.is_empty() { None } else { Some(c) });
}

#[no_mangle]
pub extern "C" fn nya_session_accept_fingerprint(session: *mut Session, accept: bool) {
    if !session.is_null() {
        unsafe { (*session).shared.submit_verify(accept) };
    }
}

#[no_mangle]
pub extern "C" fn nya_session_next_video(
    session: *mut Session,
    buf: *mut u8,
    buf_cap: usize,
    meta_out: *mut NyaVideoFrameMeta,
    timeout_ms: i32,
) -> i32 {
    if session.is_null() || buf.is_null() || meta_out.is_null() {
        return -1;
    }
    let s = unsafe { &*session };
    let v = match s.next_video(Duration::from_millis(timeout_ms.max(0) as u64)) {
        Next::Item(v) => v,
        Next::Timeout => return 0,
        Next::Closed => return -1,
    };
    let payload = v.payload();
    let len = payload.len();
    let meta = NyaVideoFrameMeta {
        length: len as u32,
        flags: v.header.flags as u32,
        frame_id: v.header.frame_id,
        capture_ts_us: v.header.capture_ts_us,
        width: v.header.width as u32,
        height: v.header.height as u32,
        codec: v.header.codec as u32,
        slot: v.slot,
        chroma: v.header.chroma as u32,
        hdr: v.hdr,
    };
    unsafe {
        *meta_out = meta;
    }
    if len > buf_cap {
        s.put_back_video(v);
        return -2;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(payload.as_ptr(), buf, len);
    }
    len as i32
}

#[no_mangle]
pub extern "C" fn nya_session_next_audio(
    session: *mut Session,
    buf: *mut u8,
    buf_cap: usize,
    timeout_ms: i32,
) -> i32 {
    if session.is_null() || buf.is_null() {
        return -1;
    }
    let s = unsafe { &*session };
    let pkt = match s.next_audio(Duration::from_millis(timeout_ms.max(0) as u64)) {
        Next::Item(a) => a,
        Next::Timeout => return 0,
        Next::Closed => return -1,
    };
    let len = pkt.len().min(buf_cap);
    unsafe {
        std::ptr::copy_nonoverlapping(pkt.as_ptr(), buf, len);
    }
    len as i32
}

#[no_mangle]
pub extern "C" fn nya_session_send_mic_opus(
    session: *mut Session,
    opus_data: *const u8,
    opus_len: usize,
    ts_us: u64,
) {
    if session.is_null() || opus_data.is_null() || opus_len == 0 {
        return;
    }
    let s = unsafe { &*session };
    let seq = s.mic_seq.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let payload = unsafe { std::slice::from_raw_parts(opus_data, opus_len) };
    let mut dg = Vec::with_capacity(13 + opus_len);
    dg.push(datagram_type::MIC);
    dg.extend_from_slice(&seq.to_le_bytes());
    dg.extend_from_slice(&ts_us.to_le_bytes());
    dg.extend_from_slice(payload);
    let _ = s.shared.cmds.send(NetCmd::Mic(dg));
}

// ---------------------------------------------------------------------------
// Adaptive Audio Jitter Buffer (48 kHz stereo planar float32)
// ---------------------------------------------------------------------------

struct JitterState {
    jb: nya_jitter::JitterBuffer,
    epoch: std::time::Instant,
    scratch: Vec<f32>,
}

pub struct NyaAudioJitterHandle {
    inner: std::sync::Mutex<JitterState>,
}

#[no_mangle]
pub extern "C" fn nya_audio_jitter_create() -> *mut NyaAudioJitterHandle {
    Box::into_raw(Box::new(NyaAudioJitterHandle {
        inner: std::sync::Mutex::new(JitterState {
            jb: nya_jitter::JitterBuffer::new(),
            epoch: std::time::Instant::now(),
            scratch: Vec::with_capacity(4096),
        }),
    }))
}

#[no_mangle]
pub extern "C" fn nya_audio_jitter_free(jb: *mut NyaAudioJitterHandle) {
    if !jb.is_null() {
        unsafe { drop(Box::from_raw(jb)) };
    }
}

#[no_mangle]
pub extern "C" fn nya_audio_jitter_reset(jb: *mut NyaAudioJitterHandle) {
    if jb.is_null() {
        return;
    }
    let h = unsafe { &*jb };
    if let Ok(mut st) = h.inner.lock() {
        st.jb.reset();
    }
}

#[no_mangle]
pub extern "C" fn nya_audio_jitter_push_planar(
    jb: *mut NyaAudioJitterHandle,
    seq: u32,
    sender_ts_us: u64,
    left: *const f32,
    right: *const f32,
    frames: u32,
) -> bool {
    if jb.is_null() || left.is_null() || right.is_null() || frames == 0 {
        return false;
    }
    let h = unsafe { &*jb };
    let n = frames as usize;
    let l = unsafe { std::slice::from_raw_parts(left, n) };
    let r = unsafe { std::slice::from_raw_parts(right, n) };
    let Ok(mut st) = h.inner.lock() else { return false };
    let now_us = st.epoch.elapsed().as_micros() as u64;
    st.jb.push(seq, sender_ts_us, now_us, |out| {
        out.reserve(n * 2);
        for i in 0..n {
            out.push(l[i]);
            out.push(r[i]);
        }
    })
}

#[no_mangle]
pub extern "C" fn nya_audio_jitter_pull_planar(
    jb: *mut NyaAudioJitterHandle,
    max_frames: u32,
    device_queued: u32,
    out_left: *mut f32,
    out_right: *mut f32,
) -> u32 {
    if jb.is_null() || out_left.is_null() || out_right.is_null() || max_frames == 0 {
        return 0;
    }
    let h = unsafe { &*jb };
    let Ok(mut st) = h.inner.lock() else { return 0 };
    let now_us = st.epoch.elapsed().as_micros() as u64;
    let JitterState { jb, scratch, .. } = &mut *st;
    scratch.clear();
    let pulled = jb.pull(now_us, max_frames as usize, device_queued as usize, scratch);
    let dst_l = unsafe { std::slice::from_raw_parts_mut(out_left, pulled) };
    let dst_r = unsafe { std::slice::from_raw_parts_mut(out_right, pulled) };
    for i in 0..pulled {
        dst_l[i] = nya_jitter::soft_limit(scratch[i * 2]);
        dst_r[i] = nya_jitter::soft_limit(scratch[i * 2 + 1]);
    }
    pulled as u32
}

fn send_input(session: *mut Session, ev: Ev) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::Input(pb::InputMsg { ev: Some(ev) }));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_send_mouse_abs(session: *mut Session, x: u32, y: u32, slot: u32) {
    send_input(session, Ev::MouseAbs(pb::MouseAbs { x, y, slot }));
}

#[no_mangle]
pub extern "C" fn nya_session_send_mouse_rel(session: *mut Session, dx: i32, dy: i32) {
    send_input(session, Ev::MouseRel(pb::MouseRel { dx, dy }));
}

#[no_mangle]
pub extern "C" fn nya_session_send_mouse_button(session: *mut Session, button: u32, down: bool) {
    send_input(
        session,
        Ev::MouseButton(pb::MouseButtonEv {
            button: button as i32,
            down,
        }),
    );
}

#[no_mangle]
pub extern "C" fn nya_session_send_wheel(session: *mut Session, dx: i32, dy: i32) {
    send_input(session, Ev::Wheel(pb::Wheel { dx, dy }));
}

#[no_mangle]
pub extern "C" fn nya_session_send_key(
    session: *mut Session,
    scancode: u32,
    extended: bool,
    down: bool,
) {
    send_input(
        session,
        Ev::Key(pb::Key {
            scancode,
            extended,
            down,
        }),
    );
}

#[no_mangle]
pub extern "C" fn nya_session_send_text(session: *mut Session, utf8_text: *const c_char) {
    let text = cstr_to_string(utf8_text);
    if !text.is_empty() {
        send_input(session, Ev::Text(pb::TextInput { text }));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_send_release_all(session: *mut Session) {
    send_input(session, Ev::ReleaseAll(pb::ReleaseAll {}));
}

#[no_mangle]
pub extern "C" fn nya_session_send_sas(session: *mut Session) {
    if !session.is_null() {
        unsafe { (*session).shared.control(Msg::SendSas(pb::SendSas {})) };
    }
}

#[no_mangle]
pub extern "C" fn nya_session_send_gamepad(
    session: *mut Session,
    index: u32,
    connected: bool,
    buttons: u32,
    left_trigger: u32,
    right_trigger: u32,
    lx: i32,
    ly: i32,
    rx: i32,
    ry: i32,
) {
    send_input(
        session,
        Ev::Gamepad(pb::Gamepad {
            index,
            connected,
            buttons,
            left_trigger,
            right_trigger,
            lx,
            ly,
            rx,
            ry,
        }),
    );
}

#[no_mangle]
pub extern "C" fn nya_session_request_keyframe(session: *mut Session, slot: u32) {
    if !session.is_null() {
        unsafe { (*session).shared.control(Msg::RequestKeyframe(pb::RequestKeyframe { slot })) };
    }
}

#[no_mangle]
pub extern "C" fn nya_session_switch_display(
    session: *mut Session,
    slot: u32,
    display_id: u32,
) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SwitchDisplay { slot, display_id });
    }
}

#[no_mangle]
pub extern "C" fn nya_session_stop_stream(session: *mut Session, slot: u32) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::StopStream(slot));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_set_mode(session: *mut Session, mode: *const c_char) {
    if session.is_null() {
        return;
    }
    let m = match cstr_to_string(mode).as_str() {
        "game" => pb::StreamMode::Game as i32,
        _ => pb::StreamMode::Office as i32,
    };
    unsafe { (*session).shared.control(Msg::SetMode(pb::SetMode { mode: m })) };
}

#[no_mangle]
pub extern "C" fn nya_session_set_display_setup(
    session: *mut Session,
    vd_count: u32,
    physical_off: bool,
    block_input: bool,
    vd_width: u32,
    vd_height: u32,
    scale_percent: u32,
) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SetDisplaySetup {
            vd_count,
            physical_off,
            block_input,
            vd_width,
            vd_height,
            scale_percent,
        });
    }
}

#[no_mangle]
pub extern "C" fn nya_session_set_bitrate_policy(session: *mut Session, policy: *const c_char) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SetBitratePolicy(cstr_to_string(policy)));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_set_transport(session: *mut Session, transport: *const c_char) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SetTransport(cstr_to_string(transport)));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_set_route(
    session: *mut Session,
    route_mode: *const c_char,
    preferred_relay: *const c_char,
) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SetRoute {
            route_mode: cstr_to_string(route_mode),
            preferred_relay: cstr_to_string(preferred_relay),
        });
    }
}

#[no_mangle]
pub extern "C" fn nya_session_send_client_stats(
    session: *mut Session,
    decode_ms_p50: f32,
    render_ms_p50: f32,
    frames_dropped: u32,
    fps: u32,
) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::ClientStats {
            decode_ms_p50,
            render_ms_p50,
            frames_dropped,
            fps,
        });
    }
}

#[no_mangle]
pub extern "C" fn nya_session_set_clipboard_text(session: *mut Session, utf8_text: *const c_char) {
    if session.is_null() {
        return;
    }
    let text = cstr_to_string(utf8_text);
    if !text.is_empty() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SendTextClipboard(text));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_set_clipboard_text_bytes(
    session: *mut Session,
    utf8_data: *const u8,
    utf8_len: usize,
) {
    if session.is_null() || utf8_data.is_null() || utf8_len == 0 {
        return;
    }
    let bytes = unsafe { std::slice::from_raw_parts(utf8_data, utf8_len) };
    let text = String::from_utf8_lossy(bytes).into_owned();
    if !text.is_empty() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SendTextClipboard(text));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_set_clipboard_image_dib(
    session: *mut Session,
    dib_data: *const u8,
    dib_len: usize,
) {
    if session.is_null() || dib_data.is_null() || dib_len == 0 {
        return;
    }
    let bytes = unsafe { std::slice::from_raw_parts(dib_data, dib_len) }.to_vec();
    let s = unsafe { &*session };
    let _ = s.shared.cmds.send(NetCmd::SendImage(bytes));
}

#[no_mangle]
pub extern "C" fn nya_session_offer_clipboard_files(
    session: *mut Session,
    paths_json: *const c_char,
) {
    if session.is_null() {
        return;
    }
    let raw = cstr_to_string(paths_json);
    if let Ok(paths) = serde_json::from_str::<Vec<PathBuf>>(&raw) {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::OfferFiles(paths));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_send_files(session: *mut Session, paths_json: *const c_char) {
    if session.is_null() {
        return;
    }
    let raw = cstr_to_string(paths_json);
    if let Ok(paths) = serde_json::from_str::<Vec<PathBuf>>(&raw) {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SendFiles(paths));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_request_clipboard_files(
    session: *mut Session,
    transfer_id: u64,
    for_paste: bool,
) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::RequestFiles { transfer_id, for_paste });
    }
}

#[no_mangle]
pub extern "C" fn nya_session_fetch_clipboard_offer(
    session: *mut Session,
    transfer_id: u64,
    timeout_ms: u32,
) -> bool {
    if session.is_null() {
        return false;
    }
    let s = unsafe { &*session };
    let timeout = Duration::from_millis(timeout_ms.max(1000) as u64);
    s.shared.fetch_clipboard_offer(transfer_id, timeout)
}

#[no_mangle]
pub extern "C" fn nya_session_cancel_transfer(session: *mut Session, transfer_id: u64) {
    if !session.is_null() {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::CancelTransfer(transfer_id));
    }
}

#[no_mangle]
pub extern "C" fn nya_session_take_control(session: *mut Session, kick: bool) {
    if !session.is_null() {
        unsafe { (*session).shared.control(Msg::TakeControl(pb::TakeControl { kick })) };
    }
}

#[no_mangle]
pub extern "C" fn nya_session_update_shared_folders(
    session: *mut Session,
    folders_json: *const c_char,
) {
    if session.is_null() {
        return;
    }
    let raw = cstr_to_string(folders_json);
    if let Ok(folders) = serde_json::from_str::<Vec<SharedFolder>>(&raw) {
        let s = unsafe { &*session };
        let _ = s.shared.cmds.send(NetCmd::SetShares(build_shares(&folders)));
    }
}
