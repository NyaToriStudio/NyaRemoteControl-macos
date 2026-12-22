//! Self-update for macOS (`NyaRemoteControl.app` + optional `LaunchDaemon` / `LaunchAgent` host service):
//!
//! 1. Query GitHub Releases (`NyaToriStudio/NyaRemoteControl-macos`), compare SemVer versions,
//!    and select the `.dmg` and `.dmg.sha256` (or `SHA256SUMS`) for the current CPU architecture.
//! 2. Stream-download the `.dmg` with progress reporting and verify its SHA-256 checksum.
//! 3. Copy `Contents/Helpers/nya-server` outside the `.app` bundle as `nya-updater` and run
//!    `nya-updater apply-update …` in a detached process group:
//!    - wait for the GUI process to exit (if started from the GUI);
//!    - silently mount the verified DMG read-only (`hdiutil attach -nobrowse -readonly`);
//!    - verify the staged `.app` bundle structure and `nya-server --version`;
//!    - back up the existing `.app` bundle via `ditto` and stage `.NyaRemoteControl.app.new`
//!      (clearing `com.apple.quarantine`) before stopping the live service;
//!    - atomically swap the `.app` bundle, re-register/restart `LaunchDaemon` + `LaunchAgent`
//!      if installed, and verify the daemon answers on `/var/run/nyaremote-control.sock`
//!      with the new version — automatically rolling back `backup.app` if anything fails;
//!    - relaunch `NyaRemoteControl.app` as the console user when started from the GUI.

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};

use crate::install::{
    console_user_uid, control_service, is_root, send_control_cmd, DAEMON_PLIST,
};
use crate::{SYSTEM_DATA_DIR, SYSTEM_LOG_DIR};

/// Default GitHub repository publishing macOS `.dmg` releases.
pub const MACOS_REPO: &str = "NyaToriStudio/NyaRemoteControl-macos";

/// Release update channel.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UpdateChannel {
    /// Stable releases only (skips drafts and pre-releases).
    #[default]
    Stable,
    /// Beta channel: includes pre-releases and stable releases, picking the highest SemVer.
    Beta,
}

impl UpdateChannel {
    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "stable" => Some(Self::Stable),
            "beta" => Some(Self::Beta),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Stable => "stable",
            Self::Beta => "beta",
        }
    }

    /// Smart default when no channel has been explicitly persisted:
    /// pre-release builds default to `Beta`; stable builds default to `Stable`.
    pub fn default_for_version(version: &str) -> Self {
        if is_prerelease(version) {
            Self::Beta
        } else {
            Self::Stable
        }
    }

    /// Resolve an optional persisted channel string with smart fallback based on `current_version`.
    pub fn resolve(configured: Option<&str>, current_version: &str) -> Self {
        configured
            .and_then(Self::parse)
            .unwrap_or_else(|| Self::default_for_version(current_version))
    }
}

/// Returns `true` if `version` has a SemVer pre-release suffix (e.g. `0.3.21-beta.1`).
pub fn is_prerelease(version: &str) -> bool {
    parse_version(version).is_some_and(|(_, pre)| pre.is_some())
}

const MAX_API_BYTES: usize = 4 << 20;
const MAX_SHA_BYTES: usize = 256 << 10;
const MAX_DMG_BYTES: u64 = 1024 << 20;

/// Progress callback: `(bytes_downloaded, total_bytes_if_known)`.
pub type Progress<'a> = &'a mut dyn FnMut(u64, Option<u64>);

/// Frontend-compatible update status (`common/web/src/lib/UpdateCard.svelte`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UpdateInfo {
    pub state: String,
    pub current: String,
    pub latest: String,
    pub notes: String,
    pub page: String,
    pub progress: u32,
    pub message: String,
    pub checked_unix: u64,
}

impl Default for UpdateInfo {
    fn default() -> Self {
        Self {
            state: "idle".into(),
            current: env!("CARGO_PKG_VERSION").into(),
            latest: String::new(),
            notes: String::new(),
            page: String::new(),
            progress: 0,
            message: String::new(),
            checked_unix: 0,
        }
    }
}

impl UpdateInfo {
    pub fn busy(&self) -> bool {
        matches!(
            self.state.as_str(),
            "checking" | "downloading" | "installing"
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Release {
    /// SemVer without leading `v`.
    pub version: String,
    /// Markdown release notes.
    pub notes: String,
    /// HTML release page URL.
    pub page: String,
    /// Architecture-matched `.dmg` asset.
    pub installer: Asset,
    /// `<dmg>.sha256` or `SHA256SUMS` asset.
    pub sha256: Asset,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Asset {
    pub name: String,
    pub url: String,
    pub size: u64,
}

#[derive(Deserialize)]
struct GhRelease {
    tag_name: String,
    #[serde(default)]
    body: Option<String>,
    html_url: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    assets: Vec<GhAsset>,
}

#[derive(Deserialize)]
struct GhAsset {
    name: String,
    browser_download_url: String,
    #[serde(default)]
    size: u64,
}

/// Outcome written by `nya-updater` so `nya-host-daemon` can record the result on startup.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Outcome {
    pub from: String,
    pub to: String,
    pub ok: bool,
    pub rolled_back: bool,
    pub message: String,
    pub unix: u64,
}

impl Outcome {
    pub fn system_path() -> PathBuf {
        system_update_dir().join("result.json")
    }

    pub fn take_system() -> Option<Self> {
        let p = Self::system_path();
        let text = fs::read_to_string(&p).ok()?;
        let _ = fs::remove_file(&p);
        serde_json::from_str(&text).ok()
    }
}

pub fn system_update_dir() -> PathBuf {
    Path::new(SYSTEM_DATA_DIR).join("update")
}

pub fn user_update_dir() -> PathBuf {
    let uid = unsafe { libc::geteuid() };
    std::env::temp_dir().join(format!("nya-update-{uid}"))
}

fn user_home_dir() -> Option<PathBuf> {
    if let Some(h) = std::env::var_os("HOME").filter(|h| !h.is_empty()) {
        return Some(PathBuf::from(h));
    }
    unsafe {
        let pw = libc::getpwuid(libc::geteuid());
        if !pw.is_null() && !(*pw).pw_dir.is_null() {
            if let Ok(s) = std::ffi::CStr::from_ptr((*pw).pw_dir).to_str() {
                if !s.is_empty() {
                    return Some(PathBuf::from(s));
                }
            }
        }
    }
    None
}

/// System-wide update lock path (`0644` inside `/Library/Logs/NyaRemoteControl`) held by a root
/// `nya-updater` job while replacing `NyaRemoteControl.app` so manual Dock clicks yield.
pub fn system_update_lock_path() -> PathBuf {
    Path::new(SYSTEM_LOG_DIR).join("updating.lock")
}

/// Per-user update lock path (`~/Library/Logs/NyaRemoteControl/updating.lock`) held by a non-root
/// `nya-updater` job while replacing a user-writable `NyaRemoteControl.app`.
pub fn user_update_lock_path() -> PathBuf {
    if let Some(home) = user_home_dir() {
        home.join("Library/Logs/NyaRemoteControl/updating.lock")
    } else {
        user_update_dir().join("updating.lock")
    }
}

fn default_update_lock_path(work_dir: &Path) -> PathBuf {
    if cfg!(test) || std::env::var_os("NYA_UPDATE_LOG_IN_WORKDIR").is_some() {
        return work_dir.join("updating.lock");
    }
    if is_root() {
        system_update_lock_path()
    } else {
        user_update_lock_path()
    }
}

const LOCK_MAX_AGE: Duration = Duration::from_secs(300);
const PENDING_LOCK_MAX_AGE: Duration = Duration::from_secs(15);

fn write_update_lock(path: &Path, content: &str) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
        if is_root() && parent == Path::new(SYSTEM_LOG_DIR) {
            set_root_wheel_ownership(parent);
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o755));
        }
    }
    let tmp = path.with_file_name(format!("updating.lock.tmp-{}", std::process::id()));
    if fs::write(&tmp, content).is_ok() {
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o644));
        set_root_wheel_ownership(&tmp);
        if fs::rename(&tmp, path).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    }
}

fn clear_update_lock_if_matches(path: &Path, expected: &str) {
    if let Ok(text) = fs::read_to_string(path) {
        let trimmed = text.trim();
        if trimmed == expected || trimmed == "pending" {
            let _ = fs::remove_file(path);
        }
    }
}

struct UpdateLockGuard {
    path: PathBuf,
    pid_str: String,
}

impl UpdateLockGuard {
    fn acquire(path: PathBuf) -> Self {
        let pid_str = std::process::id().to_string();
        write_update_lock(&path, &pid_str);
        Self { path, pid_str }
    }
}

impl Drop for UpdateLockGuard {
    fn drop(&mut self) {
        clear_update_lock_if_matches(&self.path, &self.pid_str);
    }
}

fn pid_is_alive(pid: u32) -> bool {
    if pid == 0 || pid > i32::MAX as u32 {
        return false;
    }
    // SAFETY: kill(pid, 0) checks process existence without delivering a signal.
    let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
    if rc == 0 {
        return true;
    }
    // EPERM means the process exists and is owned by another user (e.g. root updater vs user GUI).
    std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// Reports whether `path` currently holds a live (non-stale) update lock.
pub fn lock_is_active(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    let age = meta
        .modified()
        .ok()
        .and_then(|m| SystemTime::now().duration_since(m).ok())
        .unwrap_or_default();
    let Ok(text) = fs::read_to_string(path) else {
        return false;
    };
    let trimmed = text.trim();
    if trimmed == "pending" {
        return age <= PENDING_LOCK_MAX_AGE;
    }
    if age > LOCK_MAX_AGE {
        return false;
    }
    let Ok(pid) = trimmed.parse::<u32>() else {
        return false;
    };
    pid_is_alive(pid)
}

/// Reports whether an unattended `nya-updater` job is currently replacing `NyaRemoteControl.app`.
///
/// Called at GUI startup before acquiring the single-instance lock: if the user accidentally
/// clicks the Dock icon mid-update, exiting immediately avoids competing with the updater,
/// which will relaunch the new version moments later.
pub fn is_update_in_progress() -> bool {
    lock_is_active(&system_update_lock_path()) || lock_is_active(&user_update_lock_path())
}

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub fn effective_repo() -> String {
    std::env::var("NYA_UPDATE_REPO")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| MACOS_REPO.to_owned())
}

fn valid_repo(repo: &str) -> bool {
    let parts: Vec<&str> = repo.split('/').collect();
    parts.len() == 2
        && parts.iter().all(|p| {
            !p.is_empty()
                && p.chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        })
}

fn plain_file_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 240
        && name != "."
        && name != ".."
        && !name.contains('/')
        && !name.contains('\\')
}

/// Query GitHub Releases for the latest stable macOS release of `repo`.
pub fn latest(repo: &str) -> Result<Release> {
    latest_for_channel(repo, UpdateChannel::Stable)
}

