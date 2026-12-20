//! Shared macOS host configuration, pairing store, QR invite generation,
//! LaunchDaemon/LaunchAgent installer, and binary IPC tags.

pub mod install;
pub mod invite;
pub mod update;

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};

pub const CONTROL_SOCKET_PATH: &str = "/var/run/nyaremote-control.sock";
pub const AGENT_SOCKET_PATH: &str = "/var/run/nyaremote-agent.sock";
pub const STANDALONE_CONTROL_SOCKET_PATH: &str = "/tmp/nyaremote-control.sock";
pub const STANDALONE_AGENT_SOCKET_PATH: &str = "/tmp/nyaremote-agent.sock";
pub const SYSTEM_DATA_DIR: &str = "/Library/Application Support/NyaRemoteControl";
pub const SYSTEM_LOG_DIR: &str = "/Library/Logs/NyaRemoteControl";

/// Binary packet tags on `AGENT_SOCKET_PATH`: `[u8 tag][u32 LE len][payload]`.
pub mod agent_tag {
    // Agent -> Daemon
    pub const VIDEO_FRAME: u8 = 1;
    pub const AUDIO_OPUS: u8 = 2;
    pub const DISPLAY_INFO_JSON: u8 = 3;
    pub const CURSOR_SHAPE: u8 = 4;
    pub const CURSOR_STATE: u8 = 5;
    pub const CLIPBOARD_TEXT: u8 = 6;
    pub const CLIPBOARD_IMAGE_DIB: u8 = 7;
    pub const CLIPBOARD_FILES_JSON: u8 = 8;
    pub const AGENT_HELLO_JSON: u8 = 9;
    pub const PASTE_REQUEST_JSON: u8 = 19;
    pub const MOUNT_STATUS_JSON: u8 = 24;
    pub const CARET_STATE: u8 = 25;

    // Daemon -> Agent
    pub const START_CAPTURE: u8 = 10;
    pub const STOP_CAPTURE: u8 = 11;
    pub const FORCE_KEYFRAME: u8 = 12;
    pub const INPUT_JSON: u8 = 13;
    pub const SET_BITRATE: u8 = 14;
    pub const DISPLAY_SETUP_JSON: u8 = 15;
    pub const SET_CLIPBOARD_TEXT: u8 = 16;
    pub const SET_CLIPBOARD_IMAGE_DIB: u8 = 17;
    pub const SET_CLIPBOARD_FILES_JSON: u8 = 18;
    pub const MIC_OPUS: u8 = 20;
    pub const HOST_CONFIG_JSON: u8 = 21;
    pub const PASTE_READY_JSON: u8 = 22;
    pub const MOUNT_WEBDAV_JSON: u8 = 23;
}

pub const ENCODERS: &[&str] = &["auto", "videotoolbox", "software"];
pub const RELAY_TRANSPORTS: &[&str] = &["auto", "udp", "tcp"];
pub const UPDATE_CHANNELS: &[&str] = &["stable", "beta"];

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct HostConfig {
    pub port: u16,
    pub bind: String,
    pub name: String,
    pub encoder: String,
    pub office_bitrate_kbps: u32,
    pub game_bitrate_kbps: u32,
    pub max_fps: u32,
    pub audio: bool,
    pub log_level: String,
    pub check_updates: bool,
    pub update_channel: String,
    pub public_address: String,
    pub swap_cmd_ctrl: bool,
    pub sync_client_relays: bool,
    pub relays: Vec<nya_transport::RelayNodeConfig>,
    pub discovery_key: String,
    pub relay_transport: String,
}

