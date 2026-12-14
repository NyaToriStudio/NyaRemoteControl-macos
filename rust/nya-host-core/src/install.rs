//! macOS LaunchDaemon & LaunchAgent installation, status inspection, and log tailing.

use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use nya_transport::identity::Identity;
use serde_json::Value;

use crate::{
    HostConfig, PairedStore, AGENT_SOCKET_PATH, CONTROL_SOCKET_PATH, STANDALONE_CONTROL_SOCKET_PATH,
    SYSTEM_DATA_DIR, SYSTEM_LOG_DIR,
};

pub const DAEMON_LABEL: &str = "com.nyaremote.host.daemon";
pub const AGENT_AQUA_LABEL: &str = "com.nyaremote.host.agent.aqua";
pub const AGENT_LOGIN_LABEL: &str = "com.nyaremote.host.agent.loginwindow";

pub const DAEMON_PLIST: &str = "/Library/LaunchDaemons/com.nyaremote.host.daemon.plist";
pub const AGENT_AQUA_PLIST: &str = "/Library/LaunchAgents/com.nyaremote.host.agent.aqua.plist";
pub const AGENT_LOGIN_PLIST: &str = "/Library/LaunchAgents/com.nyaremote.host.agent.loginwindow.plist";
pub const CLI_SYMLINK: &str = "/usr/local/bin/nya-server";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SvcState {
    NotInstalled,
    Stopped,
    Running,
    Pending,
    Unknown,
}

impl SvcState {
    pub fn key(self) -> &'static str {
        match self {
            SvcState::NotInstalled => "not_installed",
            SvcState::Stopped => "stopped",
            SvcState::Running => "running",
            SvcState::Pending => "pending",
            SvcState::Unknown => "unknown",
        }
    }
}

/// Returns UID of the user currently owning `/dev/console` (if an Aqua GUI session is active).
pub fn console_user_uid() -> Option<u32> {
    use std::os::unix::fs::MetadataExt;
    let meta = fs::metadata("/dev/console").ok()?;
    let uid = meta.uid();
    if uid > 0 && uid < 65534 {
        Some(uid)
    } else {
        None
    }
}

pub fn is_root() -> bool {
    unsafe { libc::geteuid() == 0 }
}

/// Inspect current LaunchDaemon / standalone service state.
pub fn service_state() -> SvcState {
    if UnixStream::connect(CONTROL_SOCKET_PATH).is_ok() {
        return SvcState::Running;
    }
    if UnixStream::connect(STANDALONE_CONTROL_SOCKET_PATH).is_ok() {
        return SvcState::Running;
    }
    if !Path::new(DAEMON_PLIST).exists() {
        return SvcState::NotInstalled;
    }
    // Plist exists; double-check launchd state.
    if let Ok(out) = Command::new("/bin/launchctl")
        .args(["print", &format!("system/{DAEMON_LABEL}")])
        .output()
    {
        if out.status.success() {
            let text = String::from_utf8_lossy(&out.stdout);
            if text.contains("state = running") {
                return SvcState::Running;
            }
        }
    }
    SvcState::Stopped
}

/// Verify whether the installed LaunchDaemon plist points to `expected_daemon_bin`.
pub fn service_points_here(expected_daemon_bin: &Path) -> Option<bool> {
    let raw = fs::read_to_string(DAEMON_PLIST).ok()?;
    let target = expected_daemon_bin.to_string_lossy();
    Some(raw.contains(target.as_ref()))
}