/// Query GitHub Releases for the latest macOS release of `repo` on `channel`.
pub fn latest_for_channel(repo: &str, channel: UpdateChannel) -> Result<Release> {
    if !valid_repo(repo) {
        bail!("更新仓库配置无效：{repo}");
    }
    let api_base = std::env::var("NYA_UPDATE_API_BASE")
        .ok()
        .map(|s| s.trim_end_matches('/').to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "https://api.github.com".into());
    match channel {
        UpdateChannel::Stable => {
            let url = format!("{api_base}/repos/{repo}/releases/latest");
            let body = fetch_bytes(&url, "application/vnd.github+json", MAX_API_BYTES)
                .context("查询 GitHub 最新版本")?;
            parse_release_for_arch(&body, repo, std::env::consts::ARCH)
        }
        UpdateChannel::Beta => {
            let url = format!("{api_base}/repos/{repo}/releases?per_page=30");
            let body = fetch_bytes(&url, "application/vnd.github+json", MAX_API_BYTES)
                .context("查询 GitHub 测试版与最新版本")?;
            parse_latest_for_beta_and_arch(&body, repo, std::env::consts::ARCH)
        }
    }
}

pub fn parse_release_for_arch(json_bytes: &[u8], repo: &str, arch: &str) -> Result<Release> {
    let r: GhRelease = serde_json::from_slice(json_bytes).context("解析版本信息")?;
    build_release_for_arch(r, repo, arch, false)
}

pub fn parse_latest_for_beta_and_arch(json_bytes: &[u8], repo: &str, arch: &str) -> Result<Release> {
    let list: Vec<GhRelease> = serde_json::from_slice(json_bytes).context("解析版本列表")?;
    let mut best: Option<Release> = None;
    for r in list {
        if r.draft {
            continue;
        }
        let Ok(candidate) = build_release_for_arch(r, repo, arch, true) else {
            continue;
        };
        let replace = match &best {
            None => true,
            Some(cur) => match (parse_version(&candidate.version), parse_version(&cur.version)) {
                (Some(a), Some(b)) => cmp_version(&a, &b) == std::cmp::Ordering::Greater,
                _ => false,
            },
        };
        if replace {
            best = Some(candidate);
        }
    }
    best.ok_or_else(|| anyhow!("没有找到适用于当前 Mac ({arch}) 的 Beta 或正式版 DMG 安装包"))
}

fn build_release_for_arch(r: GhRelease, repo: &str, arch: &str, allow_prerelease: bool) -> Result<Release> {
    if r.draft {
        bail!("最新版本是草稿");
    }
    let version = r.tag_name.trim().trim_start_matches('v').to_owned();
    let Some((_, pre)) = parse_version(&version) else {
        bail!("发布版本号格式无效：{}", r.tag_name);
    };
    if !allow_prerelease && (r.prerelease || pre.is_some()) {
        bail!("最新版本是草稿或预发布版");
    }
    let suffixes: &[&str] = match arch {
        "aarch64" | "arm64" => &[
            "_macos-arm64.dmg",
            "_macos_arm64.dmg",
            "_macos-aarch64.dmg",
            "_macos_aarch64.dmg",
            "_macos-universal.dmg",
            "_macos_universal.dmg",
        ],
        "x86_64" => &[
            "_macos-x86_64.dmg",
            "_macos_x86_64.dmg",
            "_macos-x64.dmg",
            "_macos_x64.dmg",
            "_macos-amd64.dmg",
            "_macos_amd64.dmg",
            "_macos-universal.dmg",
            "_macos_universal.dmg",
        ],
        other => bail!("不支持自动更新的处理器架构：{other}"),
    };

    let mut found_dmg: Option<&GhAsset> = None;
    'outer: for suffix in suffixes {
        for a in &r.assets {
            let lower = a.name.to_ascii_lowercase();
            if plain_file_name(&a.name) && lower.ends_with(suffix) {
                found_dmg = Some(a);
                break 'outer;
            }
        }
    }
    let dmg = found_dmg.ok_or_else(|| anyhow!("{} 没有适用于当前 Mac ({arch}) 的 DMG 安装包", r.tag_name))?;
    let per_file_sha = format!("{}.sha256", dmg.name);
    let sha = r
        .assets
        .iter()
        .find(|a| a.name == per_file_sha)
        .or_else(|| r.assets.iter().find(|a| a.name == "SHA256SUMS"))
        .ok_or_else(|| anyhow!("{} 缺少安装包 SHA-256 校验文件", r.tag_name))?;

    let allow_custom = std::env::var_os("NYA_UPDATE_ALLOW_CUSTOM_URL").is_some();
    if !allow_custom {
        let expected_prefix = format!("https://github.com/{repo}/releases/download/");
        for a in [dmg, sha] {
            if !a
                .browser_download_url
                .to_ascii_lowercase()
                .starts_with(&expected_prefix.to_ascii_lowercase())
            {
                bail!("{} 的下载地址不属于可信仓库 {repo}", a.name);
            }
        }
    }

    Ok(Release {
        version,
        notes: r.body.unwrap_or_default(),
        page: r.html_url,
        installer: Asset {
            name: dmg.name.clone(),
            url: dmg.browser_download_url.clone(),
            size: dmg.size,
        },
        sha256: Asset {
            name: sha.name.clone(),
            url: sha.browser_download_url.clone(),
            size: sha.size,
        },
    })
}

/// SemVer comparison (`MAJOR.MINOR.PATCH[-PRE][+BUILD]`): returns true iff `candidate > current`.
pub fn is_newer(candidate: &str, current: &str) -> bool {
    match (parse_version(candidate), parse_version(current)) {
        (Some(a), Some(b)) => cmp_version(&a, &b) == std::cmp::Ordering::Greater,
        _ => false,
    }
}

type ParsedVersion<'a> = ([u64; 3], Option<&'a str>);

fn parse_version(v: &str) -> Option<ParsedVersion<'_>> {
    let v = v.trim().trim_start_matches('v');
    let v = v.split('+').next()?;
    let (core, pre) = match v.split_once('-') {
        Some((_, "")) => return None,
        Some((c, p)) => (c, Some(p)),
        None => (v, None),
    };
    let mut n = [0u64; 3];
    let mut parts = core.split('.');
    for x in &mut n {
        *x = parts.next()?.parse().ok()?;
    }
    if parts.next().is_some() {
        return None;
    }
    Some((n, pre))
}

fn cmp_version(a: &ParsedVersion, b: &ParsedVersion) -> std::cmp::Ordering {
    use std::cmp::Ordering::*;
    match a.0.cmp(&b.0) {
        Equal => {}
        o => return o,
    }
    match (a.1, b.1) {
        (None, None) => Equal,
        (None, Some(_)) => Greater,
        (Some(_), None) => Less,
        (Some(x), Some(y)) => {
            let (mut xs, mut ys) = (x.split('.'), y.split('.'));
            loop {
                match (xs.next(), ys.next()) {
                    (None, None) => return Equal,
                    (None, Some(_)) => return Less,
                    (Some(_), None) => return Greater,
                    (Some(p), Some(q)) => {
                        let o = match (p.parse::<u64>(), q.parse::<u64>()) {
                            (Ok(m), Ok(n)) => m.cmp(&n),
                            (Ok(_), Err(_)) => Less,
                            (Err(_), Ok(_)) => Greater,
                            (Err(_), Err(_)) => p.cmp(q),
                        };
                        if o != Equal {
                            return o;
                        }
                    }
                }
            }
        }
    }
}

/// Extract the expected lowercase 64-char SHA-256 hex digest for `file_name`
/// from either a single-file `.sha256` or a multi-line `SHA256SUMS` file.
pub fn parse_expected_sha256(text: &str, file_name: &str) -> Option<String> {
    // 1. Exact filename match in `sha256sum` / `shasum -a 256` format (`<hex>  <name>` or `<hex> *<name>`).
    for raw in text.lines() {
        let line = raw.trim_end_matches('\r').trim();
        if line.len() >= 66 {
            let (hash, rest) = line.split_at(64);
            if hash.bytes().all(|b| b.is_ascii_hexdigit()) {
                if let Some(name) = rest.strip_prefix("  ").or_else(|| rest.strip_prefix(" *")) {
                    let base = Path::new(name.trim())
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or(name.trim());
                    if base == file_name {
                        return Some(hash.to_ascii_lowercase());
                    }
                }
            }
        }
    }
    // 2. Single-hash `.sha256` file (`<64 hex>` or `<64 hex> <anything>` on a single non-empty line).
    let non_empty: Vec<&str> = text.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    if non_empty.len() == 1 && file_name != "SHA256SUMS" {
        let tok = non_empty[0].split_whitespace().next()?;
        if tok.len() == 64 && tok.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Some(tok.to_ascii_lowercase());
        }
    }
    None
}