impl Default for HostConfig {
    fn default() -> Self {
        Self {
            port: nya_proto::DEFAULT_PORT,
            bind: "::".into(),
            name: String::new(),
            encoder: "videotoolbox".into(),
            office_bitrate_kbps: 0,
            game_bitrate_kbps: 0,
            max_fps: 120,
            audio: true,
            log_level: "info".into(),
            check_updates: true,
            update_channel: String::new(),
            public_address: String::new(),
            swap_cmd_ctrl: false,
            sync_client_relays: true,
            relays: Vec::new(),
            discovery_key: String::new(),
            relay_transport: "auto".into(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairedClient {
    pub fingerprint: String,
    pub name: String,
    pub paired_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct PairedStore {
    pub pairing_code: String,
    pub clients: Vec<PairedClient>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecentEvent {
    pub unix: u64,
    pub kind: String,
    pub text: String,
}

pub fn computer_name() -> String {
    if let Ok(out) = std::process::Command::new("/usr/sbin/scutil")
        .args(["--get", "ComputerName"])
        .output()
    {
        if out.status.success() {
            let s = String::from_utf8_lossy(&out.stdout).trim().to_owned();
            if !s.is_empty() {
                return s;
            }
        }
    }
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
    if rc == 0 {
        let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        let s = String::from_utf8_lossy(&buf[..len]).trim().to_owned();
        if !s.is_empty() {
            return s.trim_end_matches(".local").to_owned();
        }
    }
    "Mac".into()
}

impl HostConfig {
    pub fn display_name(&self) -> String {
        let trimmed = self.name.trim();
        if trimmed.is_empty() {
            computer_name()
        } else {
            trimmed.to_owned()
        }
    }

    pub fn validate(&self) -> Result<()> {
        if self.port < 1024 {
            bail!("端口号必须在 1024–65535 之间");
        }
        if !(15..=240).contains(&self.max_fps) {
            bail!("最高帧率必须在 15–240 fps 之间");
        }
        if !ENCODERS.contains(&self.encoder.as_str()) {
            bail!("不支持的编码器 {}（可选：{}）", self.encoder, ENCODERS.join(", "));
        }
        let rt = self.relay_transport.trim().to_ascii_lowercase();
        if !rt.is_empty() && !RELAY_TRANSPORTS.contains(&rt.as_str()) {
            bail!("不支持的中继传输方式 {}（可选：{}）", self.relay_transport, RELAY_TRANSPORTS.join(", "));
        }
        let uc = self.update_channel.trim().to_ascii_lowercase();
        if !uc.is_empty() && !UPDATE_CHANNELS.contains(&uc.as_str()) {
            bail!("不支持的更新通道 {}（可选：{}，留空按当前版本自动选择）", self.update_channel, UPDATE_CHANNELS.join(", "));
        }
        Ok(())
    }

    pub fn effective_update_channel(&self) -> update::UpdateChannel {
        let configured = self.update_channel.trim();
        update::UpdateChannel::resolve((!configured.is_empty()).then_some(configured), env!("CARGO_PKG_VERSION"))
    }

    pub fn load(data_dir: &Path) -> Result<Self> {
        let path = data_dir.join("server.toml");
        if !path.exists() {
            return Ok(Self::default());
        }
        let raw = std::fs::read_to_string(&path)
            .with_context(|| format!("读取 {}", path.display()))?;
        toml::from_str(&raw).with_context(|| format!("解析 {}", path.display()))
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        std::fs::create_dir_all(data_dir)?;
        let path = data_dir.join("server.toml");
        std::fs::write(&path, toml::to_string_pretty(self)?)?;
        let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
        Ok(())
    }
}

impl PairedStore {
    pub fn load_or_init(data_dir: &Path) -> Result<Self> {
        let path = data_dir.join("paired.json");
        if path.exists() {
            let raw = std::fs::read_to_string(&path)?;
            let mut s: Self = serde_json::from_str(&raw)?;
            if s.pairing_code.is_empty() {
                s.pairing_code = nya_transport::pairing::PairingKey::generate().to_code();
                s.save(data_dir)?;
            }
            return Ok(s);
        }
        let s = Self {
            pairing_code: nya_transport::pairing::PairingKey::generate().to_code(),
            clients: Vec::new(),
        };
        s.save(data_dir)?;
        Ok(s)
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        std::fs::create_dir_all(data_dir)?;
        let path = data_dir.join("paired.json");
        std::fs::write(&path, serde_json::to_string_pretty(self)?)?;
        let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
        Ok(())
    }
}

pub fn default_data_dir() -> PathBuf {
    PathBuf::from(SYSTEM_DATA_DIR)
}
