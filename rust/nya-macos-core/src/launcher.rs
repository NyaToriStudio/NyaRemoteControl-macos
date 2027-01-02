//! JSON RPC handler for `common/web/src/client` so Swift's WKWebView only
//! needs to forward `{cmd, args}` to Rust and emit state updates back.

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crossbeam_channel::{Receiver, Sender};
use nya_host_core::install::send_control_cmd;
use nya_host_core::update::{self as gh, LaunchOptions, Release, UpdateChannel, UpdateInfo};
use nya_transport::connect::{
    format_fp_address, is_fp_address, query_relays_and_discovery, DiscoveredHost, DiscoveryReport,
};
use nya_transport::{Fingerprint, RelayNodeConfig};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::config::{computer_name, ClientConfig, Defaults};

#[derive(Default)]
struct ClientUpdates {
    info: UpdateInfo,
    release: Option<Release>,
    channel: UpdateChannel,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ActiveSessionEntry {
    pub id: String,
    pub name: String,
    pub address: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub fingerprint: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub path_short: String,
}

struct AppInner {
    data_dir: PathBuf,
    decode_summary: String,
    cfg: Mutex<ClientConfig>,
    discovery: Mutex<(bool, DiscoveryReport)>,
    updates: Mutex<ClientUpdates>,
    active_sessions: Mutex<Vec<ActiveSessionEntry>>,
    events_tx: Sender<Value>,
}

pub struct AppController {
    inner: Arc<AppInner>,
    events_rx: Receiver<Value>,
    rt: tokio::runtime::Runtime,
}

#[derive(Serialize)]
struct HostJs<'a> {
    name: &'a str,
    address: &'a str,
    paired: bool,
    last_connected: u64,
    server_name: &'a str,
    custom_name: bool,
    settings: Option<&'a Defaults>,
    #[serde(skip_serializing_if = "Option::is_none")]
    fingerprint_short: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    online: Option<bool>,
    connected: bool,
}

impl AppInner {
    fn state_json(&self) -> Value {
        let cfg = self.cfg.lock().unwrap();
        self.state_from_cfg(&cfg)
    }

    fn push_state(&self) {
        let _ = self.events_tx.send(json!({
            "kind": "state",
            "data": self.state_json(),
        }));
    }

    fn emit_notice(&self, level: &str, text: impl Into<String>) {
        let _ = self.events_tx.send(json!({
            "kind": "notice",
            "level": level,
            "text": text.into(),
        }));
    }

    fn local_host_fingerprint(&self) -> Option<String> {
        // 1. Query the running local `nya-host-daemon` over its Unix control socket
        //    (works even when `/Library/Application Support/NyaRemoteControl` is 0700 root).
        for sock_path in ["/var/run/nyaremote-control.sock", "/tmp/nyaremote-control.sock"] {
            for cmd in ["status_public", "status"] {
                if let Some(fp) = query_daemon_fingerprint(sock_path, cmd) {
                    return Some(fp);
                }
            }
        }
        // 2. Fallback: direct file read (standalone / readable data dir).
        let candidates = [
            PathBuf::from("/Library/Application Support/NyaRemoteControl/identity.cert.der"),
            self.data_dir.join("host/identity.cert.der"),
        ];
        for p in candidates {
            if let Ok(der) = std::fs::read(&p) {
                if !der.is_empty() {
                    return Some(Fingerprint::of_der(&der).to_hex());
                }
            }
        }
        None
    }