/// Resolve `Helpers` directory relative to `nya-server` or `/Applications/NyaRemoteControl.app`.
pub fn resolve_helpers_dir(explicit: Option<&Path>) -> Result<PathBuf> {
    if let Some(d) = explicit {
        if d.exists() {
            return Ok(d.to_path_buf());
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(parent) = exe.parent() {
            if parent.join("nya-host-daemon").exists() {
                return Ok(parent.to_path_buf());
            }
            // If called from Contents/MacOS/NyaRemoteControl -> ../Helpers
            if let Some(contents) = parent.parent() {
                let h = contents.join("Helpers");
                if h.join("nya-host-daemon").exists() {
                    return Ok(h);
                }
            }
        }
    }
    let default_helpers = PathBuf::from("/Applications/NyaRemoteControl.app/Contents/Helpers");
    if default_helpers.join("nya-host-daemon").exists() {
        return Ok(default_helpers);
    }
    bail!("找不到内置服务目录（Contents/Helpers/nya-host-daemon）")
}

fn resolve_agent_executable(helpers_dir: &Path) -> PathBuf {
    let bundled = helpers_dir.join("NyaHostAgent.app/Contents/MacOS/nya-host-agent");
    if bundled.exists() {
        bundled
    } else {
        helpers_dir.join("nya-host-agent")
    }
}

fn daemon_plist_xml(daemon_bin: &Path) -> String {
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{DAEMON_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>AbandonProcessGroup</key>
    <true/>
    <key>StandardOutPath</key>
    <string>{SYSTEM_LOG_DIR}/service.log</string>
    <key>StandardErrorPath</key>
    <string>{SYSTEM_LOG_DIR}/service.log</string>
</dict>
</plist>
"#,
        xml_escape(&daemon_bin.to_string_lossy())
    )
}

fn agent_plist_xml(label: &str, session_type: &str, agent_bin: &Path) -> String {
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{label}</string>
    <key>LimitLoadToSessionType</key>
    <string>{session_type}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{}</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>NYA_SESSION_TYPE</key>
        <string>{}</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>AbandonProcessGroup</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/nyaremote-helper-{}.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/nyaremote-helper-{}.log</string>
</dict>
</plist>
"#,
        xml_escape(&agent_bin.to_string_lossy()),
        session_type.to_ascii_lowercase(),
        session_type.to_ascii_lowercase(),
        session_type.to_ascii_lowercase()
    )
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

/// Install and start LaunchDaemon + Aqua/LoginWindow LaunchAgents (requires root).
pub fn install_service(port: Option<u16>, explicit_helpers: Option<&Path>) -> Result<String> {
    if !is_root() {
        bail!("需要管理员权限（请使用 sudo nya-server install 或在主界面点击开启）");
    }
    let helpers = resolve_helpers_dir(explicit_helpers)?;
    let daemon_bin = helpers.join("nya-host-daemon");
    let agent_bin = resolve_agent_executable(&helpers);
    let cli_bin = helpers.join("nya-server");

    if !daemon_bin.exists() {
        bail!("找不到 {}", daemon_bin.display());
    }
    if !agent_bin.exists() {
        bail!("找不到 {}", agent_bin.display());
    }

    // Prepare protected data dir (/Library/Application Support/NyaRemoteControl, mode 0700)
    // and system log dir (/Library/Logs/NyaRemoteControl, mode 0755).
    let data_dir = Path::new(SYSTEM_DATA_DIR);
    fs::create_dir_all(data_dir).with_context(|| format!("创建 {}", data_dir.display()))?;
    let _ = fs::set_permissions(data_dir, fs::Permissions::from_mode(0o700));

    let log_dir = Path::new(SYSTEM_LOG_DIR);
    fs::create_dir_all(log_dir).with_context(|| format!("创建 {}", log_dir.display()))?;
    let _ = fs::set_permissions(log_dir, fs::Permissions::from_mode(0o755));

    let mut cfg = HostConfig::load(data_dir).unwrap_or_default();
    if let Some(p) = port {
        cfg.port = p;
    }
    cfg.validate()?;
    cfg.save(data_dir)?;
    let paired = PairedStore::load_or_init(data_dir)?;
    let _ = Identity::load_or_create(data_dir)?;

    // Write LaunchDaemon and LaunchAgent plists (root:wheel, 0644).
    write_root_plist(Path::new(DAEMON_PLIST), &daemon_plist_xml(&daemon_bin))?;
    write_root_plist(Path::new(AGENT_AQUA_PLIST), &agent_plist_xml(AGENT_AQUA_LABEL, "Aqua", &agent_bin))?;
    write_root_plist(
        Path::new(AGENT_LOGIN_PLIST),
        &agent_plist_xml(AGENT_LOGIN_LABEL, "LoginWindow", &agent_bin),
    )?;

    // Best-effort macOS Application Firewall unblock for nya-host-daemon.
    let fw = "/usr/libexec/ApplicationFirewall/socketfilterfw";
    if Path::new(fw).exists() {
        let d = daemon_bin.to_string_lossy().into_owned();
        let _ = Command::new(fw).args(["--add", &d]).output();
        let _ = Command::new(fw).args(["--unblockapp", &d]).output();
    }

    // Best-effort /usr/local/bin/nya-server symlink for Terminal / SSH usage.
    if cli_bin.exists() {
        let _ = fs::create_dir_all("/usr/local/bin");
        let _ = fs::remove_file(CLI_SYMLINK);
        let _ = std::os::unix::fs::symlink(&cli_bin, CLI_SYMLINK);
    }

    // Reload LaunchDaemon and current Aqua user's LaunchAgent.
    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &format!("system/{DAEMON_LABEL}")])
        .output();
    let status = Command::new("/bin/launchctl")
        .args(["bootstrap", "system", DAEMON_PLIST])
        .status()
        .context("运行 launchctl bootstrap 失败")?;
    if !status.success() {
        // Fallback to legacy `launchctl load -w` if bootstrap reports already loaded.
        let _ = Command::new("/bin/launchctl").args(["load", "-w", DAEMON_PLIST]).status();
    }
    let _ = Command::new("/bin/launchctl")
        .args(["kickstart", "-k", &format!("system/{DAEMON_LABEL}")])
        .output();

    if let Some(uid) = console_user_uid() {
        let domain = format!("gui/{uid}");
        let _ = Command::new("/bin/launchctl")
            .args(["bootout", &format!("{domain}/{AGENT_AQUA_LABEL}")])
            .output();
        let _ = Command::new("/bin/launchctl")
            .args(["bootstrap", &domain, AGENT_AQUA_PLIST])
            .output();
        let _ = Command::new("/bin/launchctl")
            .args(["kickstart", "-k", &format!("{domain}/{AGENT_AQUA_LABEL}")])
            .output();
    }

    // Wait briefly for control socket to come up.
    for _ in 0..20 {
        if UnixStream::connect(CONTROL_SOCKET_PATH).is_ok() {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }

    Ok(format!(
        "已开启远程控制：后台服务已安装并启动（端口 UDP/TCP {}，配对码 {}）",
        cfg.port, paired.pairing_code
    ))
}

