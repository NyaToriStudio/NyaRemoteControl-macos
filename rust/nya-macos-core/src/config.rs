//! Client configuration persisted to `client.toml` under macOS Application Support.

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SharedFolder {
    pub path: String,
    pub name: String,
    #[serde(default)]
    pub read_only: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Defaults {
    pub mode: String,
    pub fullscreen: bool,
    pub display: u32,
    pub bitrate_kbps: u32,
    pub unlimited_bitrate: bool,
    pub bitrate_policy: String,
    pub video_transport: String,
    pub max_fps: u32,
    pub encoder: String,
    pub codec: String,
    pub chroma: String,
    pub audio: bool,
    pub clipboard: bool,
    pub hw_decode: bool,
    pub vd_count: u32,
    pub physical_off: bool,
    pub block_input: bool,
    pub vd_size: String,
    pub vd_width: u32,
    pub vd_height: u32,
    pub vd_scale: bool,
    pub multi_window: bool,
    pub mic: bool,
    pub grab_keyboard: bool,
    pub shared_folders: Vec<SharedFolder>,
    pub print_mode: String,
    pub hdr: bool,
    pub transport: String,
    pub route_mode: String,
    pub preferred_relay: String,
    /// macOS-specific: swap Command and Control keys for this host.
    pub swap_cmd_ctrl: bool,
    /// Forward local IME committed text directly instead of raw key scancodes.
    pub local_ime: bool,
    /// Hide the collapsed top toolbar handle in fullscreen (summon with Ctrl+Option+Shift+T).
    pub hide_toolbar_handle: bool,
    /// Invert scroll wheel direction for this host.
    pub invert_scroll: bool,
}

impl Default for Defaults {
    fn default() -> Self {
        Self {
            mode: "office".into(),
            fullscreen: false,
            display: 0,
            bitrate_kbps: 0,
            unlimited_bitrate: false,
            bitrate_policy: "auto".into(),
            video_transport: "auto".into(),
            max_fps: 0,
            encoder: "auto".into(),
            codec: "auto".into(),
            chroma: "auto".into(),
            audio: true,
            clipboard: true,
            hw_decode: true,
            vd_count: 0,
            physical_off: false,
            block_input: false,
            vd_size: "window".into(),
            vd_width: 1920,
            vd_height: 1080,
            vd_scale: true,
            multi_window: false,
            mic: false,
            grab_keyboard: true,
            shared_folders: Vec::new(),
            print_mode: "print".into(),
            hdr: true,
            transport: "auto".into(),
            route_mode: "auto".into(),
            preferred_relay: String::new(),
            swap_cmd_ctrl: false,
            local_ime: false,
            hide_toolbar_handle: false,
            invert_scroll: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct HostEntry {
    pub name: String,
    pub address: String,
    pub fingerprint: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub last_direct_addr: String,
    pub last_connected: u64,
    pub server_name: String,
    pub custom_name: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub settings: Option<Defaults>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct ClientConfig {
    pub client_name: String,
    pub check_updates: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub update_channel: Option<String>,
    pub close_to_tray: bool,
    pub autostart: bool,
    pub tabbed_sessions: bool,
    pub relays: Vec<nya_transport::RelayNodeConfig>,
    pub discovery_key: String,
    pub defaults: Defaults,
    pub hosts: Vec<HostEntry>,
}

impl Default for ClientConfig {
    fn default() -> Self {
        Self {
            client_name: String::new(),
            check_updates: true,
            update_channel: None,
            close_to_tray: true,
            autostart: false,
            tabbed_sessions: false,
            relays: Vec::new(),
            discovery_key: String::new(),
            defaults: Defaults::default(),
            hosts: Vec::new(),
        }
    }
}

impl ClientConfig {
    pub fn file_path(data_dir: &Path) -> PathBuf {
        data_dir.join("client.toml")
    }

    pub fn load(data_dir: &Path) -> Result<Self> {
        let path = Self::file_path(data_dir);
        if !path.exists() {
            return Ok(Self::default());
        }
        let raw = std::fs::read_to_string(&path)
            .with_context(|| format!("reading {}", path.display()))?;
        toml::from_str(&raw).with_context(|| format!("parsing {}", path.display()))
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        std::fs::create_dir_all(data_dir)?;
        let path = Self::file_path(data_dir);
        let tmp = path.with_extension("toml.tmp");
        let text = toml::to_string_pretty(self)?;
        std::fs::write(&tmp, text)?;
        std::fs::rename(&tmp, &path)?;
        Ok(())
    }

    pub fn effective_client_name(&self) -> String {
        if !self.client_name.trim().is_empty() {
            return self.client_name.trim().to_owned();
        }
        computer_name()
    }

    pub fn effective_update_channel(&self) -> nya_host_core::update::UpdateChannel {
        nya_host_core::update::UpdateChannel::resolve(
            self.update_channel.as_deref(),
            env!("CARGO_PKG_VERSION"),
        )
    }

    pub fn find_host_index(&self, address_or_fp: &str) -> Option<usize> {
        let key = address_or_fp.trim();
        if let Some(i) = self.hosts.iter().position(|h| h.address == key) {
            return Some(i);
        }
        let fp_rest = key.strip_prefix("fp:").unwrap_or(key).trim();
        if !fp_rest.is_empty() {
            if let Some(fp) = nya_transport::Fingerprint::from_hex(fp_rest) {
                let hex = fp.to_hex();
                let short_key = nya_transport::connect::format_fp_address(&fp);
                if let Some(i) = self
                    .hosts
                    .iter()
                    .position(|h| h.fingerprint.eq_ignore_ascii_case(&hex) || h.address.eq_ignore_ascii_case(&short_key))
                {
                    return Some(i);
                }
            }
        }
        None
    }

    pub fn upsert_host(&mut self, address: &str, name: Option<&str>, fingerprint: Option<&str>) {
        self.upsert_host_with_direct(address, name, fingerprint, None);
    }

    pub fn upsert_host_with_direct(
        &mut self,
        address: &str,
        name: Option<&str>,
        fingerprint: Option<&str>,
        direct_addr: Option<&str>,
    ) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let parsed_fp = fingerprint
            .and_then(nya_transport::Fingerprint::from_hex)
            .or_else(|| {
                address
                    .trim()
                    .strip_prefix("fp:")
                    .and_then(nya_transport::Fingerprint::from_hex)
            });
        let fp_hex = parsed_fp
            .map(|f| f.to_hex())
            .or_else(|| fingerprint.filter(|s| !s.is_empty()).map(ToOwned::to_owned));

        // Match by non-empty certificate fingerprint FIRST so one computer never splits into 2 cards!
        let existing_idx = fp_hex
            .as_deref()
            .filter(|f| !f.is_empty())
            .and_then(|f| self.hosts.iter().position(|h| h.fingerprint.eq_ignore_ascii_case(f)))
            .or_else(|| self.find_host_index(address));

        let normalized_addr = if nya_transport::connect::is_fp_address(address) {
            match parsed_fp {
                Some(fp) => nya_transport::connect::format_fp_address(&fp),
                None => address.trim().to_owned(),
            }
        } else {
            address.trim().to_owned()
        };

        if let Some(idx) = existing_idx {
            let h = &mut self.hosts[idx];
            if let Some(fp) = fp_hex {
                h.fingerprint = fp;
            }
            if !nya_transport::connect::is_fp_address(&normalized_addr)
                && nya_transport::connect::is_fp_address(&h.address)
            {
                h.address = normalized_addr;
            }
            if let Some(da) = direct_addr.filter(|s| !s.is_empty()) {
                h.last_direct_addr = da.to_owned();
            }
            if let Some(n) = name.filter(|s| !s.is_empty()) {
                h.server_name = n.to_owned();
                if !h.custom_name {
                    h.name = n.to_owned();
                }
            }
            if fingerprint.is_some() {
                h.last_connected = now;
            }
        } else {
            let display = name
                .filter(|s| !s.is_empty())
                .unwrap_or(&normalized_addr)
                .to_owned();
            self.hosts.push(HostEntry {
                name: display,
                address: normalized_addr,
                fingerprint: fp_hex.unwrap_or_default(),
                last_direct_addr: direct_addr.unwrap_or_default().to_owned(),
                last_connected: if fingerprint.is_some() { now } else { 0 },
                server_name: name.unwrap_or_default().to_owned(),
                custom_name: false,
                settings: None,
            });
        }
    }
}

pub fn computer_name() -> String {
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
    if rc == 0 {
        let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        if let Ok(s) = std::str::from_utf8(&buf[..len]) {
            let trimmed = s.trim_end_matches(".local").trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    "Mac".to_owned()
}