    fn state_from_cfg(&self, cfg: &ClientConfig) -> Value {
        let (has_presence, rep) = self.discovery.lock().unwrap().clone();
        let update_info = self.updates.lock().unwrap().info.clone();
        let active = self.active_sessions.lock().unwrap().clone();
        let online_set: HashSet<String> = rep
            .online_fingerprints
            .iter()
            .map(|f| f.to_ascii_lowercase())
            .collect();
        let saved_fps: HashSet<String> = cfg
            .hosts
            .iter()
            .filter(|h| !h.fingerprint.is_empty())
            .map(|h| h.fingerprint.to_ascii_lowercase())
            .collect();

        let hosts: Vec<HostJs> = cfg
            .hosts
            .iter()
            .map(|h| {
                let fp_parsed = Fingerprint::from_hex(&h.fingerprint);
                let online = if has_presence && !h.fingerprint.is_empty() {
                    Some(online_set.contains(&h.fingerprint.to_ascii_lowercase()))
                } else {
                    None
                };
                let connected = active.iter().any(|s| {
                    (!h.fingerprint.is_empty()
                        && !s.fingerprint.is_empty()
                        && s.fingerprint.eq_ignore_ascii_case(&h.fingerprint))
                        || s.address.eq_ignore_ascii_case(&h.address)
                        || (!h.last_direct_addr.is_empty()
                            && s.address.eq_ignore_ascii_case(&h.last_direct_addr))
                });
                HostJs {
                    name: &h.name,
                    address: &h.address,
                    paired: !h.fingerprint.is_empty(),
                    last_connected: h.last_connected,
                    server_name: &h.server_name,
                    custom_name: h.custom_name,
                    settings: h.settings.as_ref(),
                    fingerprint_short: fp_parsed.map(|f| f.short()),
                    online,
                    connected,
                }
            })
            .collect();

        let self_fp = self.local_host_fingerprint();
        let unpaired_discovered: Vec<DiscoveredHost> = rep
            .discovered
            .into_iter()
            .filter(|d| {
                let fp = d.fingerprint.to_ascii_lowercase();
                !saved_fps.contains(&fp) && self_fp.as_deref() != Some(fp.as_str())
            })
            .collect();

        json!({
            "version": env!("CARGO_PKG_VERSION"),
            "computer": cfg.effective_client_name(),
            "client_name": cfg.client_name,
            "computer_name": computer_name(),
            "check_updates": cfg.check_updates,
            "update_channel": cfg.effective_update_channel().as_str(),
            "close_to_tray": cfg.close_to_tray,
            "autostart": cfg.autostart,
            "tabbed_sessions": cfg.tabbed_sessions,
            "active_sessions": active,
            "update": update_info,
            "decode": self.decode_summary,
            "hosts": hosts,
            "defaults": cfg.defaults,
            "platform": "macos",
            "relays": cfg.relays,
            "discovery_key": cfg.discovery_key,
            "relay_status": rep.relays,
            "discovered": unpaired_discovered,
        })
    }
}

impl AppController {
    pub fn new(data_dir: PathBuf, decode_summary: String) -> Self {
        let cfg = ClientConfig::load(&data_dir).unwrap_or_default();
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("AppController tokio runtime");
        let (events_tx, events_rx) = crossbeam_channel::unbounded();
        let inner = Arc::new(AppInner {
            data_dir,
            decode_summary,
            cfg: Mutex::new(cfg),
            discovery: Mutex::new((false, DiscoveryReport::default())),
            updates: Mutex::new(ClientUpdates::default()),
            active_sessions: Mutex::new(Vec::new()),
            events_tx,
        });
        Self {
            inner,
            events_rx,
            rt,
        }
    }

    pub fn poll_event(&self, timeout: Duration) -> Option<Value> {
        self.events_rx.recv_timeout(timeout).ok()
    }

    pub fn state_json(&self) -> Value {
        self.inner.state_json()
    }

    fn refresh_discovery_now(&self, relays: &[RelayNodeConfig], discovery_key: &str) {
        if relays.iter().all(|r| !r.is_usable()) {
            *self.inner.discovery.lock().unwrap() = (false, DiscoveryReport::default());
            return;
        }
        let rep = self
            .rt
            .block_on(query_relays_and_discovery(relays, discovery_key));
        let has_key = !discovery_key.trim().is_empty()
            && rep.relays.iter().any(|r| r.state == "online");
        *self.inner.discovery.lock().unwrap() = (has_key, rep);
    }