fn write_root_plist(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(path, content).with_context(|| format!("写入 {}", path.display()))?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o644))?;
    Ok(())
}

/// Uninstall LaunchDaemon + LaunchAgents (requires root).
pub fn uninstall_service(purge: bool) -> Result<String> {
    if !is_root() {
        bail!("需要管理员权限（请使用 sudo nya-server uninstall）");
    }
    if let Some(uid) = console_user_uid() {
        let _ = Command::new("/bin/launchctl")
            .args(["bootout", &format!("gui/{uid}/{AGENT_AQUA_LABEL}")])
            .output();
    }
    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &format!("system/{DAEMON_LABEL}")])
        .output();

    for p in [DAEMON_PLIST, AGENT_AQUA_PLIST, AGENT_LOGIN_PLIST, CONTROL_SOCKET_PATH, AGENT_SOCKET_PATH, CLI_SYMLINK] {
        let _ = fs::remove_file(p);
    }

    if purge {
        let _ = fs::remove_dir_all(SYSTEM_DATA_DIR);
        let _ = fs::remove_dir_all(SYSTEM_LOG_DIR);
        Ok("已关闭远程控制并清除所有配对数据与日志".into())
    } else {
        Ok("已关闭远程控制：后台服务已卸载（证书和配对记录已保留）".into())
    }
}