pub fn sha256_file(path: &Path) -> Result<String> {
    let mut f = File::open(path).with_context(|| format!("打开 {}", path.display()))?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(hex(&h.finalize()))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn user_agent() -> String {
    format!("NyaRemoteControl-macos/{}", env!("CARGO_PKG_VERSION"))
}

/// Fetch a small HTTP(S) resource into memory via `/usr/bin/curl` (respects macOS Keychain & proxies).
pub fn fetch_bytes(url: &str, accept: &str, limit: usize) -> Result<Vec<u8>> {
    let mut child = Command::new("/usr/bin/curl")
        .args([
            "-fsSL",
            "--connect-timeout",
            "15",
            "--max-time",
            "60",
            "-H",
            &format!("Accept: {accept}"),
            "-H",
            &format!("User-Agent: {}", user_agent()),
            "-H",
            "X-GitHub-Api-Version: 2022-11-28",
            url,
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .context("无法启动 /usr/bin/curl")?;

    let mut stdout = child.stdout.take().ok_or_else(|| anyhow!("curl stdout 不可用"))?;
    let mut out = Vec::new();
    let mut buf = [0u8; 16 * 1024];
    loop {
        let n = stdout.read(&mut buf)?;
        if n == 0 {
            break;
        }
        if out.len() + n > limit {
            let _ = child.kill();
            let _ = child.wait();
            bail!("响应内容过大（超过 {limit} 字节）");
        }
        out.extend_from_slice(&buf[..n]);
    }
    let mut stderr_str = String::new();
    if let Some(mut se) = child.stderr.take() {
        let _ = se.read_to_string(&mut stderr_str);
    }
    let status = child.wait()?;
    if !status.success() {
        let detail = stderr_str.trim();
        if detail.is_empty() {
            bail!("请求失败（curl 退出码 {:?}）", status.code());
        } else {
            bail!("请求失败：{detail}");
        }
    }
    Ok(out)
}

/// Fetch and parse the expected SHA-256 checksum for `release.installer`.
pub fn fetch_expected_sha256(release: &Release) -> Result<String> {
    let sha_bytes = fetch_bytes(&release.sha256.url, "application/octet-stream", MAX_SHA_BYTES)
        .context("下载 SHA-256 校验文件")?;
    let text = String::from_utf8_lossy(&sha_bytes);
    parse_expected_sha256(&text, &release.installer.name)
        .ok_or_else(|| anyhow!("校验文件 {} 中未找到 {} 的 SHA-256", release.sha256.name, release.installer.name))
}

/// Download `release.installer` into `dir` with streaming progress and SHA-256 verification.
/// Reuses an existing file in `dir` if its SHA-256 already matches.
pub fn download_installer(release: &Release, dir: &Path, progress: Progress) -> Result<PathBuf> {
    if !plain_file_name(&release.installer.name) {
        bail!("安装包文件名不安全：{}", release.installer.name);
    }
    fs::create_dir_all(dir).with_context(|| format!("创建更新目录 {}", dir.display()))?;
    let want = fetch_expected_sha256(release)?;
    let dest = dir.join(&release.installer.name);
    if dest.is_file() && sha256_file(&dest).ok().as_deref() == Some(want.as_str()) {
        let total = release.installer.size.max(1);
        progress(total, Some(total));
        return Ok(dest);
    }

    let part = dir.join(format!("{}.part-{}", release.installer.name, std::process::id()));
    let _ = fs::remove_file(&part);

    let dl_res = (|| -> Result<()> {
        let mut child = Command::new("/usr/bin/curl")
            .args([
                "-fsSL",
                "--connect-timeout",
                "15",
                "--speed-time",
                "30",
                "--speed-limit",
                "1024",
                "-H",
                "Accept: application/octet-stream",
                "-H",
                &format!("User-Agent: {}", user_agent()),
                &release.installer.url,
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .context("无法启动 /usr/bin/curl 下载安装包")?;

        let mut stdout = child.stdout.take().ok_or_else(|| anyhow!("curl stdout 不可用"))?;
        let mut file = File::create(&part).with_context(|| format!("创建 {}", part.display()))?;
        let mut hasher = Sha256::new();
        let mut buf = vec![0u8; 64 * 1024];
        let mut done = 0u64;
        let expected_total = (release.installer.size > 0).then_some(release.installer.size);

        loop {
            let n = stdout.read(&mut buf)?;
            if n == 0 {
                break;
            }
            done += n as u64;
            if done > MAX_DMG_BYTES {
                let _ = child.kill();
                let _ = child.wait();
                bail!("安装包大小超过安全上限");
            }
            hasher.update(&buf[..n]);
            file.write_all(&buf[..n])?;
            progress(done, expected_total);
        }
        file.sync_all()?;

        let mut stderr_str = String::new();
        if let Some(mut se) = child.stderr.take() {
            let _ = se.read_to_string(&mut stderr_str);
        }
        let status = child.wait()?;
        if !status.success() {
            let detail = stderr_str.trim();
            bail!(
                "下载中断{}",
                if detail.is_empty() {
                    String::new()
                } else {
                    format!("：{detail}")
                }
            );
        }
        if done == 0 {
            bail!("下载的安装包为空");
        }
        if release.installer.size > 0 && done != release.installer.size {
            bail!(
                "安装包大小不符（已下载 {} 字节，应为 {} 字节）",
                done,
                release.installer.size
            );
        }
        let got = hex(&hasher.finalize());
        if got != want {
            bail!("安装包 SHA-256 校验失败（实际 {got}，应为 {want}），已丢弃");
        }
        Ok(())
    })();

    if let Err(e) = dl_res {
        let _ = fs::remove_file(&part);
        return Err(e);
    }
    let _ = fs::remove_file(&dest);
    fs::rename(&part, &dest).with_context(|| format!("保存安装包到 {}", dest.display()))?;
    Ok(dest)
}

/// Locate the enclosing `.app` bundle for an executable running inside
/// `<App>.app/Contents/MacOS/<bin>` or `<App>.app/Contents/Helpers/...`.
pub fn find_enclosing_app_bundle(exe: &Path) -> Option<PathBuf> {
    let mut cur = exe.parent();
    while let Some(dir) = cur {
        if dir.extension().and_then(|e| e.to_str()) == Some("app") {
            // Skip nested `Contents/Helpers/NyaHostAgent.app` to find the outer `NyaRemoteControl.app`.
            let is_nested_helper = dir
                .parent()
                .and_then(|p| p.file_name())
                .and_then(|n| n.to_str())
                == Some("Helpers");
            if !is_nested_helper && dir.join("Contents/Info.plist").is_file() {
                return Some(dir.to_path_buf());
            }
        }
        cur = dir.parent();
    }
    None
}

/// Resolve the active `.app` bundle of the running executable (canonicalized if possible).
pub fn current_app_bundle() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let canonical = exe.canonicalize().unwrap_or(exe);
    find_enclosing_app_bundle(&canonical)
}

/// Resolve the `.app` bundle referenced by `/Library/LaunchDaemons/com.nyaremote.host.daemon.plist`,
/// falling back to `current_app_bundle()` or `/Applications/NyaRemoteControl.app`.
pub fn installed_service_app_bundle() -> Option<PathBuf> {
    if let Ok(raw) = fs::read_to_string(DAEMON_PLIST) {
        for line in raw.lines() {
            let trimmed = line.trim();
            if let Some(inner) = trimmed
                .strip_prefix("<string>")
                .and_then(|s| s.strip_suffix("</string>"))
            {
                let p = Path::new(inner);
                if let Some(app) = find_enclosing_app_bundle(p) {
                    return Some(app);
                }
            }
        }
    }
    current_app_bundle().or_else(|| {
        let def = PathBuf::from("/Applications/NyaRemoteControl.app");
        def.join("Contents/Info.plist").is_file().then_some(def)
    })
}

pub fn is_on_dmg_volume(app_bundle: &Path) -> bool {
    app_bundle.starts_with("/Volumes/")
}

pub fn dir_is_writable(dir: &Path) -> bool {
    let probe = dir.join(format!(".nyaremote-update-probe-{}", std::process::id()));
    match OpenOptions::new().write(true).create_new(true).open(&probe) {
        Ok(_) => {
            let _ = fs::remove_file(&probe);
            true
        }
        Err(_) => false,
    }
}

pub fn service_plist_installed() -> bool {
    Path::new(DAEMON_PLIST).exists()
}

/// True when `/Library/LaunchDaemons/com.nyaremote.host.daemon.plist` exists
/// and targets `app_bundle` (e.g. `/Applications/NyaRemoteControl.app`).
pub fn service_targets_bundle(app_bundle: &Path) -> bool {
    if !service_plist_installed() {
        return false;
    }
    let Some(installed) = installed_service_app_bundle() else {
        return false;
    };
    let a = app_bundle.canonicalize().unwrap_or_else(|_| app_bundle.to_path_buf());
    let b = installed.canonicalize().unwrap_or(installed);
    a == b
}

pub const UPDATER_LABEL: &str = "com.nyaremote.updater";

#[derive(Debug, Clone)]
pub struct LaunchOptions {
    pub installer: PathBuf,
    pub app_bundle: PathBuf,
    pub work_dir: PathBuf,
    pub from: String,
    pub to: String,
    pub service: bool,
    pub wait_pid: Option<u32>,
    pub relaunch_gui: bool,
    pub relaunch_uid: Option<u32>,
    pub status_file: Option<PathBuf>,
    pub lock_file: Option<PathBuf>,
}

fn clean_stale_updater_binaries(work_dir: &Path) {
    let Ok(entries) = fs::read_dir(work_dir) else {
        return;
    };
    let me = std::process::id().to_string();
    for entry in entries.flatten() {
        let path = entry.path();
        if let Some(name) = path.file_name().and_then(|s| s.to_str()) {
            if name.starts_with("nya-updater-") && !name.ends_with(&me) {
                let _ = fs::remove_file(&path);
            }
        }
    }
}

fn prepare_updater_binary(app_bundle: &Path, work_dir: &Path) -> Result<PathBuf> {
    let src = app_bundle.join("Contents/Helpers/nya-server");
    if !src.is_file() {
        bail!(
            "当前应用缺少内置更新组件 {}，请从发布页手动下载新版本",
            src.display()
        );
    }
    fs::create_dir_all(work_dir).with_context(|| format!("创建更新工作目录 {}", work_dir.display()))?;
    clean_stale_updater_binaries(work_dir);
    let dst = work_dir.join(format!("nya-updater-{}", std::process::id()));
    fs::copy(&src, &dst).with_context(|| format!("准备更新程序 {}", dst.display()))?;
    fs::set_permissions(&dst, fs::Permissions::from_mode(0o755))?;
    Ok(dst)
}

fn build_subcommand_args(subcmd: &str, opts: &LaunchOptions) -> Vec<String> {
    let mut args = vec![
        subcmd.to_owned(),
        "--installer".to_owned(),
        opts.installer.to_string_lossy().into_owned(),
        "--app-bundle".to_owned(),
        opts.app_bundle.to_string_lossy().into_owned(),
        "--work-dir".to_owned(),
        opts.work_dir.to_string_lossy().into_owned(),
        "--from".to_owned(),
        opts.from.clone(),
        "--to".to_owned(),
        opts.to.clone(),
    ];
    if opts.service {
        args.push("--service".into());
    }
    if let Some(pid) = opts.wait_pid {
        args.push("--wait-pid".into());
        args.push(pid.to_string());
    }
    if opts.relaunch_gui {
        args.push("--relaunch-gui".into());
    }
    if let Some(uid) = opts.relaunch_uid {
        args.push("--relaunch-uid".into());
        args.push(uid.to_string());
    }
    if let Some(sf) = &opts.status_file {
        args.push("--status-file".into());
        args.push(sf.to_string_lossy().into_owned());
    }
    if let Some(lf) = &opts.lock_file {
        args.push("--lock-file".into());
        args.push(lf.to_string_lossy().into_owned());
    }
    args
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

fn updater_plist_xml(
    updater_bin: &Path,
    apply_args: &[String],
    work_dir: &Path,
    log_path: &Path,
) -> String {
    let mut argv_xml = format!(
        "        <string>{}</string>\n",
        xml_escape(&updater_bin.to_string_lossy())
    );
    for a in apply_args {
        argv_xml.push_str(&format!("        <string>{}</string>\n", xml_escape(a)));
    }
    let log_escaped = xml_escape(&log_path.to_string_lossy());
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{UPDATER_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
{argv_xml}    </array>
    <key>WorkingDirectory</key>
    <string>{}</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>AbandonProcessGroup</key>
    <true/>
    <key>StandardOutPath</key>
    <string>{log_escaped}</string>
    <key>StandardErrorPath</key>
    <string>{log_escaped}</string>
</dict>
</plist>
"#,
        xml_escape(&work_dir.to_string_lossy())
    )
}

fn updater_log_path_for_current_user(work_dir: &Path) -> PathBuf {
    if cfg!(test) || std::env::var_os("NYA_UPDATE_LOG_IN_WORKDIR").is_some() {
        return work_dir.join("update.log");
    }
    if is_root() {
        let _ = fs::create_dir_all(SYSTEM_LOG_DIR);
        let _ = fs::set_permissions(SYSTEM_LOG_DIR, fs::Permissions::from_mode(0o755));
        Path::new(SYSTEM_LOG_DIR).join("update.log")
    } else {
        let home = std::env::var("HOME").unwrap_or_default();
        if !home.is_empty() {
            let d = Path::new(&home).join("Library/Logs/NyaRemoteControl");
            let _ = fs::create_dir_all(&d);
            d.join("update.log")
        } else {
            work_dir.join("update.log")
        }
    }
}

fn set_root_wheel_ownership(path: &Path) {
    if is_root() {
        if let Ok(c) = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()) {
            unsafe {
                let _ = libc::chown(c.as_ptr(), 0, 0);
            }
        }
    }
}

/// Register and start `com.nyaremote.updater` as an independent one-shot `launchd` job (`PPID = 1`)
/// in `domain` (`"system"` or `"gui/<uid>"`), completely isolated from the caller's job lifecycle.
fn bootstrap_launchd_updater(domain: &str, updater: &Path, opts: &LaunchOptions) -> Result<()> {
    fs::create_dir_all(&opts.work_dir)?;
    if is_root() {
        set_root_wheel_ownership(&opts.work_dir);
        let _ = fs::set_permissions(&opts.work_dir, fs::Permissions::from_mode(0o755));
    }
    let log_path = updater_log_path_for_current_user(&opts.work_dir);
    let apply_args = build_subcommand_args("apply-update", opts);
    let plist_path = opts.work_dir.join(format!("{UPDATER_LABEL}.plist"));
    let xml = updater_plist_xml(updater, &apply_args, &opts.work_dir, &log_path);
    fs::write(&plist_path, xml).with_context(|| format!("写入 {}", plist_path.display()))?;
    fs::set_permissions(&plist_path, fs::Permissions::from_mode(0o644))?;
    set_root_wheel_ownership(&plist_path);

    let service_target = format!("{domain}/{UPDATER_LABEL}");
    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &service_target])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    let lock_path = opts
        .lock_file
        .clone()
        .unwrap_or_else(|| default_update_lock_path(&opts.work_dir));
    // Mark update as starting before launchctl bootstrap returns so a Dock click during the
    // brief gap while launchd execs nya-updater already sees an active lock.
    write_update_lock(&lock_path, "pending");

    let out = Command::new("/bin/launchctl")
        .args(["bootstrap", domain])
        .arg(&plist_path)
        .stdin(Stdio::null())
        .output()
        .context("调用 launchctl bootstrap 启动独立更新任务失败");
    let out = match out {
        Ok(o) => o,
        Err(e) => {
            clear_update_lock_if_matches(&lock_path, "pending");
            return Err(e);
        }
    };
    if !out.status.success() {
        clear_update_lock_if_matches(&lock_path, "pending");
        let err = String::from_utf8_lossy(&out.stderr).trim().to_owned();
        bail!(
            "launchctl bootstrap {domain} 失败：{}",
            if err.is_empty() {
                format!("退出码 {:?}", out.status.code())
            } else {
                err
            }
        );
    }
    Ok(())
}

/// Spawn `nya-updater apply-update …` as an independent one-shot `launchd` job (`PPID = 1`),
/// falling back to a detached process group if user-domain `launchctl` is unavailable (e.g. SSH).
pub fn launch_detached_updater(opts: &LaunchOptions) -> Result<()> {
    if is_root() {
        let sys_dir = system_update_dir();
        fs::create_dir_all(&sys_dir)?;
        set_root_wheel_ownership(&sys_dir);
        let _ = fs::set_permissions(&sys_dir, fs::Permissions::from_mode(0o755));

        let staged_dmg = if opts.installer.starts_with(&sys_dir) || opts.installer.is_dir() {
            opts.installer.clone()
        } else {
            let name = opts
                .installer
                .file_name()
                .ok_or_else(|| anyhow!("无效的安装包路径"))?;
            let dst = sys_dir.join(name);
            fs::copy(&opts.installer, &dst)
                .with_context(|| format!("复制安装包到 {}", dst.display()))?;
            let _ = fs::set_permissions(&dst, fs::Permissions::from_mode(0o600));
            set_root_wheel_ownership(&dst);
            dst
        };

        let updater = prepare_updater_binary(&opts.app_bundle, &sys_dir)?;
        set_root_wheel_ownership(&updater);
        if opts.service {
            let _ = fs::remove_file(Outcome::system_path());
        }
        let mut sys_opts = opts.clone();
        sys_opts.installer = staged_dmg;
        sys_opts.work_dir = sys_dir;
        return bootstrap_launchd_updater("system", &updater, &sys_opts);
    }

    let updater = prepare_updater_binary(&opts.app_bundle, &opts.work_dir)?;
    let uid = unsafe { libc::geteuid() };
    if bootstrap_launchd_updater(&format!("gui/{uid}"), &updater, opts).is_ok() {
        return Ok(());
    }

    let args = build_subcommand_args("apply-update", opts);
    let child = Command::new(&updater)
        .args(&args)
        .current_dir(&opts.work_dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
        .with_context(|| format!("启动独立更新程序 {}", updater.display()))?;
    let lock_path = opts
        .lock_file
        .clone()
        .unwrap_or_else(|| default_update_lock_path(&opts.work_dir));
    write_update_lock(&lock_path, &child.id().to_string());
    Ok(())
}

fn shell_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// Request macOS admin privileges via `osascript` and synchronously stage + bootstrap
/// `system/com.nyaremote.updater` under `launchd` (no `nohup` or `&` inside `authtrampoline`,
/// which macOS rejects with `Domain does not support specified action` / coalition teardown).
pub fn launch_elevated_updater_via_osascript(opts: &LaunchOptions) -> Result<()> {
    let temp_updater = prepare_updater_binary(&opts.app_bundle, &opts.work_dir)?;
    let mut parts = vec![shell_single_quote(&temp_updater.to_string_lossy())];
    for a in build_subcommand_args("stage-update", opts) {
        parts.push(shell_single_quote(&a));
    }
    let shell_cmd = parts.join(" ");
    let escaped = shell_cmd.replace('\\', "\\\\").replace('"', "\\\"");
    let script = format!("do shell script \"{escaped}\" with administrator privileges");
    let out = Command::new("/usr/bin/osascript")
        .args(["-e", &script])
        .stdin(Stdio::null())
        .output()
        .context("调用系统管理员授权窗口失败")?;
    let _ = fs::remove_file(&temp_updater);
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_owned();
        if err.contains("-128") || err.to_ascii_lowercase().contains("user canceled") {
            bail!("已取消管理员授权");
        }
        bail!(
            "{}",
            if err.is_empty() {
                format!("管理员授权失败（代码 {:?}）", out.status.code())
            } else {
                err
            }
        );
    }
    Ok(())
}

/// Synchronous root staging entry point (`nya-updater stage-update …`) run inside `osascript`:
/// copies the verified DMG & updater binary out of user `$TMPDIR` into `/Library/Application Support/NyaRemoteControl/update`
/// and bootstraps `system/com.nyaremote.updater` directly under PID 1 (`launchd`).
pub fn stage_elevated_update(opts: ApplyOptions) -> Result<()> {
    if !is_root() {
        bail!("stage-update 需要 root 权限");
    }
    let sys_dir = system_update_dir();
    fs::create_dir_all(&sys_dir)
        .with_context(|| format!("创建系统更新目录 {}", sys_dir.display()))?;
    set_root_wheel_ownership(&sys_dir);
    fs::set_permissions(&sys_dir, fs::Permissions::from_mode(0o755))?;

    let mut log = UpdateLogger::open(&sys_dir);
    log.line(format!(
        "stage-update {} -> {}: staging installer {} for target {}",
        opts.from,
        opts.to,
        opts.installer.display(),
        opts.app_bundle.display()
    ));

    let staged_dmg = if opts.installer.starts_with(&sys_dir) || opts.installer.is_dir() {
        opts.installer.clone()
    } else {
        let dmg_name = opts
            .installer
            .file_name()
            .ok_or_else(|| anyhow!("无效的 DMG 文件名"))?;
        let dst = sys_dir.join(dmg_name);
        fs::copy(&opts.installer, &dst)
            .with_context(|| format!("复制 DMG 到受保护目录 {} 失败", dst.display()))?;
        fs::set_permissions(&dst, fs::Permissions::from_mode(0o600))?;
        set_root_wheel_ownership(&dst);
        let _ = fs::remove_file(&opts.installer);
        dst
    };

    let exe_src = std::env::current_exe()
        .ok()
        .filter(|p| p.is_file())
        .unwrap_or_else(|| opts.app_bundle.join("Contents/Helpers/nya-server"));
    let staged_updater = sys_dir.join(format!("nya-updater-{}", std::process::id()));
    clean_stale_updater_binaries(&sys_dir);
    fs::copy(&exe_src, &staged_updater)
        .with_context(|| format!("复制更新程序到 {} 失败", staged_updater.display()))?;
    fs::set_permissions(&staged_updater, fs::Permissions::from_mode(0o755))?;
    set_root_wheel_ownership(&staged_updater);

    if opts.service {
        let _ = fs::remove_file(Outcome::system_path());
    }

    let launch_opts = LaunchOptions {
        installer: staged_dmg,
        app_bundle: opts.app_bundle,
        work_dir: sys_dir,
        from: opts.from.clone(),
        to: opts.to.clone(),
        service: opts.service,
        wait_pid: opts.wait_pid,
        relaunch_gui: opts.relaunch_gui,
        relaunch_uid: opts.relaunch_uid,
        status_file: opts.status_file.clone(),
        lock_file: opts.lock_file.clone(),
    };
    write_status_file(
        opts.status_file.as_deref(),
        &opts.from,
        &opts.to,
        15,
        "正在等待旧版本退出…",
        false,
        true,
    );
    bootstrap_launchd_updater("system", &staged_updater, &launch_opts)?;
    log.line("bootstrapped system/com.nyaremote.updater under launchd");
    Ok(())
}

#[derive(Debug, Clone)]
pub struct ApplyOptions {
    pub installer: PathBuf,
    pub app_bundle: PathBuf,
    pub work_dir: PathBuf,
    pub from: String,
    pub to: String,
    pub service: bool,
    pub wait_pid: Option<u32>,
    pub relaunch_gui: bool,
    pub relaunch_uid: Option<u32>,
    pub status_file: Option<PathBuf>,
    pub lock_file: Option<PathBuf>,
}

/// Atomically write human-readable update progress JSON (`0644`) for the macOS floating HUD.
pub fn write_status_file(
    path: Option<&Path>,
    from: &str,
    to: &str,
    progress: u32,
    step: &str,
    done: bool,
    ok: bool,
) {
    let Some(p) = path else { return };
    if let Some(parent) = p.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let payload = json!({
        "from": from,
        "to": to,
        "progress": progress.min(100),
        "step": step,
        "done": done,
        "ok": ok,
        "unix": unix_now(),
    })
    .to_string();
    let tmp = p.with_extension("json.tmp");
    if fs::write(&tmp, payload).is_ok() {
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o644));
        let _ = fs::rename(&tmp, p);
    }
}