    pub fn call(&self, cmd: &str, args: Value) -> Result<Value, String> {
        match cmd {
            "state" => {
                let (relays, dkey, should_probe) = {
                    let cfg = self.inner.cfg.lock().unwrap();
                    let probed = self.inner.discovery.lock().unwrap().1.relays.is_empty();
                    (
                        cfg.relays.clone(),
                        cfg.discovery_key.clone(),
                        probed && cfg.relays.iter().any(|r| r.is_usable()),
                    )
                };
                if should_probe {
                    self.refresh_discovery_now(&relays, &dkey);
                }
                Ok(self.state_json())
            }
            "update_check" => {
                let silent = args.get("silent").and_then(Value::as_bool).unwrap_or(false);
                self.start_update_check(silent);
                Ok(self.state_json())
            }
            "update_apply" => {
                self.start_update_apply()?;
                Ok(self.state_json())
            }
            "refresh_discovery" => {
                let (relays, dkey) = {
                    let cfg = self.inner.cfg.lock().unwrap();
                    (cfg.relays.clone(), cfg.discovery_key.clone())
                };
                self.refresh_discovery_now(&relays, &dkey);
                Ok(self.state_json())
            }
            "set_relays" => {
                #[derive(Deserialize)]
                struct Req {
                    #[serde(default)]
                    relays: Vec<RelayNodeConfig>,
                    #[serde(default)]
                    discovery_key: String,
                }
                let req: Req = serde_json::from_value(args).map_err(|e| e.to_string())?;
                {
                    let mut cfg = self.inner.cfg.lock().unwrap();
                    cfg.relays = req.relays.clone();
                    cfg.discovery_key = req.discovery_key.trim().to_owned();
                    cfg.save(&self.inner.data_dir)
                        .map_err(|e| format!("保存失败：{e:#}"))?;
                }
                self.refresh_discovery_now(&req.relays, req.discovery_key.trim());
                Ok(self.state_json())
            }
            "set_host_address" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let new_addr = args
                    .get("new_address")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let mut cfg = self.inner.cfg.lock().unwrap();
                let Some(idx) = cfg.find_host_index(addr) else {
                    return Err(format!("未找到设备：{addr}"));
                };
                let target_addr = if new_addr.is_empty() {
                    let Some(fp) = Fingerprint::from_hex(&cfg.hosts[idx].fingerprint) else {
                        return Err("该设备尚未配对，不能清空直连地址".into());
                    };
                    format_fp_address(&fp)
                } else {
                    new_addr.to_owned()
                };
                if cfg
                    .hosts
                    .iter()
                    .enumerate()
                    .any(|(i, h)| i != idx && h.address == target_addr)
                {
                    return Err("该地址已存在于另一台设备中".into());
                }
                let old_was_addr_name =
                    !cfg.hosts[idx].custom_name && cfg.hosts[idx].name == cfg.hosts[idx].address;
                cfg.hosts[idx].address = target_addr.clone();
                if old_was_addr_name && !is_fp_address(&target_addr) {
                    cfg.hosts[idx].name = target_addr;
                }
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "start_page" => Ok(Value::Null),
            "save_defaults" => {
                #[derive(Deserialize)]
                struct Req {
                    defaults: Defaults,
                    #[serde(default)]
                    address: Option<String>,
                    #[serde(default)]
                    fingerprint: Option<String>,
                }
                let req: Req = serde_json::from_value(args).map_err(|e| e.to_string())?;
                let mut cfg = self.inner.cfg.lock().unwrap();
                if let Some(addr) = req.address {
                    let fp_opt = req
                        .fingerprint
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    let idx = fp_opt
                        .and_then(|fp| {
                            cfg.hosts.iter().position(|h| {
                                !h.fingerprint.is_empty() && h.fingerprint.eq_ignore_ascii_case(fp)
                            })
                        })
                        .or_else(|| cfg.find_host_index(&addr));
                    if let Some(idx) = idx {
                        cfg.hosts[idx].settings = Some(req.defaults);
                    } else if !addr.trim().is_empty() {
                        cfg.upsert_host(&addr, None, fp_opt);
                        let new_idx = fp_opt
                            .and_then(|fp| {
                                cfg.hosts.iter().position(|h| {
                                    !h.fingerprint.is_empty()
                                        && h.fingerprint.eq_ignore_ascii_case(fp)
                                })
                            })
                            .or_else(|| cfg.find_host_index(&addr));
                        if let Some(i) = new_idx {
                            cfg.hosts[i].settings = Some(req.defaults);
                        }
                    } else {
                        return Err(format!("未找到设备：{addr}"));
                    }
                } else {
                    cfg.defaults = req.defaults;
                }
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "reset_host_settings" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.inner.cfg.lock().unwrap();
                if let Some(idx) = cfg.find_host_index(addr) {
                    cfg.hosts[idx].settings = None;
                }
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "add_host" | "save_host" => {
                let addr = args
                    .get("address")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let name = args.get("name").and_then(Value::as_str).map(str::trim);
                if addr.is_empty() {
                    return Err("请输入被控端地址".into());
                }
                let mut cfg = self.inner.cfg.lock().unwrap();
                cfg.upsert_host(addr, name, None);
                if let Some(n) = name.filter(|s| !s.is_empty()) {
                    if let Some(idx) = cfg.find_host_index(addr) {
                        cfg.hosts[idx].name = n.to_owned();
                        cfg.hosts[idx].custom_name = true;
                    }
                }
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "rename_host" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let name = args
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let mut cfg = self.inner.cfg.lock().unwrap();
                let Some(idx) = cfg.find_host_index(addr) else {
                    return Err(format!("未找到设备：{addr}"));
                };
                let h = &mut cfg.hosts[idx];
                if name.is_empty() {
                    h.custom_name = false;
                    h.name = if h.server_name.is_empty() {
                        h.address.clone()
                    } else {
                        h.server_name.clone()
                    };
                } else {
                    h.custom_name = true;
                    h.name = name.to_owned();
                }
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "remove_host" | "delete_host" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.inner.cfg.lock().unwrap();
                cfg.hosts.retain(|h| h.address != addr);
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "set_client_name" => {
                let name = args
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let mut cfg = self.inner.cfg.lock().unwrap();
                cfg.client_name = name.to_owned();
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "set_check_updates" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(true);
                let mut cfg = self.inner.cfg.lock().unwrap();
                cfg.check_updates = on;
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "set_update_channel" => {
                let raw = args
                    .get("channel")
                    .and_then(Value::as_str)
                    .ok_or("缺少 channel")?;
                let ch = UpdateChannel::parse(raw)
                    .ok_or_else(|| format!("未知更新通道：{raw}"))?;
                {
                    let u = self.inner.updates.lock().unwrap();
                    if u.info.busy() {
                        return Err("正在检查或下载更新，请稍后再切换更新通道".into());
                    }
                }
                let changed = {
                    let mut cfg = self.inner.cfg.lock().unwrap();
                    let changed = cfg.effective_update_channel() != ch;
                    cfg.update_channel = Some(ch.as_str().to_owned());
                    cfg.save(&self.inner.data_dir)
                        .map_err(|e| format!("保存失败：{e:#}"))?;
                    changed
                };
                if changed {
                    {
                        let mut u = self.inner.updates.lock().unwrap();
                        u.info = UpdateInfo::default();
                        u.release = None;
                        u.channel = ch;
                    }
                    self.start_update_check(false);
                }
                Ok(self.state_json())
            }
            "set_close_to_tray" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(true);
                let mut cfg = self.inner.cfg.lock().unwrap();
                cfg.close_to_tray = on;
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "set_autostart" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(false);
                let mut cfg = self.inner.cfg.lock().unwrap();
                cfg.autostart = on;
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "set_tabbed_sessions" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(false);
                let mut cfg = self.inner.cfg.lock().unwrap();
                cfg.tabbed_sessions = on;
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "set_active_sessions" => {
                #[derive(Deserialize)]
                struct Req {
                    #[serde(default)]
                    sessions: Vec<ActiveSessionEntry>,
                }
                let req: Req = serde_json::from_value(args).map_err(|e| e.to_string())?;
                *self.inner.active_sessions.lock().unwrap() = req.sessions;
                Ok(self.state_json())
            }
            "record_connected" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let server_name = args.get("server_name").and_then(Value::as_str);
                let fp = args.get("fingerprint").and_then(Value::as_str);
                let direct_addr = args.get("direct_addr").and_then(Value::as_str);
                let mut cfg = self.inner.cfg.lock().unwrap();
                cfg.upsert_host_with_direct(addr, server_name, fp, direct_addr);
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "clear_fingerprint" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.inner.cfg.lock().unwrap();
                if let Some(idx) = cfg.find_host_index(addr) {
                    cfg.hosts[idx].fingerprint.clear();
                }
                cfg.save(&self.inner.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.inner.state_from_cfg(&cfg))
            }
            "effective_settings" => {
                let addr = args.get("address").and_then(Value::as_str).unwrap_or("");
                let req_fp = args
                    .get("fingerprint")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let cfg = self.inner.cfg.lock().unwrap();
                let idx = req_fp
                    .and_then(|fp| {
                        cfg.hosts.iter().position(|h| {
                            !h.fingerprint.is_empty() && h.fingerprint.eq_ignore_ascii_case(fp)
                        })
                    })
                    .or_else(|| cfg.find_host_index(addr));
                let canonical_addr = idx
                    .map(|i| cfg.hosts[i].address.clone())
                    .unwrap_or_else(|| addr.trim().to_owned());
                let host_name = idx
                    .map(|i| cfg.hosts[i].name.clone())
                    .unwrap_or_default();
                let settings = idx
                    .and_then(|i| cfg.hosts[i].settings.clone())
                    .unwrap_or_else(|| cfg.defaults.clone());
                let fp = idx
                    .map(|i| cfg.hosts[i].fingerprint.clone())
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        addr.trim()
                            .strip_prefix("fp:")
                            .and_then(Fingerprint::from_hex)
                            .map(|f| f.to_hex())
                    })
                    .unwrap_or_default();
                let last_direct_addr = idx
                    .map(|i| cfg.hosts[i].last_direct_addr.clone())
                    .unwrap_or_default();
                Ok(json!({
                    "canonical_address": canonical_addr,
                    "host_name": host_name,
                    "client_name": cfg.effective_client_name(),
                    "fingerprint": fp,
                    "last_direct_addr": last_direct_addr,
                    "relays": cfg.relays,
                    "settings": settings,
                    "tabbed_sessions": cfg.tabbed_sessions,
                }))
            }
            _ => Err(format!("未实现的命令：{cmd}")),
        }
    }

