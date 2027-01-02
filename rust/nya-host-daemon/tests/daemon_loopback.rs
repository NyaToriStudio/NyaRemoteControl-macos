//! End-to-end integration tests:
//! `nya-macos-core` Client <-> `nya-host-daemon` (QUIC + TLS/TCP FileChannel + Control Socket + Print Spool) <-> mock HostAgent.

use std::time::Duration;

use nya_host_core::install::send_control_to;
use nya_host_core::agent_tag;
use nya_host_daemon::{start_daemon, DaemonOptions};
use nya_macos_core::session::{Next, Session, StartConfig};
use nya_proto::frame::frame_flags;
use nya_proto::pb;
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;

async fn write_agent_pkt(stream: &mut UnixStream, tag: u8, payload: &[u8]) {
    let mut hdr = [0u8; 5];
    hdr[0] = tag;
    hdr[1..5].copy_from_slice(&(payload.len() as u32).to_le_bytes());
    stream.write_all(&hdr).await.unwrap();
    stream.write_all(payload).await.unwrap();
}

#[test]
fn client_connects_to_host_daemon_and_receives_agent_video() {
    let base = std::env::temp_dir().join(format!("nya-daemon-e2e-{}", nya_proto::now_us()));
    let _ = std::fs::remove_dir_all(&base);
    let host_dir = base.join("host");
    let client_dir = base.join("client");
    let dl_dir = base.join("downloads");
    let ctl_sock = base.join("ctl.sock");
    let agent_sock = base.join("agent.sock");
    std::fs::create_dir_all(&host_dir).unwrap();
    std::fs::create_dir_all(&client_dir).unwrap();
    std::fs::create_dir_all(&dl_dir).unwrap();

    let rt = tokio::runtime::Runtime::new().unwrap();
    let dl_dir_str = dl_dir.to_string_lossy().into_owned();
    let (running, agent_task) = rt.block_on(async {
        let running = start_daemon(DaemonOptions {
            data_dir: host_dir.clone(),
            control_sock: ctl_sock.clone(),
            agent_sock: agent_sock.clone(),
            bind_override: Some("127.0.0.1:0".parse().unwrap()),
        })
        .await
        .unwrap();

        let asock = agent_sock.clone();
        let dl_s = dl_dir_str.clone();
        let agent_task = tokio::spawn(async move {
            let mut stream = UnixStream::connect(&asock).await.unwrap();

            // Send AGENT_HELLO_JSON + real 2880x1800 Retina DISPLAY_INFO_JSON
            let hello = json!({
                "session_type": "aqua",
                "uid": unsafe { libc::geteuid() },
                "downloads_dir": dl_s,
                "screen_recording": true,
                "accessibility": true,
                "av1_hw": false,
            })
            .to_string();
            write_agent_pkt(&mut stream, agent_tag::AGENT_HELLO_JSON, hello.as_bytes()).await;

            let displays = json!([{
                "id": 1,
                "name": "Built-in Retina Display",
                "width": 2880,
                "height": 1800,
                "x": 0,
                "y": 0,
                "refresh_hz": 120,
                "primary": true,
                "is_virtual": false,
                "virtual_index": 0,
                "hdr": true,
            }])
            .to_string();
            write_agent_pkt(&mut stream, agent_tag::DISPLAY_INFO_JSON, displays.as_bytes()).await;

            loop {
                let mut hdr = [0u8; 5];
                stream.read_exact(&mut hdr).await.unwrap();
                let len = u32::from_le_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
                let mut cmd_buf = vec![0u8; len];
                stream.read_exact(&mut cmd_buf).await.unwrap();
                if hdr[0] == agent_tag::START_CAPTURE {
                    break;
                }
            }

            // 1. Push V2 HEVC keyframe (slot=0, 1280x720, 4:4:4)
            let mut frame = Vec::new();
            frame.push(0xFE); // V2 marker
            frame.push(0); // slot 0
            frame.extend_from_slice(&1280u16.to_le_bytes());
            frame.extend_from_slice(&720u16.to_le_bytes());
            frame.push(pb::Codec::Hevc as u8);
            frame.push(pb::Chroma::Yuv444 as u8);
            frame.extend_from_slice(&frame_flags::KEYFRAME.to_le_bytes());
            frame.extend_from_slice(&987654u64.to_le_bytes());
            frame.extend_from_slice(&300u32.to_le_bytes()); // capture_us
            frame.extend_from_slice(&1200u32.to_le_bytes()); // encode_us
            frame.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0xAA, 0xBB]);
            write_agent_pkt(&mut stream, agent_tag::VIDEO_FRAME, &frame).await;

            // 2. Push CursorShape + CursorState + ClipboardText from HostAgent -> Client
            let mut shape = Vec::new();
            shape.extend_from_slice(&42u32.to_le_bytes());
            shape.extend_from_slice(&2u16.to_le_bytes());
            shape.extend_from_slice(&2u16.to_le_bytes());
            shape.extend_from_slice(&1i16.to_le_bytes());
            shape.extend_from_slice(&1i16.to_le_bytes());
            shape.extend_from_slice(&[255u8; 16]); // 2x2 RGBA
            write_agent_pkt(&mut stream, agent_tag::CURSOR_SHAPE, &shape).await;

            let mut cstate = Vec::new();
            cstate.extend_from_slice(&42u32.to_le_bytes());
            cstate.push(1);
            cstate.extend_from_slice(&500i32.to_le_bytes());
            cstate.extend_from_slice(&300i32.to_le_bytes());
            cstate.extend_from_slice(&0u32.to_le_bytes());
            write_agent_pkt(&mut stream, agent_tag::CURSOR_STATE, &cstate).await;

            let mut caret = Vec::new();
            caret.push(1); // visible
            caret.extend_from_slice(&12345u32.to_le_bytes()); // x
            caret.extend_from_slice(&23456u32.to_le_bytes()); // y
            caret.extend_from_slice(&120u32.to_le_bytes());   // width
            caret.extend_from_slice(&1400u32.to_le_bytes());  // height
            caret.extend_from_slice(&0u32.to_le_bytes());     // slot
            write_agent_pkt(&mut stream, agent_tag::CARET_STATE, &caret).await;

            write_agent_pkt(&mut stream, agent_tag::CLIPBOARD_TEXT, "来自被控Mac的剪贴板".as_bytes()).await;

            tokio::time::sleep(Duration::from_millis(900)).await;
        });
        (running, agent_task)
    });

    // Verify control socket `status` returns inline QR `<svg`, `status_public` exposes
    // `sync_client_relays`, and `sync_client_relays` works automatically + with `force: true`!
    let ctl_path = ctl_sock.to_string_lossy().into_owned();
    let pub_st = send_control_to(&ctl_path, "status_public", &mut json!({})).unwrap();
    assert_eq!(pub_st["sync_client_relays"], true);

    let sync_res = send_control_to(
        &ctl_path,
        "sync_client_relays",
        &mut json!({
            "relays": [{ "server": "127.0.0.1:47199", "token": "tok-sync", "enabled": false }],
            "discovery_key": "shared-group-key",
        }),
    )
    .unwrap();
    assert_eq!(sync_res["synced"], true);
    assert_eq!(sync_res["changed"], true);

    let mut full_status = send_control_to(&ctl_path, "status", &mut json!({})).unwrap();
    assert_eq!(full_status["config"]["discovery_key"], "shared-group-key");
    assert_eq!(full_status["config"]["relays"][0]["server"], "127.0.0.1:47199");

    // Even if an older `server.toml` had `sync_client_relays = false`, `sync_client_relays`
    // automatically heals back to unified shared mode (`sync_client_relays = true`) and syncs!
    let mut legacy_cfg = full_status["config"].clone();
    legacy_cfg["sync_client_relays"] = json!(false);
    legacy_cfg["relays"] = json!([]);
    send_control_to(&ctl_path, "set_config", &mut json!({ "config": legacy_cfg })).unwrap();
    let synced2 = send_control_to(
        &ctl_path,
        "sync_client_relays",
        &mut json!({
            "relays": [{ "server": "127.0.0.1:47198", "token": "tok-2", "enabled": false }],
            "discovery_key": "key-2",
        }),
    )
    .unwrap();
    assert_eq!(synced2["synced"], true);
    full_status = send_control_to(&ctl_path, "status", &mut json!({})).unwrap();
    assert_eq!(full_status["config"]["sync_client_relays"], true);
    assert_eq!(full_status["config"]["relays"][0]["server"], "127.0.0.1:47198");
    assert_eq!(full_status["config"]["discovery_key"], "key-2");

    let qr = full_status
        .get("invite")
        .and_then(|i| i.get("qr"))
        .and_then(Value::as_str)
        .unwrap_or("");
    assert!(qr.starts_with("<svg"), "expected inline QR SVG in daemon status");

    let cfg = StartConfig {
        address: running.local_addr.to_string(),
        pairing_code: running.pairing_code.clone(),
        ..Default::default()
    };
    let session = Session::start(&client_dir, cfg).unwrap();

    // Also drop a simulated CUPS PDF job into `<host_dir>/print-spool` to verify remote print delivery!
    let spool_dir = host_dir.join("print-spool");
    std::fs::create_dir_all(&spool_dir).unwrap();
    std::fs::write(spool_dir.join("101-测试发票.pdf"), b"%PDF-1.4 mock print job").unwrap();

    let mut got_connected = false;
    let mut got_cursor_shape = false;
    let mut got_caret_state = false;
    let mut got_clipboard_text = false;
    let mut got_print_pdf = false;

    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while std::time::Instant::now() < deadline {
        if let Next::Item(ev) = session.poll_event(Duration::from_millis(150)) {
            match ev["type"].as_str().unwrap_or("") {
                "connected" => got_connected = true,
                "cursor_shape" if ev["id"] == 42 => got_cursor_shape = true,
                "caret_state"
                    if ev["visible"] == true
                        && ev["x"] == 12345
                        && ev["y"] == 23456
                        && ev["height"] == 1400 =>
                {
                    got_caret_state = true;
                }
                "clipboard_text" if ev["text"] == "来自被控Mac的剪贴板" => got_clipboard_text = true,
                "print_pdf" => got_print_pdf = true,
                _ => {}
            }
            if got_connected && got_cursor_shape && got_caret_state && got_clipboard_text && got_print_pdf {
                break;
            }
        }
    }
    assert!(got_connected, "client did not pair & connect");
    assert!(got_cursor_shape, "client did not receive cursor_shape from HostAgent");
    assert!(got_caret_state, "client did not receive caret_state from HostAgent");
    assert!(got_clipboard_text, "client did not receive clipboard_text from HostAgent");
    assert!(got_print_pdf, "client did not receive spooled CUPS PDF print job");

    match session.next_video(Duration::from_secs(3)) {
        Next::Item(v) => {
            assert_eq!(v.header.width, 1280);
            assert_eq!(v.header.height, 720);
            assert_eq!(v.header.chroma, pb::Chroma::Yuv444 as u8);
            assert_eq!(v.payload(), &[0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0xAA, 0xBB]);
        }
        _ => panic!("client did not receive V2 video frame relayed from HostAgent"),
    }

    // Verify `status_public` shows the live connected operator!
    let pub_st = send_control_to(&ctl_path, "status_public", &mut json!({})).unwrap();
    assert!(pub_st.get("session").is_some_and(|s| s.is_object()), "expected active session in status_public");

    session.stop();
    let _ = rt.block_on(agent_task);
    running.stop();
    let _ = std::fs::remove_dir_all(&base);
}