struct UpdateLogger {
    file: Option<File>,
}

impl UpdateLogger {
    fn open(work_dir: &Path) -> Self {
        let log_path = updater_log_path_for_current_user(work_dir);
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&log_path)
            .or_else(|_| {
                OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(work_dir.join("update.log"))
            })
            .ok();
        Self { file }
    }

    fn line(&mut self, msg: impl AsRef<str>) {
        let ts = local_timestamp();
        if let Some(f) = &mut self.file {
            let _ = writeln!(f, "{ts} {}", msg.as_ref());
            let _ = f.flush();
        }
    }
}

fn local_timestamp() -> String {
    unsafe {
        let t = unix_now() as libc::time_t;
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&t, &mut tm).is_null() {
            return format!("{t}");
        }
        format!(
            "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
            tm.tm_year + 1900,
            tm.tm_mon + 1,
            tm.tm_mday,
            tm.tm_hour,
            tm.tm_min,
            tm.tm_sec
        )
    }
}

struct DmgMountGuard {
    mount_point: PathBuf,
}

impl Drop for DmgMountGuard {
    fn drop(&mut self) {
        let _ = Command::new("/usr/bin/hdiutil")
            .args(["detach", "-force"])
            .arg(&self.mount_point)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let _ = fs::remove_dir_all(&self.mount_point);
    }
}