    fn start_update_check(&self, silent: bool) {
        let channel = self.inner.cfg.lock().unwrap().effective_update_channel();
        {
            let mut u = self.inner.updates.lock().unwrap();
            if u.info.busy() {
                return;
            }
            u.channel = channel;
            if !silent {
                u.info.state = "checking".into();
                u.info.message.clear();
            }
        }
        if !silent {
            self.inner.push_state();
        }

        let inner = self.inner.clone();
        std::thread::spawn(move || {
            let res = gh::latest_for_channel(&gh::effective_repo(), channel);
            {
                let mut u = inner.updates.lock().unwrap();
                u.info.current = env!("CARGO_PKG_VERSION").into();
                u.channel = channel;
                match res {
                    Ok(rel) => {
                        let newer = gh::is_newer(&rel.version, env!("CARGO_PKG_VERSION"));
                        u.info.state = if newer { "available" } else { "up_to_date" }.into();
                        u.info.latest = rel.version.clone();
                        u.info.notes = rel.notes.clone();
                        u.info.page = rel.page.clone();
                        u.info.checked_unix = gh::unix_now();
                        u.info.progress = 0;
                        u.info.message.clear();
                        u.release = newer.then_some(rel);
                    }
                    Err(e) => {
                        tracing::warn!("update check ({}) failed: {e:#}", channel.as_str());
                        if silent {
                            u.info.state = "idle".into();
                        } else {
                            u.info.state = "failed".into();
                            u.info.message = format!("检查更新失败：{e:#}");
                        }
                    }
                }
            }
            inner.push_state();
        });
    }