/// Start / stop / restart the installed LaunchDaemon + Aqua LaunchAgent (requires root).
pub fn control_service(start: bool, stop: bool) -> Result<String> {
    if !is_root() {
        bail!("需要管理员权限");
    }
    if !Path::new(DAEMON_PLIST).exists() {
        bail!("远程控制服务尚未安装");
    }
    if stop {
        if let Some(uid) = console_user_uid() {
            let _ = Command::new("/bin/launchctl")
                .args(["bootout", &format!("gui/{uid}/{AGENT_AQUA_LABEL}")])
                .output();
        }
        let _ = Command::new("/bin/launchctl")
            .args(["bootout", &format!("system/{DAEMON_LABEL}")])
            .output();
        let _ = fs::remove_file(CONTROL_SOCKET_PATH);
        let _ = fs::remove_file(AGENT_SOCKET_PATH);
    }
    if start {
        let _ = Command::new("/bin/launchctl")
            .args(["bootstrap", "system", DAEMON_PLIST])
            .output();
        let _ = Command::new("/bin/launchctl")
            .args(["kickstart", "-k", &format!("system/{DAEMON_LABEL}")])
            .output();
        if let Some(uid) = console_user_uid() {
            let domain = format!("gui/{uid}");
            let _ = Command::new("/bin/launchctl")
                .args(["bootstrap", &domain, AGENT_AQUA_PLIST])
                .output();
            let _ = Command::new("/bin/launchctl")
                .args(["kickstart", "-k", &format!("{domain}/{AGENT_AQUA_LABEL}")])
                .output();
        }
        for _ in 0..20 {
            if UnixStream::connect(CONTROL_SOCKET_PATH).is_ok() {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }
    Ok(match (start, stop) {
        (true, true) => "服务已重启".into(),
        (true, false) => "服务已启动".into(),
        _ => "服务已停止".into(),
    })
}

/// Send a JSON line command synchronously to a running daemon over Unix socket.
pub fn send_control_cmd(cmd: &str, mut args: Value) -> Result<Value> {
    let paths = [CONTROL_SOCKET_PATH, STANDALONE_CONTROL_SOCKET_PATH];
    let mut last_err = None;
    for path in paths {
        if !Path::new(path).exists() {
            continue;
        }
        match send_control_to(path, cmd, &mut args) {
            Ok(v) => return Ok(v),
            Err(e) => last_err = Some(e),
        }
    }
    Err(last_err.unwrap_or_else(|| anyhow::anyhow!("被控端服务没有运行")))
}

pub fn send_control_to(sock_path: &str, cmd: &str, args: &mut Value) -> Result<Value> {
    let mut stream = UnixStream::connect(sock_path)
        .with_context(|| format!("连接控制通道 {sock_path} 失败"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    if !args.is_object() {
        *args = serde_json::json!({});
    }
    args.as_object_mut().unwrap().insert("cmd".into(), Value::String(cmd.into()));
    let mut line = serde_json::to_string(args)?;
    line.push('\n');
    stream.write_all(line.as_bytes())?;
    stream.flush()?;

    let mut reader = BufReader::new(stream);
    let mut resp = String::new();
    reader.read_line(&mut resp)?;
    let parsed: Value = serde_json::from_str(resp.trim()).context("解析服务响应失败")?;
    if parsed.get("ok").and_then(Value::as_bool) == Some(true) {
        Ok(parsed.get("data").cloned().unwrap_or(Value::Null))
    } else {
        let msg = parsed
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("服务返回未知错误");
        bail!("{msg}")
    }
}

/// Tail the last `max_lines` lines of a named host log file (`service`, `helper`, `gui`, `standalone`, `vdd-test`).
pub fn tail_log(name: &str, max_lines: usize) -> String {
    let user_home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
    let candidates: Vec<PathBuf> = match name {
        "service" => vec![
            PathBuf::from(format!("{SYSTEM_LOG_DIR}/service.log")),
            PathBuf::from(format!("{SYSTEM_LOG_DIR}/daemon.out.log")),
            PathBuf::from(format!("{SYSTEM_LOG_DIR}/daemon.err.log")),
            PathBuf::from("/tmp/nyaremote-service.log"),
        ],
        "helper" => vec![
            PathBuf::from("/tmp/nyaremote-helper-aqua.log"),
            PathBuf::from("/tmp/nyaremote-helper-loginwindow.log"),
            PathBuf::from(format!("{SYSTEM_LOG_DIR}/agent.log")),
        ],
        "gui" => vec![PathBuf::from(format!(
            "{user_home}/Library/Logs/NyaRemoteControl/client.log"
        ))],
        "standalone" => vec![PathBuf::from("/tmp/nyaremote-standalone.log")],
        "vdd-test" => vec![PathBuf::from("/tmp/nyaremote-vdd.log")],
        _ => vec![PathBuf::from(format!("{SYSTEM_LOG_DIR}/service.log"))],
    };

    let mut combined = Vec::new();
    for p in candidates {
        if let Ok(raw) = fs::read_to_string(&p) {
            if !raw.trim().is_empty() {
                for l in raw.lines() {
                    combined.push(l.to_owned());
                }
            }
        }
    }
    if combined.is_empty() {
        return String::new();
    }
    let start = combined.len().saturating_sub(max_lines);
    combined[start..].join("\n")
}