fn mount_dmg_readonly(dmg_path: &Path, work_dir: &Path) -> Result<DmgMountGuard> {
    let mnt = work_dir.join(format!("mnt-{}-{}", std::process::id(), unix_now()));
    fs::create_dir_all(&mnt).with_context(|| format!("创建挂载目录 {}", mnt.display()))?;
    let out = Command::new("/usr/bin/hdiutil")
        .args(["attach", "-nobrowse", "-readonly", "-noverify", "-mountpoint"])
        .arg(&mnt)
        .arg(dmg_path)
        .stdin(Stdio::null())
        .output()
        .context("调用 hdiutil 挂载 DMG 失败")?;
    if !out.status.success() {
        let _ = fs::remove_dir_all(&mnt);
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_owned();
        bail!("挂载 DMG 失败：{stderr}");
    }
    Ok(DmgMountGuard { mount_point: mnt })
}

fn find_app_in_dir(dir: &Path, preferred_name: Option<&str>) -> Result<PathBuf> {
    if let Some(pref) = preferred_name {
        let cand = dir.join(pref);
        if cand.is_dir() && cand.extension().and_then(|e| e.to_str()) == Some("app") {
            return Ok(cand);
        }
    }
    for entry in fs::read_dir(dir).with_context(|| format!("读取挂载目录 {}", dir.display()))? {
        let entry = entry?;
        let p = entry.path();
        if p.is_dir() && p.extension().and_then(|e| e.to_str()) == Some("app") {
            return Ok(p);
        }
    }
    bail!("DMG 安装包中未找到 .app 应用程序")
}

fn verify_staged_app_bundle(src_app: &Path, want_version: &str) -> Result<()> {
    if !src_app.join("Contents/Info.plist").is_file() {
        bail!("安装包缺少 Contents/Info.plist");
    }
    if !src_app.join("Contents/MacOS/NyaRemoteControl").is_file() {
        bail!("安装包缺少主程序 Contents/MacOS/NyaRemoteControl");
    }
    let cli = src_app.join("Contents/Helpers/nya-server");
    if !cli.is_file() {
        bail!("安装包缺少 Contents/Helpers/nya-server");
    }
    let out = Command::new(&cli)
        .arg("--version")
        .stdin(Stdio::null())
        .output()
        .with_context(|| format!("运行 {} --version 失败", cli.display()))?;
    if !out.status.success() {
        bail!("新版本组件无法启动（退出码 {:?}）", out.status.code());
    }
    let text = String::from_utf8_lossy(&out.stdout);
    // `clap` outputs `nya-server <version>`
    let got = text
        .split_whitespace()
        .nth(1)
        .unwrap_or_else(|| text.trim())
        .trim_start_matches('v');
    let want = want_version.trim().trim_start_matches('v');
    if got != want {
        bail!("安装包内的程序版本 ({got}) 与目标版本 ({want}) 不一致");
    }
    Ok(())
}

fn ditto_copy(src: &Path, dst: &Path) -> Result<()> {
    let _ = fs::remove_dir_all(dst);
    let out = Command::new("/usr/bin/ditto")
        .arg(src)
        .arg(dst)
        .stdin(Stdio::null())
        .output()
        .with_context(|| format!("运行 ditto {} -> {}", src.display(), dst.display()))?;
    if !out.status.success() {
        bail!(
            "复制应用包失败：{}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(())
}

fn clear_quarantine(app: &Path) {
    let _ = Command::new("/usr/bin/xattr")
        .args(["-dr", "com.apple.quarantine"])
        .arg(app)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

/// Swap a pre-staged `staged_app` (`.NyaRemoteControl.app.new` in the same parent directory)
/// into `dst_app` atomically via `rename`.
fn atomic_swap_staged_bundle(staged_app: &Path, dst_app: &Path) -> Result<()> {
    let parent = dst_app
        .parent()
        .ok_or_else(|| anyhow!("目标路径没有父目录：{}", dst_app.display()))?;
    let base = dst_app
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| anyhow!("无效的 .app 名称"))?;
    let prev = parent.join(format!(".{base}.old"));
    let _ = fs::remove_dir_all(&prev);

    let had_dst = dst_app.exists();
    if had_dst {
        fs::rename(dst_app, &prev).with_context(|| format!("移开旧版本 {} 失败", dst_app.display()))?;
        // If the user manually reopened the old app (e.g. via Dock) while we were backing up or
        // copying, stop it now that dst_app has been moved aside so it cannot hold the
        // single-instance lock or linger alongside the relaunched new version.
        let _ = terminate_processes_under(dst_app);
        let _ = terminate_processes_under(&prev);
    }
    if let Err(e) = fs::rename(staged_app, dst_app) {
        if had_dst {
            let _ = fs::rename(&prev, dst_app);
        }
        let _ = fs::remove_dir_all(staged_app);
        return Err(e).with_context(|| format!("替换新版本 {} 失败", dst_app.display()));
    }
    let _ = fs::remove_dir_all(&prev);
    Ok(())
}

fn replace_app_bundle_from(src_app: &Path, dst_app: &Path) -> Result<()> {
    let parent = dst_app
        .parent()
        .ok_or_else(|| anyhow!("目标路径没有父目录：{}", dst_app.display()))?;
    let base = dst_app
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| anyhow!("无效的 .app 名称"))?;
    let staged = parent.join(format!(".{base}.new"));
    let _ = fs::remove_dir_all(&staged);
    ditto_copy(src_app, &staged)?;
    clear_quarantine(&staged);
    atomic_swap_staged_bundle(&staged, dst_app)
}

fn wait_pid_exit(pid: u32, timeout: Duration) -> bool {
    if pid == 0 {
        return true;
    }
    let deadline = Instant::now() + timeout;
    loop {
        let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
        if rc != 0 {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::ESRCH) {
                return true;
            }
        }
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn terminate_processes_under(bundle: &Path) -> usize {
    let prefix = format!("{}/", bundle.to_string_lossy().trim_end_matches('/'));
    let Ok(out) = Command::new("/bin/ps")
        .args(["-axo", "pid=,comm="])
        .stdin(Stdio::null())
        .output()
    else {
        return 0;
    };
    let me = std::process::id();
    let mut victims = Vec::new();
    for raw in String::from_utf8_lossy(&out.stdout).lines() {
        let line = raw.trim();
        let Some((pid_s, comm)) = line.split_once(char::is_whitespace) else {
            continue;
        };
        let Ok(pid) = pid_s.trim().parse::<u32>() else {
            continue;
        };
        if pid <= 1 || pid == me {
            continue;
        }
        if comm.trim().starts_with(&prefix) {
            if unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM) } == 0 {
                victims.push(pid);
            }
        }
    }
    if victims.is_empty() {
        return 0;
    }
    let deadline = Instant::now() + Duration::from_secs(8);
    for pid in &victims {
        let rem = deadline.saturating_duration_since(Instant::now());
        if !wait_pid_exit(*pid, rem) {
            unsafe {
                let _ = libc::kill(*pid as libc::pid_t, libc::SIGKILL);
            }
            let _ = wait_pid_exit(*pid, Duration::from_secs(2));
        }
    }
    victims.len()
}