    fn start_update_apply(&self) -> Result<(), String> {
        let (rel, release_channel) = {
            let u = self.inner.updates.lock().unwrap();
            if u.info.busy() {
                return Err("正在检查或下载更新，请稍候".into());
            }
            let rel = u.release.clone().ok_or_else(|| "没有可安装的新版本".to_owned())?;
            (rel, u.channel)
        };

        let Some(app_bundle) = gh::current_app_bundle() else {
            let _ = self.inner.events_tx.send(json!({
                "kind": "open_url",
                "url": rel.page,
            }));
            return Err("当前不是从 .app 应用包运行（开发构建），已打开发布页手动下载".into());
        };
        if gh::is_on_dmg_volume(&app_bundle) {
            let _ = self.inner.events_tx.send(json!({
                "kind": "open_url",
                "url": rel.page,
            }));
            return Err("当前正在只读 DMG 卷宗内运行，请先将 NyaRemoteControl 拖入“应用程序”文件夹；已打开发布页".into());
        }

        {
            let mut u = self.inner.updates.lock().unwrap();
            u.info.state = "downloading".into();
            u.info.progress = 0;
            u.info.message.clear();
        }
        self.inner.push_state();

        let inner = self.inner.clone();
        std::thread::spawn(move || {
            let work_dir = gh::user_update_dir();
            let dl_dir = work_dir.join("download");
            let total_hint = rel.installer.size.max(1);
            let mut last_pct = 0u32;

            let step = (|| -> anyhow::Result<PathBuf> {
                let dmg = gh::download_installer(&rel, &dl_dir, &mut |done, total| {
                    let pct = (done * 100 / total.unwrap_or(total_hint).max(1)).min(100) as u32;
                    if pct != last_pct {
                        last_pct = pct;
                        inner.updates.lock().unwrap().info.progress = pct;
                        inner.push_state();
                    }
                })?;

                {
                    let mut u = inner.updates.lock().unwrap();
                    u.info.state = "installing".into();
                    u.info.progress = 100;
                    u.info.message = "正在后台静默安装，完成后会自动重新打开…".into();
                }
                inner.push_state();

                let my_pid = std::process::id();
                let my_uid = unsafe { libc::geteuid() };
                let has_service = gh::service_targets_bundle(&app_bundle);
                let parent_writable = app_bundle.parent().is_some_and(gh::dir_is_writable);
                let needs_root = has_service || !parent_writable;
                let status_file = if needs_root {
                    PathBuf::from(nya_host_core::SYSTEM_LOG_DIR).join("update-status.json")
                } else {
                    work_dir.join("update-status.json")
                };
                if !needs_root {
                    gh::write_status_file(
                        Some(&status_file),
                        env!("CARGO_PKG_VERSION"),
                        &rel.version,
                        15,
                        "正在等待旧版本退出…",
                        false,
                        true,
                    );
                }

                if has_service {
                    // Try passwordless handoff to the running root LaunchDaemon first
                    // (daemon copies DMG into 0700 dir and re-verifies SHA-256 against GitHub).
                    let daemon_try = send_control_cmd(
                        "update_apply_dmg",
                        json!({
                            "dmg_path": dmg.to_string_lossy(),
                            "app_bundle": app_bundle.to_string_lossy(),
                            "wait_pid": my_pid,
                            "relaunch_uid": my_uid,
                            "status_file": status_file.to_string_lossy(),
                            "channel": release_channel.as_str(),
                        }),
                    );
                    if daemon_try.is_err() {
                        gh::launch_elevated_updater_via_osascript(&LaunchOptions {
                            installer: dmg,
                            app_bundle,
                            work_dir,
                            from: env!("CARGO_PKG_VERSION").into(),
                            to: rel.version.clone(),
                            service: true,
                            wait_pid: Some(my_pid),
                            relaunch_gui: true,
                            relaunch_uid: Some(my_uid),
                            status_file: Some(status_file.clone()),
                            lock_file: None,
                        })?;
                    }
                } else if parent_writable {
                    gh::launch_detached_updater(&LaunchOptions {
                        installer: dmg,
                        app_bundle,
                        work_dir,
                        from: env!("CARGO_PKG_VERSION").into(),
                        to: rel.version.clone(),
                        service: false,
                        wait_pid: Some(my_pid),
                        relaunch_gui: true,
                        relaunch_uid: Some(my_uid),
                        status_file: Some(status_file.clone()),
                        lock_file: None,
                    })?;
                } else {
                    gh::launch_elevated_updater_via_osascript(&LaunchOptions {
                        installer: dmg,
                        app_bundle,
                        work_dir,
                        from: env!("CARGO_PKG_VERSION").into(),
                        to: rel.version.clone(),
                        service: false,
                        wait_pid: Some(my_pid),
                        relaunch_gui: true,
                        relaunch_uid: Some(my_uid),
                        status_file: Some(status_file.clone()),
                        lock_file: None,
                    })?;
                }
                Ok(status_file)
            })();

            match step {
                Ok(status_file) => {
                    let _ = inner.events_tx.send(json!({
                        "kind": "quit_for_update",
                        "status_file": status_file.to_string_lossy(),
                        "from": env!("CARGO_PKG_VERSION"),
                        "to": rel.version,
                    }));
                }
                Err(e) => {
                    let msg = format!("更新失败：{e:#}");
                    {
                        let mut u = inner.updates.lock().unwrap();
                        u.info.state = "available".into();
                        u.info.message = msg.clone();
                    }
                    inner.push_state();
                    inner.emit_notice("error", msg);
                }
            }
        });

        Ok(())
    }
}

