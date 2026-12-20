//! `nya-server`: macOS command-line management tool for NyaRemoteControl host,
//! matching Windows `nya-server.exe`. Without arguments, opens the main app on its "本机" page.

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{bail, Context, Result};
use clap::{Parser, Subcommand};
use nya_host_core::install::{
    control_service, install_service, is_root, resolve_helpers_dir, send_control_cmd,
    service_state, uninstall_service, SvcState,
};
use nya_host_core::update::{self as gh, ApplyOptions, LaunchOptions, UpdateChannel, UpdateInfo};
use nya_host_core::{computer_name, default_data_dir, HostConfig, PairedStore};
use nya_transport::identity::Identity;
use nya_transport::pairing::PairingKey;
use serde_json::{json, Value};

#[derive(Parser)]
#[command(
    name = "nya-server",
    version,
    about = "NyaRemoteControl macOS 本机（被控端）命令行工具（不带参数运行打开主程序的“本机”页）"
)]
struct Cli {
    #[command(subcommand)]
    cmd: Option<Cmd>,
}

#[derive(Subcommand)]
enum Cmd {
    /// 安装并启动 macOS 后台远程控制服务（需要管理员权限 sudo）
    Install {
        #[arg(long)]
        port: Option<u16>,
        #[arg(long, hide = true)]
        helpers_dir: Option<PathBuf>,
    },
    /// 卸载后台远程控制服务（需要管理员权限 sudo）
    Uninstall {
        /// 同时删除证书、配对信息和日志
        #[arg(long)]
        purge: bool,
    },
    /// 启动已安装的后台服务（需要管理员权限 sudo）
    Start,
    /// 停止运行中的后台服务（需要管理员权限 sudo）
    Stop,
    /// 重启后台服务（需要管理员权限 sudo）
    Restart,
    /// 查看被控端运行状态、当前连接和最近事件
    Status,
    /// 查看或重新生成配对码
    Pair {
        /// 重新生成配对码（旧配对码失效，已配对客户端不受影响）
        #[arg(long)]
        reset: bool,
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 查看或移除已配对的客户端
    Clients {
        /// 移除指定指纹（前缀即可）的客户端
        #[arg(long)]
        remove: Option<String>,
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 查看或修改被控设置（server.toml）；服务运行中立即生效
    Config {
        /// 修改一项，可重复，例如 --set port=47101 --set swap_cmd_ctrl=true
        #[arg(long = "set", value_name = "KEY=VALUE")]
        set: Vec<String>,
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 断开当前的远程连接
    Disconnect,
    /// 检查新版本；加 --install 静默下载并安装（服务会自动停止、替换应用包、重启，失败自动恢复旧版本）
    Update {
        #[arg(long)]
        install: bool,
        /// 更新通道：stable（稳定版）或 beta（Beta 版，含预发布）；默认跟随配置或当前版本
        #[arg(long, value_name = "stable|beta")]
        channel: Option<String>,
    },
    /// 独立后台更新进程入口（由主程序或后台服务拷贝后启动）
    #[command(name = "apply-update", hide = true)]
    ApplyUpdate {
        #[arg(long)]
        installer: PathBuf,
        #[arg(long)]
        app_bundle: PathBuf,
        #[arg(long)]
        work_dir: PathBuf,
        #[arg(long)]
        from: String,
        #[arg(long)]
        to: String,
        #[arg(long)]
        service: bool,
        #[arg(long)]
        wait_pid: Option<u32>,
        #[arg(long)]
        relaunch_gui: bool,
        #[arg(long)]
        relaunch_uid: Option<u32>,
        #[arg(long)]
        status_file: Option<PathBuf>,
        #[arg(long)]
        lock_file: Option<PathBuf>,
    },
    /// 管理员授权同步暂存并向 launchd 注册一次性更新任务（由 osascript 调用）
    #[command(name = "stage-update", hide = true)]
    StageUpdate {
        #[arg(long)]
        installer: PathBuf,
        #[arg(long)]
        app_bundle: PathBuf,
        #[arg(long)]
        work_dir: PathBuf,
        #[arg(long)]
        from: String,
        #[arg(long)]
        to: String,
        #[arg(long)]
        service: bool,
        #[arg(long)]
        wait_pid: Option<u32>,
        #[arg(long)]
        relaunch_gui: bool,
        #[arg(long)]
        relaunch_uid: Option<u32>,
        #[arg(long)]
        status_file: Option<PathBuf>,
        #[arg(long)]
        lock_file: Option<PathBuf>,
    },
    /// 在指定登录用户的 Mach bootstrap 与 UID/GID 下重新打开 .app（由 launchctl asuser 调用）
    #[command(name = "open-bundle", hide = true)]
    OpenBundle {
        #[arg(long)]
        uid: u32,
        #[arg(long)]
        app_bundle: PathBuf,
    },
    /// 运行被控端硬件、权限与音频诊断
    Diag {
        /// 把结果另存到文件
        #[arg(long)]
        out: Option<PathBuf>,
    },
    /// 安装“打印到 NyaRemoteControl 客户端”虚拟 PDF 打印机（需要管理员权限 sudo）
    #[command(name = "install-printer")]
    InstallPrinter {
        #[arg(long, hide = true)]
        backend_src: Option<PathBuf>,
    },
}

fn main() {
    let cli = Cli::parse();
    if let Err(e) = real_main(cli) {
        eprintln!("错误：{e:#}");
        std::process::exit(1);
    }
}

fn real_main(cli: Cli) -> Result<()> {
    let Some(cmd) = cli.cmd else {
        return open_main_app_host_page();
    };
    match cmd {
        Cmd::Install { port, helpers_dir } => {
            let msg = install_service(port, helpers_dir.as_deref())?;
            println!("{msg}");
            Ok(())
        }
        Cmd::Uninstall { purge } => {
            let msg = uninstall_service(purge)?;
            println!("{msg}");
            Ok(())
        }
        Cmd::Start => {
            println!("{}", control_service(true, false)?);
            Ok(())
        }
        Cmd::Stop => {
            println!("{}", control_service(false, true)?);
            Ok(())
        }
        Cmd::Restart => {
            println!("{}", control_service(true, true)?);
            Ok(())
        }
        Cmd::Status => print_status(),
        Cmd::Pair { reset, data_dir } => cmd_pair(reset, data_dir),
        Cmd::Clients { remove, data_dir } => cmd_clients(remove, data_dir),
        Cmd::Config { set, data_dir } => cmd_config(&set, data_dir),
        Cmd::Disconnect => {
            let res = send_control_cmd("disconnect", json!({ "reason": "被控端命令行断开了连接" }))?;
            let msg = res.as_str().unwrap_or("已断开当前远程连接");
            println!("{msg}");
            Ok(())
        }
        Cmd::Update { install, channel } => cmd_update(install, channel.as_deref()),
        Cmd::ApplyUpdate {
            installer,
            app_bundle,
            work_dir,
            from,
            to,
            service,
            wait_pid,
            relaunch_gui,
            relaunch_uid,
            status_file,
            lock_file,
        } => gh::apply_update(ApplyOptions {
            installer,
            app_bundle,
            work_dir,
            from,
            to,
            service,
            wait_pid,
            relaunch_gui,
            relaunch_uid,
            status_file,
            lock_file,
        }),
        Cmd::StageUpdate {
            installer,
            app_bundle,
            work_dir,
            from,
            to,
            service,
            wait_pid,
            relaunch_gui,
            relaunch_uid,
            status_file,
            lock_file,
        } => gh::stage_elevated_update(ApplyOptions {
            installer,
            app_bundle,
            work_dir,
            from,
            to,
            service,
            wait_pid,
            relaunch_gui,
            relaunch_uid,
            status_file,
            lock_file,
        }),
        Cmd::OpenBundle { uid, app_bundle } => gh::open_bundle_as_user(uid, &app_bundle),
        Cmd::Diag { out } => cmd_diag(out.as_deref()),
        Cmd::InstallPrinter { backend_src } => install_cups_printer(backend_src.as_deref()),
    }
}

fn open_main_app_host_page() -> Result<()> {
    if let Ok(exe) = std::env::current_exe() {
        // Check Contents/Helpers/nya-server -> Contents/MacOS/NyaRemoteControl
        if let Some(contents) = exe.parent().and_then(|p| p.parent()) {
            let mac_bin = contents.join("MacOS/NyaRemoteControl");
            if mac_bin.exists() {
                Command::new(&mac_bin)
                    .args(["--page", "host"])
                    .spawn()
                    .with_context(|| format!("无法打开 {}", mac_bin.display()))?;
                return Ok(());
            }
        }
    }
    let app = Path::new("/Applications/NyaRemoteControl.app");
    if app.exists() {
        Command::new("/usr/bin/open")
            .args(["-a", "/Applications/NyaRemoteControl.app", "--args", "--page", "host"])
            .spawn()
            .context("无法打开 /Applications/NyaRemoteControl.app")?;
        return Ok(());
    }
    bail!("找不到 NyaRemoteControl.app")
}

fn print_status() -> Result<()> {
    let st = service_state();
    let Ok(data) = send_control_cmd("status_public", json!({})) else {
        println!(
            "被控端没有运行（状态：{}）",
            match st {
                SvcState::NotInstalled => "未安装",
                SvcState::Stopped => "已停止",
                _ => "未连接",
            }
        );
        return Ok(());
    };
    let ver = data.get("server_version").and_then(Value::as_str).unwrap_or(env!("CARGO_PKG_VERSION"));
    let name = data.get("server_name").and_then(Value::as_str).unwrap_or("");
    let listen = data.get("listen").and_then(Value::as_str).unwrap_or("");
    let listen_err = data.get("listen_error").and_then(Value::as_str).unwrap_or("");
    println!("NyaRemoteControl macOS 服务  版本 {ver}");
    println!("名称：{}", if name.is_empty() { computer_name() } else { name.to_owned() });
    if listen.is_empty() {
        println!("监听：!! {listen_err}");
    } else {
        println!("监听：UDP/TCP {listen}");
    }
    if let Some(fp) = data.get("fingerprint").and_then(Value::as_str) {
        if !fp.is_empty() {
            println!("证书指纹：{fp}");
        }
    }
    if let Some(h) = data.get("host").and_then(Value::as_object) {
        let running = h.get("running").and_then(Value::as_bool).unwrap_or(false);
        let sess = h.get("console_session").and_then(Value::as_u64).unwrap_or(0);
        if running {
            println!("采集进程：运行中（会话 {sess}）");
        } else {
            println!("采集进程：未运行");
        }
    } else {
        println!("采集进程：未运行");
    }

    if let Some(c) = data.get("session").and_then(Value::as_object) {
        println!(
            "当前连接：{} {}  {}",
            c.get("client_name").and_then(Value::as_str).unwrap_or(""),
            c.get("client_version").and_then(Value::as_str).unwrap_or(""),
            c.get("remote_addr").and_then(Value::as_str).unwrap_or("")
        );
        if let Some(s) = data
            .get("host")
            .and_then(|h| h.get("stream"))
            .and_then(Value::as_str)
        {
            if !s.is_empty() {
                println!("  画面：{s}");
            }
        }
    } else {
        println!("当前连接：无");
    }

    if let Some(viewers) = data.get("viewers").and_then(Value::as_array) {
        for v in viewers {
            println!(
                "正在观看：{} {}  {}",
                v.get("client_name").and_then(Value::as_str).unwrap_or(""),
                v.get("client_version").and_then(Value::as_str).unwrap_or(""),
                v.get("remote_addr").and_then(Value::as_str).unwrap_or("")
            );
        }
    }

    if let Some(upd) = data.get("update").and_then(Value::as_object) {
        let st = upd.get("state").and_then(Value::as_str).unwrap_or("idle");
        let latest = upd.get("latest").and_then(Value::as_str).unwrap_or("");
        if st == "available" && !latest.is_empty() {
            println!("新版本：发现 {latest}（运行 nya-server update --install 或在“关于与诊断”中静默更新）");
        }
    }

    if let Some(recent) = data.get("recent").and_then(Value::as_array) {
        if !recent.is_empty() {
            println!("最近事件：");
            for e in recent.iter().take(15) {
                let unix = e.get("unix").and_then(Value::as_u64).unwrap_or(0);
                let kind = e.get("kind").and_then(Value::as_str).unwrap_or("other");
                let text = e.get("text").and_then(Value::as_str).unwrap_or("");
                println!("  {}  [{kind}] {text}", format_unix(unix));
            }
        }
    }
    Ok(())
}

fn cmd_pair(reset: bool, data_dir: Option<PathBuf>) -> Result<()> {
    if data_dir.is_none() {
        if reset {
            if let Ok(d) = send_control_cmd("reset_pairing_code", json!({})) {
                let code = d.get("pairing_code").and_then(Value::as_str).unwrap_or("");
                let fp = d.get("fingerprint").and_then(Value::as_str).unwrap_or("");
                println!("已重新生成配对码（已配对的客户端不受影响）");
                println!("配对码：{code}");
                if !fp.is_empty() {
                    println!("证书指纹：{fp}");
                }
                println!("（运行中的服务，已立即生效）");
                return Ok(());
            }
        } else if let Ok(d) = send_control_cmd("status", json!({})) {
            let code = d.get("pairing_code").and_then(Value::as_str).unwrap_or("");
            let fp = d.get("fingerprint").and_then(Value::as_str).unwrap_or("");
            println!("配对码：{code}");
            println!("证书指纹：{fp}");
            println!("（运行中的服务）");
            return Ok(());
        }
    }

    let dir = data_dir.unwrap_or_else(default_data_dir);
    let mut store = PairedStore::load_or_init(&dir)
        .with_context(|| format!("无法读取 {}（可能需要 sudo）", dir.display()))?;
    let id = Identity::load_or_create(&dir)?;
    if reset {
        store.pairing_code = PairingKey::generate().to_code();
        store.save(&dir)?;
        println!("已重新生成配对码（已配对的客户端不受影响）");
    }
    println!("配对码：{}", store.pairing_code);
    println!("证书指纹：{}", id.fingerprint().to_hex());
    println!("（数据目录：{}）", dir.display());
    Ok(())
}

fn cmd_clients(remove: Option<String>, data_dir: Option<PathBuf>) -> Result<()> {
    if data_dir.is_none() {
        if let Some(ref fp) = remove {
            if let Ok(d) = send_control_cmd("remove_client", json!({ "fingerprint": fp })) {
                println!("已移除匹配的客户端");
                print_client_array(d.get("clients"));
                return Ok(());
            }
        } else if let Ok(d) = send_control_cmd("status", json!({})) {
            print_client_array(d.get("clients"));
            return Ok(());
        }
    }

    let dir = data_dir.unwrap_or_else(default_data_dir);
    let mut store = PairedStore::load_or_init(&dir)
        .with_context(|| format!("无法读取 {}（可能需要 sudo）", dir.display()))?;
    if let Some(fp) = remove {
        let before = store.clients.len();
        store.clients.retain(|c| !c.fingerprint.starts_with(&fp));
        store.save(&dir)?;
        println!("已移除 {} 台客户端", before.saturating_sub(store.clients.len()));
    }
    if store.clients.is_empty() {
        println!("没有已配对的客户端");
    } else {
        for c in &store.clients {
            let short = &c.fingerprint[..16.min(c.fingerprint.len())];
            println!("{short}  {}  {}", c.name, c.paired_at);
        }
    }
    Ok(())
}

fn print_client_array(arr: Option<&Value>) {
    let Some(list) = arr.and_then(Value::as_array) else {
        println!("没有已配对的客户端");
        return;
    };
    if list.is_empty() {
        println!("没有已配对的客户端");
        return;
    }
    for c in list {
        let fp = c.get("fingerprint").and_then(Value::as_str).unwrap_or("");
        let short = &fp[..16.min(fp.len())];
        let name = c.get("name").and_then(Value::as_str).unwrap_or("");
        let at = c.get("paired_at").and_then(Value::as_str).unwrap_or("");
        println!("{short}  {name}  {at}");
    }
}

fn cmd_config(set: &[String], data_dir: Option<PathBuf>) -> Result<()> {
    if data_dir.is_none() {
        if let Ok(d) = send_control_cmd("status", json!({})) {
            if let Some(cval) = d.get("config") {
                let mut cfg: HostConfig = serde_json::from_value(cval.clone())?;
                if !set.is_empty() {
                    cfg = apply_settings(&cfg, set)?;
                    cfg.validate()?;
                    let _ = send_control_cmd("set_config", json!({ "config": cfg }))?;
                    println!("配置已保存并生效");
                }
                print!("{}", toml::to_string_pretty(&cfg)?);
                println!("（运行中的服务）");
                return Ok(());
            }
        }
    }

    let dir = data_dir.unwrap_or_else(default_data_dir);
    let mut cfg = HostConfig::load(&dir)
        .with_context(|| format!("无法读取 {}（可能需要 sudo）", dir.display()))?;
    if !set.is_empty() {
        cfg = apply_settings(&cfg, set)?;
        cfg.validate()?;
        cfg.save(&dir)?;
        println!("配置已保存到 {}", dir.join("server.toml").display());
    }
    print!("{}", toml::to_string_pretty(&cfg)?);
    println!("（数据目录：{}）", dir.display());
    Ok(())
}

fn apply_settings(cfg: &HostConfig, set: &[String]) -> Result<HostConfig> {
    let mut table = toml::Table::try_from(cfg)?;
    for kv in set {
        let Some((k, v)) = kv.split_once('=') else {
            bail!("{kv:?} 不是 KEY=VALUE 形式");
        };
        let k = k.trim();
        let Some(old) = table.get(k) else {
            bail!(
                "没有设置项 {k:?}（可用：{}）",
                table.keys().cloned().collect::<Vec<_>>().join(", ")
            );
        };
        let v = v.trim();
        let new = match old {
            toml::Value::String(_) => toml::Value::String(v.to_owned()),
            _ => toml::from_str::<toml::Table>(&format!("v = {v}"))
                .ok()
                .and_then(|mut t| t.remove("v"))
                .filter(|n| n.same_type(old))
                .ok_or_else(|| anyhow::anyhow!("{k} 的值 {v:?} 类型不对"))?,
        };
        table.insert(k.to_owned(), new);
    }
    Ok(table.try_into()?)
}

fn cmd_diag(out: Option<&Path>) -> Result<()> {
    let mut lines = Vec::new();
    lines.push("NyaRemoteControl macOS 被控端诊断报告".to_owned());
    lines.push("========================================".to_owned());
    lines.push(format!("计算机名称: {}", computer_name()));

    if let Ok(sw) = Command::new("/usr/bin/sw_vers").output() {
        for l in String::from_utf8_lossy(&sw.stdout).lines() {
            lines.push(format!("系统版本:   {}", l.trim()));
        }
    }
    if let Ok(arch) = Command::new("/usr/bin/uname").arg("-m").output() {
        lines.push(format!(
            "处理器架构: {}",
            String::from_utf8_lossy(&arch.stdout).trim()
        ));
    }
    lines.push(format!("服务状态:   {}", service_state().key()));

    // Invoke nya-host-agent --diag if available for live GPU/Display/TCC/Encoder probe.
    if let Ok(helpers) = resolve_helpers_dir(None) {
        let agent = {
            let b = helpers.join("NyaHostAgent.app/Contents/MacOS/nya-host-agent");
            if b.exists() {
                b
            } else {
                helpers.join("nya-host-agent")
            }
        };
        if agent.exists() {
            if let Ok(o) = Command::new(&agent).arg("--diag").output() {
                let s = String::from_utf8_lossy(&o.stdout);
                if !s.trim().is_empty() {
                    lines.push(String::new());
                    lines.push(s.trim().to_owned());
                }
            }
        }
    }

    // Check optional components
    let has_cups = Path::new("/usr/libexec/cups/backend/nyaremote-pdf").exists();
    let has_bh = Path::new("/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver").exists()
        || Path::new("/Library/Audio/Plug-Ins/HAL/NyaVirtualMic.driver").exists();
    lines.push(String::new());
    lines.push("外设组件状态:".to_owned());
    lines.push(format!(
        "  虚拟 PDF 打印机 (CUPS): {}",
        if has_cups { "已安装" } else { "未安装" }
    ));
    lines.push(format!(
        "  虚拟声卡 (BlackHole):   {}",
        if has_bh { "已安装" } else { "未安装" }
    ));

    let report = lines.join("\n") + "\n";
    if let Some(path) = out {
        if let Some(p) = path.parent() {
            let _ = fs::create_dir_all(p);
        }
        fs::write(path, &report).with_context(|| format!("写入 {}", path.display()))?;
    }
    print!("{report}");
    Ok(())
}

fn install_cups_printer(explicit_src: Option<&Path>) -> Result<()> {
    if !is_root() {
        bail!("安装虚拟打印机需要管理员权限（sudo nya-server install-printer）");
    }
    let src = if let Some(s) = explicit_src {
        s.to_path_buf()
    } else if let Ok(helpers) = resolve_helpers_dir(None) {
        helpers
            .parent()
            .unwrap_or(&helpers)
            .join("Resources/CupsBackend/nyaremote-pdf")
    } else {
        PathBuf::from("/Applications/NyaRemoteControl.app/Contents/Resources/CupsBackend/nyaremote-pdf")
    };
    if !src.exists() {
        bail!("找不到 CUPS 后端脚本 {}", src.display());
    }

    let dst_dir = Path::new("/usr/libexec/cups/backend");
    fs::create_dir_all(dst_dir)?;
    let dst = dst_dir.join("nyaremote-pdf");
    fs::copy(&src, &dst).with_context(|| format!("复制到 {}", dst.display()))?;
    // CUPS requires root-owned 0700 backend to run with root privileges for spool writing.
    fs::set_permissions(&dst, fs::Permissions::from_mode(0o700))?;

    let spool = Path::new("/Library/Application Support/NyaRemoteControl/print-spool");
    fs::create_dir_all(spool)?;
    fs::set_permissions(spool, fs::Permissions::from_mode(0o755))?;

    // Register printer queue via lpadmin.
    let ppd_candidates = [
        "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/PrintCore.framework/Resources/Generic.ppd",
        "/Library/Printers/PPDs/Contents/Resources/Generic.ppd",
    ];
    let mut args = vec![
        "-p",
        "NyaRemoteControl_Printer",
        "-E",
        "-v",
        "nyaremote-pdf:/",
        "-D",
        "打印到 NyaRemoteControl 客户端",
        "-L",
        "NyaRemoteControl 远程客户端",
    ];
    if let Some(ppd) = ppd_candidates.iter().find(|p| Path::new(p).exists()) {
        args.push("-P");
        args.push(ppd);
    } else {
        args.push("-m");
        args.push("drv:///sample.drv/generic.ppd");
    }
    let out = Command::new("/usr/sbin/lpadmin")
        .args(&args)
        .output()
        .context("运行 lpadmin 失败")?;
    if !out.status.success() {
        bail!("注册打印机失败：{}", String::from_utf8_lossy(&out.stderr).trim());
    }
    let _ = Command::new("/usr/sbin/cupsenable").arg("NyaRemoteControl_Printer").output();
    let _ = Command::new("/usr/sbin/cupsaccept").arg("NyaRemoteControl_Printer").output();
    println!("已安装打印机“打印到 NyaRemoteControl 客户端”");
    Ok(())
}

fn cmd_update(install: bool, channel_arg: Option<&str>) -> Result<()> {
    let channel_override = match channel_arg {
        Some(raw) => Some(
            UpdateChannel::parse(raw)
                .ok_or_else(|| anyhow::anyhow!("未知更新通道 {raw:?}（可选：stable / beta）"))?,
        ),
        None => None,
    };

    // 1. Prefer delegating through the running LaunchDaemon when reachable.
    let check_payload = match channel_override {
        Some(ch) => json!({ "channel": ch.as_str() }),
        None => json!({}),
    };
    if let Ok(val) = send_control_cmd("update_check", check_payload) {
        if let Ok(info) = serde_json::from_value::<UpdateInfo>(val) {
            println!(
                "当前版本 {}，最新版本 {}",
                info.current,
                if info.latest.is_empty() { "未知" } else { &info.latest }
            );
            match info.state.as_str() {
                "available" if install => match send_control_cmd("update_apply", json!({})) {
                    Ok(v) => {
                        println!("{}", v.as_str().unwrap_or("已启动静默更新"));
                        return Ok(());
                    }
                    Err(e) if !is_root() => {
                        bail!("{e:#}（可使用 sudo nya-server update --install 执行更新）");
                    }
                    Err(_) => {
                        // Fall through to direct CLI update when we are already root.
                    }
                },
                "available" => {
                    println!("有新版本，运行 nya-server update --install 静默更新（{}）", info.page);
                    return Ok(());
                }
                "failed" => bail!("{}", info.message),
                _ => {
                    println!("已经是最新版本");
                    return Ok(());
                }
            }
        }
    }

    // 2. Standalone check & update (when background service is not running).
    let current = env!("CARGO_PKG_VERSION");
    let channel = channel_override.unwrap_or_else(|| {
        HostConfig::load(&default_data_dir())
            .map(|c| c.effective_update_channel())
            .unwrap_or_else(|_| UpdateChannel::default_for_version(current))
    });
    let rel = gh::latest_for_channel(&gh::effective_repo(), channel)?;
    let newer = gh::is_newer(&rel.version, current);
    println!("当前版本 {current}，最新版本 {}", rel.version);
    if !newer {
        println!("已经是最新版本");
        return Ok(());
    }
    if !install {
        println!("有新版本，运行 nya-server update --install 静默更新（{}）", rel.page);
        return Ok(());
    }

    let Some(app_bundle) = gh::installed_service_app_bundle().or_else(gh::current_app_bundle) else {
        bail!("未找到已安装的 NyaRemoteControl.app，请前往发布页下载 DMG：{}", rel.page);
    };
    if gh::is_on_dmg_volume(&app_bundle) {
        bail!("当前程序位于只读 DMG 卷宗中，请先将 NyaRemoteControl.app 拖入“应用程序”文件夹");
    }
    let has_service = gh::service_targets_bundle(&app_bundle);
    let parent_writable = app_bundle.parent().is_some_and(gh::dir_is_writable);
    if (has_service || !parent_writable) && !is_root() {
        bail!("替换应用包或更新后台服务需要管理员权限，请运行：sudo nya-server update --install");
    }

    let work_dir = if is_root() {
        gh::system_update_dir()
    } else {
        gh::user_update_dir()
    };
    let dl_dir = work_dir.join("download");
    println!("正在下载 {} …", rel.installer.name);
    let mut last_pct = 0u32;
    let total_hint = rel.installer.size.max(1);
    let dmg = gh::download_installer(&rel, &dl_dir, &mut |done, total| {
        let pct = (done * 100 / total.unwrap_or(total_hint).max(1)).min(100) as u32;
        if pct >= last_pct + 10 || pct == 100 {
            last_pct = pct;
            println!("  下载进度：{pct}%");
        }
    })?;
    println!("校验通过，正在启动独立后台更新程序替换 {} …", app_bundle.display());
    gh::launch_detached_updater(&LaunchOptions {
        installer: dmg,
        app_bundle,
        work_dir,
        from: current.into(),
        to: rel.version.clone(),
        service: has_service,
        wait_pid: None,
        relaunch_gui: false,
        relaunch_uid: None,
        status_file: None,
        lock_file: None,
    })?;
    println!("后台静默更新已启动（目标版本 {}）", rel.version);
    Ok(())
}

fn format_unix(t: u64) -> String {
    unsafe {
        let tt = t as libc::time_t;
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&tt, &mut tm).is_null() {
            return format!("{t}");
        }
        format!(
            "{:02}-{:02} {:02}:{:02}:{:02}",
            tm.tm_mon + 1,
            tm.tm_mday,
            tm.tm_hour,
            tm.tm_min,
            tm.tm_sec
        )
    }
}