fn reinstall_and_verify_service(app_bundle: &Path, expected_version: &str, timeout: Duration) -> Result<()> {
    let cli = app_bundle.join("Contents/Helpers/nya-server");
    let helpers = app_bundle.join("Contents/Helpers");
    let out = Command::new(&cli)
        .args(["install", "--helpers-dir"])
        .arg(&helpers)
        .stdin(Stdio::null())
        .output()
        .with_context(|| format!("运行 {} install 失败", cli.display()))?;
    if !out.status.success() {
        bail!(
            "重新安装后台服务失败：{}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }

    let want = expected_version.trim().trim_start_matches('v');
    let deadline = Instant::now() + timeout;
    loop {
        let last_err = match send_control_cmd("status_public", json!({})) {
            Ok(val) => {
                let ver = val
                    .get("server_version")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim_start_matches('v');
                if ver == want {
                    return Ok(());
                }
                format!("服务当前版本为 {ver}（期望 {want}）")
            }
            Err(e) => format!("{e:#}"),
        };
        if Instant::now() >= deadline {
            bail!("{} 秒内未等到新版本 {want} 的后台服务就绪（{last_err}）", timeout.as_secs());
        }
        std::thread::sleep(Duration::from_millis(800));
    }
}

fn refresh_launch_services(app_bundle: &Path) {
    let lsreg = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister";
    if Path::new(lsreg).is_file() {
        let _ = Command::new(lsreg)
            .arg("-f")
            .arg(app_bundle)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

/// Drop POSIX root privileges to `uid` (used inside `launchctl asuser <uid> nya-server open-bundle …`)
/// and open `app_bundle` cleanly as the logged-in user.
pub fn open_bundle_as_user(uid: u32, app_bundle: &Path) -> Result<()> {
    if is_root() && uid > 0 {
        unsafe {
            let pw = libc::getpwuid(uid as libc::uid_t);
            if !pw.is_null() {
                let gid = (*pw).pw_gid;
                let name_ptr = (*pw).pw_name;
                let dir_ptr = (*pw).pw_dir;
                let _ = libc::initgroups(name_ptr, gid as libc::c_int);
                if libc::setgid(gid) != 0 {
                    bail!("setgid({gid}) 失败：{}", std::io::Error::last_os_error());
                }
                if libc::setuid(uid as libc::uid_t) != 0 {
                    bail!("setuid({uid}) 失败：{}", std::io::Error::last_os_error());
                }
                if !name_ptr.is_null() {
                    if let Ok(u_str) = std::ffi::CStr::from_ptr(name_ptr).to_str() {
                        std::env::set_var("USER", u_str);
                        std::env::set_var("LOGNAME", u_str);
                    }
                }
                if !dir_ptr.is_null() {
                    if let Ok(h_str) = std::ffi::CStr::from_ptr(dir_ptr).to_str() {
                        std::env::set_var("HOME", h_str);
                    }
                }
            } else if libc::setuid(uid as libc::uid_t) != 0 {
                bail!("setuid({uid}) 失败：{}", std::io::Error::last_os_error());
            }
        }
    }
    let out = Command::new("/usr/bin/open")
        .arg("-n")
        .arg(app_bundle)
        .stdin(Stdio::null())
        .output()
        .with_context(|| format!("运行 /usr/bin/open {} 失败", app_bundle.display()))?;
    if !out.status.success() {
        bail!(
            "/usr/bin/open 失败：{}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(())
}

fn relaunch_app_bundle(app_bundle: &Path, preferred_uid: Option<u32>, log: &mut UpdateLogger) {
    refresh_launch_services(app_bundle);
    let uid = preferred_uid.or_else(console_user_uid);
    if is_root() {
        if let Some(u) = uid.filter(|&u| u > 0) {
            // 1. Best path: switch Mach bootstrap + audit session via `launchctl asuser <uid>`
            //    and drop POSIX UID/GID via `nya-server open-bundle`.
            let helper = app_bundle.join("Contents/Helpers/nya-server");
            if helper.is_file() {
                if let Ok(o) = Command::new("/bin/launchctl")
                    .args(["asuser", &u.to_string()])
                    .arg(&helper)
                    .args(["open-bundle", "--uid", &u.to_string(), "--app-bundle"])
                    .arg(app_bundle)
                    .stdin(Stdio::null())
                    .output()
                {
                    if o.status.success() {
                        log.line(format!(
                            "relaunched {} via launchctl asuser + open-bundle (uid {u})",
                            app_bundle.display()
                        ));
                        return;
                    }
                    log.line(format!(
                        "open-bundle note (falling back): {}",
                        String::from_utf8_lossy(&o.stderr).trim()
                    ));
                }
            }
            // 2. Fallback (e.g. if rolled back to an older bundle without `open-bundle`):
            if let Ok(o) = Command::new("/bin/launchctl")
                .args([
                    "asuser",
                    &u.to_string(),
                    "/usr/bin/sudo",
                    "-n",
                    "-u",
                    &format!("#{u}"),
                    "/usr/bin/open",
                    "-n",
                ])
                .arg(app_bundle)
                .stdin(Stdio::null())
                .output()
            {
                if o.status.success() {
                    log.line(format!(
                        "relaunched {} via launchctl asuser + sudo (uid {u})",
                        app_bundle.display()
                    ));
                    return;
                }
            }
            if let Ok(o) = Command::new("/bin/launchctl")
                .args(["asuser", &u.to_string(), "/usr/bin/open", "-n"])
                .arg(app_bundle)
                .stdin(Stdio::null())
                .output()
            {
                if o.status.success() {
                    log.line(format!("relaunched {} asuser {u}", app_bundle.display()));
                    return;
                }
            }
        }
    }
    match Command::new("/usr/bin/open")
        .arg("-n")
        .arg(app_bundle)
        .stdin(Stdio::null())
        .output()
    {
        Ok(o) if o.status.success() => log.line(format!("relaunched {}", app_bundle.display())),
        Ok(o) => log.line(format!(
            "relaunch failed: {}",
            String::from_utf8_lossy(&o.stderr).trim()
        )),
        Err(e) => log.line(format!("relaunch spawn error: {e}")),
    }
}

/// Entry point of `nya-updater apply-update …`.
pub fn apply_update(opts: ApplyOptions) -> Result<()> {
    let _ = fs::create_dir_all(&opts.work_dir);
    let lock_path = opts
        .lock_file
        .clone()
        .unwrap_or_else(|| default_update_lock_path(&opts.work_dir));
    let lock_guard = UpdateLockGuard::acquire(lock_path);
    let mut log = UpdateLogger::open(&opts.work_dir);
    log.line(format!(
        "apply-update {} -> {}: installer={}, target={}, service={}, wait_pid={:?}, relaunch_gui={}",
        opts.from,
        opts.to,
        opts.installer.display(),
        opts.app_bundle.display(),
        opts.service,
        opts.wait_pid,
        opts.relaunch_gui
    ));

    if let Some(pid) = opts.wait_pid {
        write_status_file(
            opts.status_file.as_deref(),
            &opts.from,
            &opts.to,
            18,
            "正在等待旧版本退出…",
            false,
            true,
        );
        if !wait_pid_exit(pid, Duration::from_secs(30)) {
            log.line(format!("pid {pid} did not exit within 30s; proceeding to terminate bundle processes"));
        }
    } else {
        // Give the running daemon/CLI time to flush its control socket response.
        std::thread::sleep(Duration::from_millis(1200));
    }

    let manage_service = opts.service && is_root() && service_plist_installed();
    let backup_app = opts.work_dir.join("backup.app");
    let mut outcome = Outcome {
        from: opts.from.clone(),
        to: opts.to.clone(),
        unix: unix_now(),
        ..Default::default()
    };

    let res = (|| -> Result<()> {
        if opts.app_bundle.extension().and_then(|e| e.to_str()) != Some("app")
            || !opts.app_bundle.join("Contents/Info.plist").is_file()
        {
            bail!("目标路径不是有效的 .app 应用包：{}", opts.app_bundle.display());
        }
        let parent = opts
            .app_bundle
            .parent()
            .ok_or_else(|| anyhow!("目标 .app 缺少父目录"))?;
        let base = opts
            .app_bundle
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| anyhow!("目标 .app 名称无效"))?;

        // 1. Mount DMG (or accept a directory containing a `.app` in tests) and validate the new bundle.
        write_status_file(
            opts.status_file.as_deref(),
            &opts.from,
            &opts.to,
            28,
            "正在挂载并校验安装包…",
            false,
            true,
        );
        let (_guard, src_app) = if opts.installer.is_dir() {
            (None, find_app_in_dir(&opts.installer, Some(base))?)
        } else {
            let g = mount_dmg_readonly(&opts.installer, &opts.work_dir)?;
            let app = find_app_in_dir(&g.mount_point, Some(base))?;
            (Some(g), app)
        };
        verify_staged_app_bundle(&src_app, &opts.to)?;
        log.line(format!("verified new bundle inside DMG: {}", src_app.display()));

        // 2. Back up current `.app` and pre-stage `.<App>.app.new` BEFORE stopping live services.
        write_status_file(
            opts.status_file.as_deref(),
            &opts.from,
            &opts.to,
            42,
            "正在备份当前版本…",
            false,
            true,
        );
        ditto_copy(&opts.app_bundle, &backup_app).context("备份旧版本应用")?;
        log.line("backed up current .app bundle");

        write_status_file(
            opts.status_file.as_deref(),
            &opts.from,
            &opts.to,
            56,
            "正在准备新版本应用…",
            false,
            true,
        );
        let staged_new = parent.join(format!(".{base}.new"));
        ditto_copy(&src_app, &staged_new).context("写入暂存新版本应用")?;
        clear_quarantine(&staged_new);
        log.line("pre-staged new .app bundle and cleared quarantine xattr");

        // 3. Stop service (if root & installed) and any remaining processes inside the old `.app`.
        write_status_file(
            opts.status_file.as_deref(),
            &opts.from,
            &opts.to,
            70,
            if manage_service {
                "正在停止后台服务并替换应用…"
            } else {
                "正在替换应用程序…"
            },
            false,
            true,
        );
        if manage_service {
            let _ = control_service(false, true);
            log.line("stopped LaunchDaemon & LaunchAgent");
        }
        let killed = terminate_processes_under(&opts.app_bundle);
        if killed > 0 {
            log.line(format!("terminated {killed} process(es) running under target bundle"));
        }

        // 4. Atomic swap `.<App>.app.new` -> `<App>.app`.
        atomic_swap_staged_bundle(&staged_new, &opts.app_bundle)?;
        log.line("atomically swapped .app bundle");

        // 5. Re-register & verify LaunchDaemon + LaunchAgent if service was installed.
        if manage_service {
            write_status_file(
                opts.status_file.as_deref(),
                &opts.from,
                &opts.to,
                84,
                "正在重启后台被控服务…",
                false,
                true,
            );
            reinstall_and_verify_service(&opts.app_bundle, &opts.to, Duration::from_secs(45))?;
            log.line("new LaunchDaemon answered health check with target version");
        }
        Ok(())
    })();

    match res {
        Ok(()) => {
            outcome.ok = true;
            outcome.message = format!("已静默更新到 {}", opts.to);
            log.line("update succeeded");
            let _ = fs::remove_dir_all(&backup_app);
            if opts.installer.is_file() {
                let _ = fs::remove_file(&opts.installer);
            }
        }
        Err(e) => {
            log.line(format!("update failed: {e:#}; rolling back"));
            outcome.message = format!("更新到 {} 失败：{e:#}", opts.to);
            if backup_app.join("Contents/Info.plist").is_file() {
                let rb = (|| -> Result<()> {
                    if manage_service {
                        let _ = control_service(false, true);
                    }
                    let _ = terminate_processes_under(&opts.app_bundle);
                    replace_app_bundle_from(&backup_app, &opts.app_bundle)?;
                    if manage_service {
                        reinstall_and_verify_service(
                            &opts.app_bundle,
                            &opts.from,
                            Duration::from_secs(30),
                        )?;
                    }
                    Ok(())
                })();
                match rb {
                    Ok(()) => {
                        outcome.rolled_back = true;
                        outcome.message.push_str(&format!("；已自动恢复到 {}", opts.from));
                        log.line("rollback succeeded");
                    }
                    Err(rb_err) => {
                        outcome
                            .message
                            .push_str(&format!("；恢复旧版本也失败：{rb_err:#}"));
                        log.line(format!("rollback failed: {rb_err:#}"));
                        if manage_service {
                            let _ = control_service(true, false);
                        }
                    }
                }
            } else if manage_service {
                let _ = control_service(true, false);
            }
        }
    }

    if is_root() {
        let _ = fs::create_dir_all(system_update_dir());
        if let Ok(text) = serde_json::to_string_pretty(&outcome) {
            let _ = fs::write(Outcome::system_path(), text);
        }
    }

    // Release the update lock BEFORE relaunching the new (or restored) GUI so it does not
    // exit immediately on startup thinking an update is still in progress.
    drop(lock_guard);

    if opts.relaunch_gui {
        write_status_file(
            opts.status_file.as_deref(),
            &opts.from,
            &opts.to,
            95,
            if outcome.ok {
                "正在重新打开 NyaRemoteControl…"
            } else {
                "正在恢复并重新打开旧版本…"
            },
            false,
            outcome.ok,
        );
        relaunch_app_bundle(&opts.app_bundle, opts.relaunch_uid, &mut log);
    }

    write_status_file(
        opts.status_file.as_deref(),
        &opts.from,
        &opts.to,
        100,
        &outcome.message,
        true,
        outcome.ok,
    );

    // Best-effort remove our one-shot updater plist and copied updater binary before exiting.
    let _ = fs::remove_file(opts.work_dir.join(format!("{UPDATER_LABEL}.plist")));
    if let Ok(me) = std::env::current_exe() {
        if me
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.starts_with("nya-updater"))
        {
            let _ = fs::remove_file(me);
        }
    }

    if outcome.ok {
        Ok(())
    } else {
        bail!("{}", outcome.message)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semver_ordering() {
        assert!(is_newer("0.3.6", "0.3.5"));
        assert!(is_newer("v0.10.0", "0.9.9"));
        assert!(is_newer("1.0.0", "1.0.0-beta.2"));
        assert!(is_newer("1.0.0-beta.10", "1.0.0-beta.2"));
        assert!(is_newer("1.0.0-rc.1", "1.0.0-beta.9"));
        assert!(!is_newer("0.3.5", "0.3.5"));
        assert!(!is_newer("0.3.5", "0.3.5+git123"));
        assert!(!is_newer("0.3.4", "0.3.5"));
        assert!(!is_newer("invalid", "0.3.5"));
    }

    #[test]
    fn parses_release_assets_for_arm64_and_x86_64() {
        let repo = "NyaToriStudio/NyaRemoteControl-macos";
        let json = br#"{
            "tag_name": "v0.3.6",
            "body": "- macOS silent update",
            "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v0.3.6",
            "draft": false,
            "prerelease": false,
            "assets": [
                {
                    "name": "NyaRemoteControl_0.3.6_macos-arm64.dmg",
                    "browser_download_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/download/v0.3.6/NyaRemoteControl_0.3.6_macos-arm64.dmg",
                    "size": 12345
                },
                {
                    "name": "NyaRemoteControl_0.3.6_macos-arm64.dmg.sha256",
                    "browser_download_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/download/v0.3.6/NyaRemoteControl_0.3.6_macos-arm64.dmg.sha256",
                    "size": 106
                },
                {
                    "name": "NyaRemoteControl_0.3.6_macos-x86_64.dmg",
                    "browser_download_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/download/v0.3.6/NyaRemoteControl_0.3.6_macos-x86_64.dmg",
                    "size": 23456
                },
                {
                    "name": "SHA256SUMS",
                    "browser_download_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/download/v0.3.6/SHA256SUMS",
                    "size": 250
                }
            ]
        }"#;

        let arm = parse_release_for_arch(json, repo, "aarch64").unwrap();
        assert_eq!(arm.version, "0.3.6");
        assert_eq!(arm.installer.name, "NyaRemoteControl_0.3.6_macos-arm64.dmg");
        assert_eq!(
            arm.sha256.name,
            "NyaRemoteControl_0.3.6_macos-arm64.dmg.sha256"
        );

        let x64 = parse_release_for_arch(json, repo, "x86_64").unwrap();
        assert_eq!(x64.installer.name, "NyaRemoteControl_0.3.6_macos-x86_64.dmg");
        assert_eq!(x64.sha256.name, "SHA256SUMS");

        // Reject untrusted download host
        let evil = br#"{
            "tag_name": "v0.3.6",
            "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v0.3.6",
            "assets": [
                {"name": "NyaRemoteControl_0.3.6_macos-arm64.dmg", "browser_download_url": "https://evil.example.com/a_macos-arm64.dmg", "size": 1},
                {"name": "NyaRemoteControl_0.3.6_macos-arm64.dmg.sha256", "browser_download_url": "https://evil.example.com/a.sha256", "size": 1}
            ]
        }"#;
        assert!(parse_release_for_arch(evil, repo, "aarch64").is_err());
    }

    #[test]
    fn parses_single_and_multi_line_sha256_formats() {
        let h1 = "ab".repeat(32);
        let h2 = "cd".repeat(32);
        assert_eq!(
            parse_expected_sha256(
                &format!("{h1}  NyaRemoteControl_0.3.6_macos-arm64.dmg\n"),
                "NyaRemoteControl_0.3.6_macos-arm64.dmg"
            ),
            Some(h1.clone())
        );
        assert_eq!(
            parse_expected_sha256(&h1.to_uppercase(), "NyaRemoteControl_0.3.6_macos-arm64.dmg"),
            Some(h1.clone())
        );
        let sums = format!(
            "{h1}  NyaRemoteControl_0.3.6_macos-x86_64.dmg\n{h2} *NyaRemoteControl_0.3.6_macos-arm64.dmg\n"
        );
        assert_eq!(
            parse_expected_sha256(&sums, "NyaRemoteControl_0.3.6_macos-arm64.dmg"),
            Some(h2)
        );
        assert_eq!(parse_expected_sha256(&sums, "missing.dmg"), None);
    }

    #[test]
    fn locates_outer_app_bundle_from_main_and_helpers() {
        let tmp = std::env::temp_dir().join(format!("nya-bundle-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let app = tmp.join("NyaRemoteControl.app");
        let nested = app.join("Contents/Helpers/NyaHostAgent.app/Contents/MacOS");
        fs::create_dir_all(&nested).unwrap();
        fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
        fs::write(app.join("Contents/Info.plist"), b"plist").unwrap();
        fs::write(
            app.join("Contents/Helpers/NyaHostAgent.app/Contents/Info.plist"),
            b"plist",
        )
        .unwrap();

        assert_eq!(
            find_enclosing_app_bundle(&app.join("Contents/MacOS/NyaRemoteControl")),
            Some(app.clone())
        );
        assert_eq!(
            find_enclosing_app_bundle(&app.join("Contents/Helpers/nya-server")),
            Some(app.clone())
        );
        assert_eq!(
            find_enclosing_app_bundle(&nested.join("nya-host-agent")),
            Some(app.clone())
        );
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn dmg_silent_replace_and_rollback_on_bad_version() {
        let tmp = std::env::temp_dir().join(format!("nya-dmg-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let install_root = tmp.join("Applications");
        let work_dir = tmp.join("work");
        let dmg_stage = tmp.join("dmg_stage");
        fs::create_dir_all(&install_root).unwrap();
        fs::create_dir_all(&work_dir).unwrap();
        fs::create_dir_all(&dmg_stage).unwrap();

        let make_fake_app = |dir: &Path, ver: &str| -> PathBuf {
            let app = dir.join("NyaRemoteControl.app");
            fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
            fs::create_dir_all(app.join("Contents/Helpers")).unwrap();
            fs::write(app.join("Contents/Info.plist"), format!("version={ver}")).unwrap();
            fs::write(
                app.join("Contents/MacOS/NyaRemoteControl"),
                format!("#!/bin/sh\necho app {ver}\n"),
            )
            .unwrap();
            let cli = app.join("Contents/Helpers/nya-server");
            fs::write(&cli, format!("#!/bin/sh\necho \"nya-server {ver}\"\n")).unwrap();
            fs::set_permissions(&cli, fs::Permissions::from_mode(0o755)).unwrap();
            app
        };

        // Installed v0.3.5
        let target_app = make_fake_app(&install_root, "0.3.5");
        // Build a real macOS UDZO DMG containing v0.3.6
        let _staged_app = make_fake_app(&dmg_stage, "0.3.6");
        let dmg_path = tmp.join("NyaRemoteControl_0.3.6_macos-arm64.dmg");
        let st = Command::new("/usr/bin/hdiutil")
            .args(["create", "-volname", "NyaRemoteControlTest", "-srcfolder"])
            .arg(&dmg_stage)
            .args(["-ov", "-format", "UDZO"])
            .arg(&dmg_path)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(st.success(), "hdiutil create failed");

        // 1. Apply with mismatched target version ("0.9.9") -> fails before touching v0.3.5
        let err = apply_update(ApplyOptions {
            installer: dmg_path.clone(),
            app_bundle: target_app.clone(),
            work_dir: work_dir.clone(),
            from: "0.3.5".into(),
            to: "0.9.9".into(),
            service: false,
            wait_pid: None,
            relaunch_gui: false,
            relaunch_uid: None,
            status_file: None,
            lock_file: None,
        });
        assert!(err.is_err());
        assert_eq!(
            fs::read_to_string(target_app.join("Contents/Info.plist")).unwrap(),
            "version=0.3.5"
        );

        // 2. Apply with matching target version ("0.3.6") -> mounts DMG silently and atomically replaces bundle
        apply_update(ApplyOptions {
            installer: dmg_path.clone(),
            app_bundle: target_app.clone(),
            work_dir: work_dir.clone(),
            from: "0.3.5".into(),
            to: "0.3.6".into(),
            service: false,
            wait_pid: None,
            relaunch_gui: false,
            relaunch_uid: None,
            status_file: None,
            lock_file: None,
        })
        .unwrap();
        assert_eq!(
            fs::read_to_string(target_app.join("Contents/Info.plist")).unwrap(),
            "version=0.3.6"
        );
        assert!(!dmg_path.exists(), "installer DMG cleaned up after successful apply");

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn launchd_updater_waits_for_pid_and_survives_caller_exit() {
        let tmp = std::env::temp_dir().join(format!("nya-launchd-upd-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();

        let app = tmp.join("NyaRemoteControl.app");
        fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
        fs::create_dir_all(app.join("Contents/Helpers")).unwrap();
        fs::write(app.join("Contents/Info.plist"), b"old").unwrap();

        let marker = tmp.join("launchd_ran.txt");
        let fake_cli = app.join("Contents/Helpers/nya-server");
        // Fake updater script verifying it runs under launchd (PPID=1), waits for dummy GUI pid to exit, and writes marker.
        let script = format!(
            "#!/bin/sh\n\
             while [ $# -gt 0 ]; do\n\
               if [ \"$1\" = \"--wait-pid\" ]; then shift; WP=\"$1\"; fi\n\
               shift\n\
             done\n\
             if [ -n \"$WP\" ]; then\n\
               while kill -0 \"$WP\" 2>/dev/null; do sleep 0.05; done\n\
             fi\n\
             echo \"ppid=$PPID waited=$WP\" > '{}'\n",
            marker.display()
        );
        fs::write(&fake_cli, script).unwrap();
        fs::set_permissions(&fake_cli, fs::Permissions::from_mode(0o755)).unwrap();

        // Spawn a short-lived dummy "GUI" process that exits after 300ms
        let mut dummy_gui = Command::new("/bin/sleep").arg("0.3").spawn().unwrap();
        let gui_pid = dummy_gui.id();

        let work_dir = tmp.join("work");
        launch_detached_updater(&LaunchOptions {
            installer: tmp.join("dummy.dmg"),
            app_bundle: app.clone(),
            work_dir: work_dir.clone(),
            from: "0.3.8".into(),
            to: "0.3.9".into(),
            service: false,
            wait_pid: Some(gui_pid),
            relaunch_gui: false,
            relaunch_uid: None,
            status_file: None,
            lock_file: None,
        })
        .unwrap();

        let _ = dummy_gui.wait();

        // Wait up to 3s for the independent launchd job to finish writing marker
        let deadline = Instant::now() + Duration::from_secs(3);
        while !marker.exists() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(50));
        }
        let content = fs::read_to_string(&marker).expect("launchd updater job did not write marker");
        assert!(
            content.contains(&format!("waited={gui_pid}")),
            "unexpected marker content: {content}"
        );

        let uid = unsafe { libc::geteuid() };
        let _ = Command::new("/bin/launchctl")
            .args(["bootout", &format!("gui/{uid}/{UPDATER_LABEL}")])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn detects_active_pending_and_stale_update_locks() {
        let tmp = std::env::temp_dir().join(format!("nya-lock-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let lock = tmp.join("updating.lock");

        assert!(!lock_is_active(&lock));

        // Fresh "pending" marker (launchd bootstrap gap) -> active.
        write_update_lock(&lock, "pending");
        assert!(lock_is_active(&lock));

        // Live PID via RAII guard -> active while held, cleaned up on drop.
        {
            let _guard = UpdateLockGuard::acquire(lock.clone());
            assert!(lock_is_active(&lock));
        }
        assert!(!lock.exists());
        assert!(!lock_is_active(&lock));

        // Invalid or dead PID -> not active.
        write_update_lock(&lock, "not-a-pid");
        assert!(!lock_is_active(&lock));
        write_update_lock(&lock, "99999999");
        assert!(!lock_is_active(&lock));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn apply_update_holds_lock_during_install_and_clears_before_exit() {
        let tmp = std::env::temp_dir().join(format!("nya-lock-apply-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let install_root = tmp.join("Applications");
        let work_dir = tmp.join("work");
        let src_dir = tmp.join("src_dir");
        fs::create_dir_all(&install_root).unwrap();
        fs::create_dir_all(&work_dir).unwrap();
        fs::create_dir_all(&src_dir).unwrap();

        let lock_file = work_dir.join("updating.lock");
        let saw_lock = tmp.join("saw_lock.txt");

        let make_app = |dir: &Path, ver: &str, check_lock: bool| -> PathBuf {
            let app = dir.join("NyaRemoteControl.app");
            fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
            fs::create_dir_all(app.join("Contents/Helpers")).unwrap();
            fs::write(app.join("Contents/Info.plist"), format!("version={ver}")).unwrap();
            fs::write(
                app.join("Contents/MacOS/NyaRemoteControl"),
                format!("#!/bin/sh\necho app {ver}\n"),
            )
            .unwrap();
            let cli = app.join("Contents/Helpers/nya-server");
            let script = if check_lock {
                format!(
                    "#!/bin/sh\n\
                     if [ -f '{lock}' ]; then\n\
                       PID=$(cat '{lock}')\n\
                       if kill -0 \"$PID\" 2>/dev/null; then echo \"active:$PID\" > '{marker}'; fi\n\
                     fi\n\
                     echo \"nya-server {ver}\"\n",
                    lock = lock_file.display(),
                    marker = saw_lock.display(),
                    ver = ver
                )
            } else {
                format!("#!/bin/sh\necho \"nya-server {ver}\"\n")
            };
            fs::write(&cli, script).unwrap();
            fs::set_permissions(&cli, fs::Permissions::from_mode(0o755)).unwrap();
            app
        };

        let target_app = make_app(&install_root, "0.3.19", false);
        let _new_app = make_app(&src_dir, "0.3.20", true);

        apply_update(ApplyOptions {
            installer: src_dir.clone(),
            app_bundle: target_app.clone(),
            work_dir: work_dir.clone(),
            from: "0.3.19".into(),
            to: "0.3.20".into(),
            service: false,
            wait_pid: None,
            relaunch_gui: false,
            relaunch_uid: None,
            status_file: None,
            lock_file: Some(lock_file.clone()),
        })
        .unwrap();

        let observed = fs::read_to_string(&saw_lock).expect("lock should have been active during apply_update");
        assert!(
            observed.starts_with(&format!("active:{}", std::process::id())),
            "unexpected observed lock state: {observed}"
        );
        assert!(
            !lock_file.exists(),
            "update lock must be removed before relaunch / exit"
        );
        assert_eq!(
            fs::read_to_string(target_app.join("Contents/Info.plist")).unwrap(),
            "version=0.3.20"
        );

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn update_channel_defaults_and_beta_selection() {
        assert_eq!(UpdateChannel::default_for_version("0.3.21"), UpdateChannel::Stable);
        assert_eq!(UpdateChannel::default_for_version("0.3.21-beta.1"), UpdateChannel::Beta);
        assert_eq!(UpdateChannel::resolve(None, "0.3.21"), UpdateChannel::Stable);
        assert_eq!(UpdateChannel::resolve(None, "0.3.21-rc.1"), UpdateChannel::Beta);
        assert_eq!(UpdateChannel::resolve(Some("stable"), "0.3.21-beta.1"), UpdateChannel::Stable);
        assert_eq!(UpdateChannel::resolve(Some("BETA"), "0.3.21"), UpdateChannel::Beta);
        assert_eq!(UpdateChannel::parse("nightly"), None);

        let repo = "NyaToriStudio/NyaRemoteControl-macos";
        let dl = format!("https://github.com/{repo}/releases/download");
        let list = serde_json::json!([
            {
                "tag_name": "v9.0.0-beta.1",
                "body": "draft",
                "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v9.0.0-beta.1",
                "draft": true,
                "prerelease": true,
                "assets": [
                    { "name": "NyaRemoteControl_9.0.0-beta.1_macos-arm64.dmg", "browser_download_url": format!("{dl}/v9.0.0-beta.1/NyaRemoteControl_9.0.0-beta.1_macos-arm64.dmg"), "size": 10 },
                    { "name": "NyaRemoteControl_9.0.0-beta.1_macos-arm64.dmg.sha256", "browser_download_url": format!("{dl}/v9.0.0-beta.1/NyaRemoteControl_9.0.0-beta.1_macos-arm64.dmg.sha256"), "size": 10 }
                ]
            },
            {
                "tag_name": "v0.4.0-beta.2",
                "body": "beta 2",
                "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v0.4.0-beta.2",
                "draft": false,
                "prerelease": true,
                "assets": [
                    { "name": "NyaRemoteControl_0.4.0-beta.2_macos-arm64.dmg", "browser_download_url": format!("{dl}/v0.4.0-beta.2/NyaRemoteControl_0.4.0-beta.2_macos-arm64.dmg"), "size": 10 },
                    { "name": "NyaRemoteControl_0.4.0-beta.2_macos-arm64.dmg.sha256", "browser_download_url": format!("{dl}/v0.4.0-beta.2/NyaRemoteControl_0.4.0-beta.2_macos-arm64.dmg.sha256"), "size": 10 }
                ]
            },
            {
                "tag_name": "v0.4.0-beta.10",
                "body": "beta 10",
                "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v0.4.0-beta.10",
                "draft": false,
                "prerelease": true,
                "assets": [
                    { "name": "NyaRemoteControl_0.4.0-beta.10_macos-arm64.dmg", "browser_download_url": format!("{dl}/v0.4.0-beta.10/NyaRemoteControl_0.4.0-beta.10_macos-arm64.dmg"), "size": 20 },
                    { "name": "NyaRemoteControl_0.4.0-beta.10_macos-arm64.dmg.sha256", "browser_download_url": format!("{dl}/v0.4.0-beta.10/NyaRemoteControl_0.4.0-beta.10_macos-arm64.dmg.sha256"), "size": 20 }
                ]
            },
            {
                "tag_name": "v0.5.0-beta.1",
                "body": "x86_64 only",
                "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v0.5.0-beta.1",
                "draft": false,
                "prerelease": true,
                "assets": [
                    { "name": "NyaRemoteControl_0.5.0-beta.1_macos-x86_64.dmg", "browser_download_url": format!("{dl}/v0.5.0-beta.1/NyaRemoteControl_0.5.0-beta.1_macos-x86_64.dmg"), "size": 20 },
                    { "name": "NyaRemoteControl_0.5.0-beta.1_macos-x86_64.dmg.sha256", "browser_download_url": format!("{dl}/v0.5.0-beta.1/NyaRemoteControl_0.5.0-beta.1_macos-x86_64.dmg.sha256"), "size": 20 }
                ]
            },
            {
                "tag_name": "v0.3.21",
                "body": "stable",
                "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v0.3.21",
                "draft": false,
                "prerelease": false,
                "assets": [
                    { "name": "NyaRemoteControl_0.3.21_macos-arm64.dmg", "browser_download_url": format!("{dl}/v0.3.21/NyaRemoteControl_0.3.21_macos-arm64.dmg"), "size": 30 },
                    { "name": "NyaRemoteControl_0.3.21_macos-arm64.dmg.sha256", "browser_download_url": format!("{dl}/v0.3.21/NyaRemoteControl_0.3.21_macos-arm64.dmg.sha256"), "size": 30 }
                ]
            }
        ])
        .to_string();

        let arm = parse_latest_for_beta_and_arch(list.as_bytes(), repo, "aarch64").unwrap();
        assert_eq!(arm.version, "0.4.0-beta.10");

        let x64 = parse_latest_for_beta_and_arch(list.as_bytes(), repo, "x86_64").unwrap();
        assert_eq!(x64.version, "0.5.0-beta.1");

        // Stable rejects prerelease tag even if prerelease flag is false.
        let pre_tag = serde_json::json!({
            "tag_name": "v0.4.0-beta.1",
            "html_url": "https://github.com/NyaToriStudio/NyaRemoteControl-macos/releases/tag/v0.4.0-beta.1",
            "draft": false,
            "prerelease": false,
            "assets": [
                { "name": "NyaRemoteControl_0.4.0-beta.1_macos-arm64.dmg", "browser_download_url": format!("{dl}/v0.4.0-beta.1/NyaRemoteControl_0.4.0-beta.1_macos-arm64.dmg"), "size": 10 },
                { "name": "NyaRemoteControl_0.4.0-beta.1_macos-arm64.dmg.sha256", "browser_download_url": format!("{dl}/v0.4.0-beta.1/NyaRemoteControl_0.4.0-beta.1_macos-arm64.dmg.sha256"), "size": 10 }
            ]
        })
        .to_string();
        assert!(parse_release_for_arch(pre_tag.as_bytes(), repo, "aarch64").is_err());
    }
}