fn query_daemon_fingerprint(sock_path: &str, cmd: &str) -> Option<String> {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;
    use std::time::Duration;

    let mut stream = UnixStream::connect(sock_path).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(300)));
    let req = format!("{{\"cmd\":\"{cmd}\"}}\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut line = String::new();
    let mut reader = BufReader::new(stream);
    reader.read_line(&mut line).ok()?;
    let v: Value = serde_json::from_str(&line).ok()?;
    if !v.get("ok").and_then(Value::as_bool).unwrap_or(false) {
        return None;
    }
    let fp = v
        .get("data")
        .and_then(|d| d.get("fingerprint"))
        .and_then(Value::as_str)?
        .trim();
    if fp.len() == 64 {
        Some(fp.to_ascii_lowercase())
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;

    #[test]
    fn active_sessions_and_tabbed_mode_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("nya-launcher-multi-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let ctrl = AppController::new(tmp.clone(), "VT".into());
        let st = ctrl
            .call(
                "add_host",
                json!({ "address": "192.168.1.50:47100", "name": "Office PC" }),
            )
            .unwrap();
        assert_eq!(st["tabbed_sessions"], json!(false));
        assert_eq!(st["hosts"][0]["connected"], json!(false));

        let st = ctrl
            .call("set_tabbed_sessions", json!({ "on": true }))
            .unwrap();
        assert_eq!(st["tabbed_sessions"], json!(true));

        let st = ctrl
            .call(
                "set_active_sessions",
                json!({
                    "sessions": [
                        {
                            "id": "sess-1",
                            "name": "Office PC",
                            "address": "192.168.1.50:47100",
                            "path_short": "UDP 直连"
                        }
                    ]
                }),
            )
            .unwrap();
        assert_eq!(st["hosts"][0]["connected"], json!(true));
        assert_eq!(st["active_sessions"].as_array().unwrap().len(), 1);

        let st = ctrl
            .call("set_active_sessions", json!({ "sessions": [] }))
            .unwrap();
        assert_eq!(st["hosts"][0]["connected"], json!(false));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn launcher_update_check_and_verified_download_e2e() {
        let dmg_payload = b"fake-dmg-binary-payload-for-sha256-check".repeat(128);
        let tmp = std::env::temp_dir().join(format!("nya-launcher-upd-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let tmp_dmg = tmp.join("seed.dmg");
        std::fs::write(&tmp_dmg, &dmg_payload).unwrap();
        let expected_sha = gh::sha256_file(&tmp_dmg).unwrap();

        let arch_suffix = if std::env::consts::ARCH == "x86_64" {
            "x86_64"
        } else {
            "arm64"
        };
        let dmg_name = format!("NyaRemoteControl_9.9.9_macos-{arch_suffix}.dmg");
        let sha_name = format!("{dmg_name}.sha256");

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let base = format!("http://{addr}");

        let release_json = json!({
            "tag_name": "v9.9.9",
            "body": "- Silent DMG update test",
            "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v9.9.9",
            "draft": false,
            "prerelease": false,
            "assets": [
                {
                    "name": dmg_name,
                    "browser_download_url": format!("{base}/dl/{dmg_name}"),
                    "size": dmg_payload.len(),
                },
                {
                    "name": sha_name,
                    "browser_download_url": format!("{base}/dl/{sha_name}"),
                    "size": expected_sha.len() + 2 + dmg_name.len(),
                }
            ]
        })
        .to_string();

        let sha_body = format!("{expected_sha}  {dmg_name}\n");
        let dmg_clone = dmg_payload.clone();
        let dmg_path_route = format!("/dl/{dmg_name}");
        let sha_path_route = format!("/dl/{sha_name}");
        let beta_dmg_name = format!("NyaRemoteControl_10.0.0-beta.1_macos-{arch_suffix}.dmg");
        let beta_sha_name = format!("{beta_dmg_name}.sha256");
        let releases_list_json = json!([
            {
                "tag_name": "v10.0.0-beta.1",
                "body": "- Beta release test",
                "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v10.0.0-beta.1",
                "draft": false,
                "prerelease": true,
                "assets": [
                    {
                        "name": beta_dmg_name,
                        "browser_download_url": format!("{base}/dl/{dmg_name}"),
                        "size": dmg_payload.len(),
                    },
                    {
                        "name": beta_sha_name,
                        "browser_download_url": format!("{base}/dl/{sha_name}"),
                        "size": expected_sha.len() + 2 + dmg_name.len(),
                    }
                ]
            }
        ])
        .to_string();

        let server = std::thread::spawn(move || {
            for _ in 0..5 {
                let Ok((mut stream, _)) = listener.accept() else { break };
                let mut req_buf = [0u8; 2048];
                let n = stream.read(&mut req_buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&req_buf[..n]);
                let first_line = req.lines().next().unwrap_or("");
                let path = first_line.split_whitespace().nth(1).unwrap_or("/");
                let (ctype, body): (&str, Vec<u8>) = if path.ends_with("/releases/latest") {
                    ("application/json", release_json.as_bytes().to_vec())
                } else if path.contains("/releases?per_page=") {
                    ("application/json", releases_list_json.as_bytes().to_vec())
                } else if path == sha_path_route {
                    ("text/plain", sha_body.as_bytes().to_vec())
                } else if path == dmg_path_route {
                    ("application/octet-stream", dmg_clone.clone())
                } else {
                    let hdr = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                    let _ = stream.write_all(hdr.as_bytes());
                    continue;
                };
                let hdr = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = stream.write_all(hdr.as_bytes());
                let _ = stream.write_all(&body);
            }
        });

        std::env::set_var("NYA_UPDATE_API_BASE", &base);
        std::env::set_var("NYA_UPDATE_ALLOW_CUSTOM_URL", "1");

        let ctrl = AppController::new(tmp.join("client_data"), "VideoToolbox".into());
        let initial = ctrl.call("update_check", json!({})).unwrap();
        assert_eq!(initial["update"]["state"], "checking");
        assert_eq!(initial["update_channel"], "stable");

        // Wait for async "available" state push
        let mut final_state = None;
        for _ in 0..20 {
            if let Some(ev) = ctrl.poll_event(Duration::from_millis(250)) {
                if ev["kind"] == "state" && ev["data"]["update"]["state"] == "available" {
                    final_state = Some(ev["data"].clone());
                    break;
                }
            }
        }
        let st = final_state.expect("expected update available event");
        assert_eq!(st["update"]["latest"], "9.9.9");
        assert_eq!(st["update"]["notes"], "- Silent DMG update test");

        // Switch to beta channel: persists and immediately re-checks against /releases?per_page=30.
        let switched = ctrl
            .call("set_update_channel", json!({ "channel": "beta" }))
            .unwrap();
        assert_eq!(switched["update_channel"], "beta");
        assert_eq!(switched["update"]["state"], "checking");

        let mut beta_state = None;
        for _ in 0..20 {
            if let Some(ev) = ctrl.poll_event(Duration::from_millis(250)) {
                if ev["kind"] == "state" && ev["data"]["update"]["state"] == "available" {
                    beta_state = Some(ev["data"].clone());
                    break;
                }
            }
        }
        let bst = beta_state.expect("expected beta update available event");
        assert_eq!(bst["update"]["latest"], "10.0.0-beta.1");
        assert_eq!(bst["update_channel"], "beta");

        // Verify streaming DMG download & SHA-256 verification against mock server
        let rel = gh::latest(&gh::effective_repo()).unwrap();
        let mut saw_progress = false;
        let downloaded = gh::download_installer(&rel, &tmp.join("dl"), &mut |done, _total| {
            if done > 0 {
                saw_progress = true;
            }
        })
        .unwrap();
        assert!(saw_progress);
        assert_eq!(std::fs::read(&downloaded).unwrap(), dmg_payload);

        std::env::remove_var("NYA_UPDATE_API_BASE");
        std::env::remove_var("NYA_UPDATE_ALLOW_CUSTOM_URL");
        let _ = server.join();
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
