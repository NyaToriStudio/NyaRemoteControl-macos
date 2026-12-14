//! Driverless shared folder mount for macOS (`FEATURE_FOLDER_MOUNT`):
//! serves the controlling client's `FsRequest`/`FsReply` (`stream_type::FS`)
//! as a local-only (`127.0.0.1:0`) WebDAV server (Class 1 + 2 locking for full
//! read-write macOS `mount_webdav` / Finder support).

use std::net::SocketAddr;
use std::sync::Arc;

use anyhow::Result;
use nya_proto::pb::{self, fs_request::Op, FsError};
use nya_transport::folders::{self, MAX_IO};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;

struct QuicFsBackend {
    conn: nya_transport::quinn::Connection,
}

trait BoxedFsBackend: Send + Sync + 'static {
    fn request(
        &self,
        req: pb::FsRequest,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<pb::FsReply>> + Send + '_>>;
}

impl BoxedFsBackend for QuicFsBackend {
    fn request(
        &self,
        req: pb::FsRequest,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<pb::FsReply>> + Send + '_>> {
        Box::pin(async move { folders::call(&self.conn, &req).await })
    }
}

pub struct RunningWebDav {
    pub addr: SocketAddr,
    pub url: String,
    shutdown_tx: watch::Sender<bool>,
}

impl RunningWebDav {
    pub fn stop(self) {
        let _ = self.shutdown_tx.send(true);
    }
}

/// Start a loopback-only (`127.0.0.1:0`) WebDAV bridge for `conn`.
pub async fn start_for_connection(conn: nya_transport::quinn::Connection) -> Result<RunningWebDav> {
    start_with_backend(Arc::new(QuicFsBackend { conn })).await
}

async fn start_with_backend(backend: Arc<dyn BoxedFsBackend>) -> Result<RunningWebDav> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let url = format!("http://{addr}/");
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);

    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = shutdown_rx.changed() => break,
                res = listener.accept() => {
                    let Ok((stream, _)) = res else { break };
                    let b = backend.clone();
                    tokio::spawn(async move {
                        let _ = handle_http_conn(stream, b).await;
                    });
                }
            }
        }
    });

    Ok(RunningWebDav {
        addr,
        url,
        shutdown_tx,
    })
}

async fn handle_http_conn(stream: TcpStream, backend: Arc<dyn BoxedFsBackend>) -> Result<()> {
    let (r, mut w) = stream.into_split();
    let mut reader = BufReader::new(r);

    loop {
        let mut req_line = String::new();
        if reader.read_line(&mut req_line).await? == 0 {
            break;
        }
        let req_line = req_line.trim_end_matches(['\r', '\n']);
        if req_line.is_empty() {
            continue;
        }
        let mut parts = req_line.split_whitespace();
        let method = parts.next().unwrap_or("").to_ascii_uppercase();
        let raw_target = parts.next().unwrap_or("/");

        let mut content_len: usize = 0;
        let mut depth = "infinity".to_owned();
        let mut destination = String::new();
        let mut overwrite = true;
        let mut range_hdr = String::new();
        let mut close_conn = false;

        loop {
            let mut hline = String::new();
            if reader.read_line(&mut hline).await? == 0 {
                return Ok(());
            }
            let trimmed = hline.trim_end_matches(['\r', '\n']);
            if trimmed.is_empty() {
                break;
            }
            if let Some((k, v)) = trimmed.split_once(':') {
                let k_low = k.trim().to_ascii_lowercase();
                let val = v.trim();
                match k_low.as_str() {
                    "content-length" => content_len = val.parse().unwrap_or(0),
                    "depth" => depth = val.to_ascii_lowercase(),
                    "destination" => destination = val.to_owned(),
                    "overwrite" => overwrite = !val.eq_ignore_ascii_case("F"),
                    "range" => range_hdr = val.to_owned(),
                    "connection" if val.eq_ignore_ascii_case("close") => close_conn = true,
                    _ => {}
                }
            }
        }

        let path = decode_url_path(raw_target);

        match method.as_str() {
            "OPTIONS" => {
                // Drain any body
                if content_len > 0 {
                    let mut skip = vec![0u8; content_len.min(65536)];
                    let _ = reader.read_exact(&mut skip).await;
                }
                write_response(
                    &mut w,
                    "200 OK",
                    &[
                        ("DAV", "1, 2"),
                        ("MS-Author-Via", "DAV"),
                        ("Allow", "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, MOVE, PROPFIND, PROPPATCH, LOCK, UNLOCK"),
                    ],
                    b"",
                )
                .await?;
            }
            "LOCK" => {
                drain_body(&mut reader, content_len).await?;
                let token = format!("opaquelocktoken:nyaremote-{}", nya_proto::now_us());
                let xml = format!(
                    r#"<?xml version="1.0" encoding="utf-8"?><D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock><D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope><D:depth>0</D:depth><D:timeout>Second-3600</D:timeout><D:locktoken><D:href>{token}</D:href></D:locktoken></D:activelock></D:lockdiscovery></D:prop>"#
                );
                let lock_hdr = format!("<{token}>");
                write_response(
                    &mut w,
                    "200 OK",
                    &[
                        ("Content-Type", "application/xml; charset=utf-8"),
                        ("Lock-Token", &lock_hdr),
                    ],
                    xml.as_bytes(),
                )
                .await?;
            }
            "UNLOCK" => {
                drain_body(&mut reader, content_len).await?;
                write_response(&mut w, "204 No Content", &[], b"").await?;
            }
            "PROPPATCH" => {
                drain_body(&mut reader, content_len).await?;
                let href = encode_url_path(&path);
                let xml = format!(
                    r#"<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:"><D:response><D:href>{href}</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"#
                );
                write_response(
                    &mut w,
                    "207 Multi-Status",
                    &[("Content-Type", "application/xml; charset=utf-8")],
                    xml.as_bytes(),
                )
                .await?;
            }
            "PROPFIND" => {
                drain_body(&mut reader, content_len).await?;
                if is_macos_junk(&path) {
                    write_response(&mut w, "404 Not Found", &[], b"").await?;
                } else {
                    handle_propfind(&mut w, &*backend, &path, &depth).await?;
                }
            }
            "GET" | "HEAD" => {
                drain_body(&mut reader, content_len).await?;
                if is_macos_junk(&path) {
                    write_response(&mut w, "404 Not Found", &[], b"").await?;
                } else {
                    handle_get(&mut w, &*backend, &path, method == "HEAD", &range_hdr).await?;
                }
            }
            "PUT" => {
                if is_macos_junk(&path) {
                    drain_body(&mut reader, content_len).await?;
                    // Pretend AppleDouble metadata write succeeded so Finder doesn't abort file copy!
                    write_response(&mut w, "201 Created", &[], b"").await?;
                } else {
                    handle_put(&mut reader, &mut w, &*backend, &path, content_len).await?;
                }
            }
            "MKCOL" => {
                drain_body(&mut reader, content_len).await?;
                let rep = backend
                    .request(pb::FsRequest {
                        path,
                        op: Some(Op::Create(pb::FsCreate {
                            dir: true,
                            exclusive: true,
                        })),
                    })
                    .await?;
                write_response(&mut w, status_for_fs_error(rep.error, "201 Created"), &[], b"").await?;
            }
            "DELETE" => {
                drain_body(&mut reader, content_len).await?;
                if is_macos_junk(&path) {
                    write_response(&mut w, "204 No Content", &[], b"").await?;
                } else {
                    let st = delete_recursive(&*backend, &path).await?;
                    write_response(&mut w, st, &[], b"").await?;
                }
            }
            "MOVE" => {
                drain_body(&mut reader, content_len).await?;
                let dst_path = extract_destination_path(&destination);
                if dst_path.is_empty() {
                    write_response(&mut w, "400 Bad Request", &[], b"").await?;
                } else {
                    let rep = backend
                        .request(pb::FsRequest {
                            path,
                            op: Some(Op::Rename(pb::FsRename {
                                to: dst_path,
                                replace: overwrite,
                            })),
                        })
                        .await?;
                    write_response(&mut w, status_for_fs_error(rep.error, "201 Created"), &[], b"").await?;
                }
            }
            _ => {
                drain_body(&mut reader, content_len).await?;
                write_response(&mut w, "405 Method Not Allowed", &[], b"").await?;
            }
        }

        if close_conn {
            break;
        }
    }
    Ok(())
}

fn is_macos_junk(path: &str) -> bool {
    let leaf = path.rsplit('/').find(|s| !s.is_empty()).unwrap_or("");
    leaf.starts_with("._")
        || matches!(
            leaf,
            ".DS_Store" | ".Spotlight-V100" | ".Trashes" | ".fseventsd" | ".TemporaryItems" | "mach_kernel"
        )
}

async fn handle_propfind<W: AsyncWriteExt + Unpin>(
    w: &mut W,
    backend: &dyn BoxedFsBackend,
    path: &str,
    depth: &str,
) -> Result<()> {
    let stat_rep = backend
        .request(pb::FsRequest {
            path: path.to_owned(),
            op: Some(Op::Stat(pb::FsStat {})),
        })
        .await?;
    if stat_rep.error != FsError::FsOk as i32 {
        return write_response(w, status_for_fs_error(stat_rep.error, "404 Not Found"), &[], b"").await;
    }
    let attr = stat_rep.attr.unwrap_or_default();
    let quota = if attr.dir {
        backend
            .request(pb::FsRequest {
                path: path.to_owned(),
                op: Some(Op::Volume(pb::FsVolume {})),
            })
            .await
            .ok()
            .filter(|r| r.error == FsError::FsOk as i32 && r.total_bytes > 0)
            .map(|r| (r.total_bytes.saturating_sub(r.free_bytes), r.free_bytes))
    } else {
        None
    };
    let mut xml = String::from(r#"<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">"#);
    append_prop_response(&mut xml, path, &attr, quota);

    if attr.dir && depth != "0" {
        let list_rep = backend
            .request(pb::FsRequest {
                path: path.to_owned(),
                op: Some(Op::List(pb::FsList {})),
            })
            .await?;
        if list_rep.error == FsError::FsOk as i32 {
            let base = path.trim_end_matches('/');
            for entry in list_rep.entries {
                if entry.name.starts_with("._") {
                    continue;
                }
                let child_path = format!("{base}/{}", entry.name);
                let ca = entry.attr.unwrap_or_default();
                append_prop_response(&mut xml, &child_path, &ca, None);
            }
        }
    }
    xml.push_str("</D:multistatus>");
    write_response(
        w,
        "207 Multi-Status",
        &[("Content-Type", "application/xml; charset=utf-8")],
        xml.as_bytes(),
    )
    .await
}

fn append_prop_response(xml: &mut String, path: &str, attr: &pb::FsAttr, quota: Option<(u64, u64)>) {
    let mut href = encode_url_path(path);
    if attr.dir && !href.ends_with('/') {
        href.push('/');
    }
    let display_name = path.rsplit('/').find(|s| !s.is_empty()).unwrap_or("NyaRemote");
    let res_type = if attr.dir { "<D:collection/>" } else { "" };
    let mtime_http = format_http_date(attr.mtime_us);
    let quota_xml = match quota {
        Some((used, avail)) => format!("<D:quota-used-bytes>{used}</D:quota-used-bytes><D:quota-available-bytes>{avail}</D:quota-available-bytes>"),
        None => String::new(),
    };
    xml.push_str(&format!(
        "<D:response><D:href>{href}</D:href><D:propstat><D:prop><D:displayname>{}</D:displayname><D:resourcetype>{res_type}</D:resourcetype><D:getcontentlength>{}</D:getcontentlength><D:getlastmodified>{mtime_http}</D:getlastmodified>{quota_xml}</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>",
        xml_escape(display_name),
        attr.size
    ));
}

async fn handle_get<W: AsyncWriteExt + Unpin>(
    w: &mut W,
    backend: &dyn BoxedFsBackend,
    path: &str,
    head_only: bool,
    range_hdr: &str,
) -> Result<()> {
    let stat_rep = backend
        .request(pb::FsRequest {
            path: path.to_owned(),
            op: Some(Op::Stat(pb::FsStat {})),
        })
        .await?;
    if stat_rep.error != FsError::FsOk as i32 {
        return write_response(w, status_for_fs_error(stat_rep.error, "404 Not Found"), &[], b"").await;
    }
    let attr = stat_rep.attr.unwrap_or_default();
    if attr.dir {
        return write_response(w, "200 OK", &[("Content-Type", "text/plain")], b"").await;
    }

    let total = attr.size;
    let (status, start, end_inclusive) = if let Some((s, e)) = parse_byte_range(range_hdr, total) {
        ("206 Partial Content", s, e)
    } else {
        ("200 OK", 0, total.saturating_sub(1))
    };
    let to_send = if total == 0 || end_inclusive < start {
        0
    } else {
        end_inclusive - start + 1
    };

    let mut hdr = format!(
        "HTTP/1.1 {status}\r\nAccept-Ranges: bytes\r\nContent-Type: application/octet-stream\r\nContent-Length: {to_send}\r\n"
    );
    if status.starts_with("206") && total > 0 {
        hdr.push_str(&format!("Content-Range: bytes {start}-{end_inclusive}/{total}\r\n"));
    }
    hdr.push_str("\r\n");
    w.write_all(hdr.as_bytes()).await?;

    if head_only || to_send == 0 {
        w.flush().await?;
        return Ok(());
    }

    let mut offset = start;
    let mut left = to_send;
    while left > 0 {
        let ask = left.min(MAX_IO as u64) as u32;
        let rep = backend
            .request(pb::FsRequest {
                path: path.to_owned(),
                op: Some(Op::Read(pb::FsRead { offset, len: ask })),
            })
            .await?;
        if rep.error != FsError::FsOk as i32 || rep.data.is_empty() {
            break;
        }
        let chunk = if (rep.data.len() as u64) > left {
            &rep.data[..left as usize]
        } else {
            &rep.data[..]
        };
        w.write_all(chunk).await?;
        offset += chunk.len() as u64;
        left -= chunk.len() as u64;
    }
    w.flush().await?;
    Ok(())
}

async fn handle_put<R: AsyncReadExt + Unpin, W: AsyncWriteExt + Unpin>(
    reader: &mut R,
    w: &mut W,
    backend: &dyn BoxedFsBackend,
    path: &str,
    content_len: usize,
) -> Result<()> {
    let cr = backend
        .request(pb::FsRequest {
            path: path.to_owned(),
            op: Some(Op::Create(pb::FsCreate {
                dir: false,
                exclusive: false,
            })),
        })
        .await?;
    if cr.error != FsError::FsOk as i32 {
        drain_body(reader, content_len).await?;
        return write_response(w, status_for_fs_error(cr.error, "403 Forbidden"), &[], b"").await;
    }
    let _ = backend
        .request(pb::FsRequest {
            path: path.to_owned(),
            op: Some(Op::Truncate(pb::FsTruncate { size: 0 })),
        })
        .await?;

    let mut offset: u64 = 0;
    let mut left = content_len;
    let mut buf = vec![0u8; MAX_IO.min(256 * 1024)];
    while left > 0 {
        let want = left.min(buf.len());
        reader.read_exact(&mut buf[..want]).await?;
        left -= want;
        let wr = backend
            .request(pb::FsRequest {
                path: path.to_owned(),
                op: Some(Op::Write(pb::FsWrite {
                    offset,
                    data: buf[..want].to_vec(),
                })),
            })
            .await?;
        if wr.error != FsError::FsOk as i32 {
            drain_body(reader, left).await?;
            return write_response(w, status_for_fs_error(wr.error, "500 Internal Server Error"), &[], b"").await;
        }
        offset += want as u64;
    }

    write_response(w, "201 Created", &[], b"").await
}

fn delete_recursive<'a>(
    backend: &'a dyn BoxedFsBackend,
    path: &'a str,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<&'static str>> + Send + 'a>> {
    Box::pin(async move {
        let st = backend
            .request(pb::FsRequest {
                path: path.to_owned(),
                op: Some(Op::Stat(pb::FsStat {})),
            })
            .await?;
        if st.error != FsError::FsOk as i32 {
            return Ok(status_for_fs_error(st.error, "404 Not Found"));
        }
        let is_dir = st.attr.unwrap_or_default().dir;
        if is_dir {
            let ls = backend
                .request(pb::FsRequest {
                    path: path.to_owned(),
                    op: Some(Op::List(pb::FsList {})),
                })
                .await?;
            if ls.error == FsError::FsOk as i32 {
                let base = path.trim_end_matches('/');
                for e in ls.entries {
                    let child = format!("{base}/{}", e.name);
                    let _ = delete_recursive(backend, &child).await?;
                }
            }
        }
        let rm = backend
            .request(pb::FsRequest {
                path: path.to_owned(),
                op: Some(Op::Remove(pb::FsRemove { dir: is_dir })),
            })
            .await?;
        Ok(status_for_fs_error(rm.error, "204 No Content"))
    })
}

async fn drain_body<R: AsyncReadExt + Unpin>(reader: &mut R, mut len: usize) -> Result<()> {
    let mut scratch = [0u8; 8192];
    while len > 0 {
        let chunk = len.min(scratch.len());
        let n = reader.read(&mut scratch[..chunk]).await?;
        if n == 0 {
            break;
        }
        len -= n;
    }
    Ok(())
}

async fn write_response<W: AsyncWriteExt + Unpin>(
    w: &mut W,
    status: &str,
    headers: &[(&str, &str)],
    body: &[u8],
) -> Result<()> {
    let mut head = format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\n", body.len());
    for (k, v) in headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    w.write_all(head.as_bytes()).await?;
    if !body.is_empty() {
        w.write_all(body).await?;
    }
    w.flush().await?;
    Ok(())
}

fn status_for_fs_error(code: i32, ok_status: &'static str) -> &'static str {
    match FsError::try_from(code).unwrap_or(FsError::FsIo) {
        FsError::FsOk => ok_status,
        FsError::FsNotFound => "404 Not Found",
        FsError::FsExists => "412 Precondition Failed",
        FsError::FsAccess => "403 Forbidden",
        FsError::FsNotEmpty => "409 Conflict",
        FsError::FsNoSpace => "507 Insufficient Storage",
        FsError::FsInvalid => "400 Bad Request",
        _ => "500 Internal Server Error",
    }
}

fn decode_url_path(target: &str) -> String {
    let without_scheme = if let Some(idx) = target.find("://") {
        let rest = &target[idx + 3..];
        rest.find('/').map(|i| &rest[i..]).unwrap_or("/")
    } else {
        target
    };
    let path_only = without_scheme.split('?').next().unwrap_or("/");
    let bytes = path_only.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    let s = String::from_utf8_lossy(&out).into_owned();
    if s.len() > 1 {
        s.trim_end_matches('/').to_owned()
    } else {
        "/".into()
    }
}

fn encode_url_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len() + 8);
    if !path.starts_with('/') {
        out.push('/');
    }
    for b in path.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn extract_destination_path(dest: &str) -> String {
    if dest.is_empty() {
        return String::new();
    }
    decode_url_path(dest)
}

fn parse_byte_range(hdr: &str, total: u64) -> Option<(u64, u64)> {
    if total == 0 {
        return None;
    }
    let rest = hdr.strip_prefix("bytes=")?;
    let first = rest.split(',').next()?.trim();
    let (s, e) = first.split_once('-')?;
    if s.is_empty() {
        let suffix: u64 = e.parse().ok()?;
        if suffix == 0 {
            return None;
        }
        let start = total.saturating_sub(suffix);
        Some((start, total - 1))
    } else {
        let start: u64 = s.parse().ok()?;
        if start >= total {
            return None;
        }
        let end = if e.is_empty() {
            total - 1
        } else {
            e.parse::<u64>().ok()?.min(total - 1)
        };
        (start <= end).then_some((start, end))
    }
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

fn format_http_date(us: i64) -> String {
    let secs = if us > 0 { (us / 1_000_000) as libc::time_t } else { 0 };
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::gmtime_r(&secs, &mut tm).is_null() {
            return "Thu, 01 Jan 1970 00:00:00 GMT".into();
        }
        const WDAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
        const MONS: [&str; 12] = [
            "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
        ];
        let wd = WDAYS.get(tm.tm_wday as usize).copied().unwrap_or("Thu");
        let mo = MONS.get(tm.tm_mon as usize).copied().unwrap_or("Jan");
        format!(
            "{wd}, {:02} {mo} {:04} {:02}:{:02}:{:02} GMT",
            tm.tm_mday,
            tm.tm_year + 1900,
            tm.tm_hour,
            tm.tm_min,
            tm.tm_sec
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nya_transport::folders::{Share, Shares};

    struct LocalSharesBackend(Arc<Shares>);
    impl BoxedFsBackend for LocalSharesBackend {
        fn request(
            &self,
            req: pb::FsRequest,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<pb::FsReply>> + Send + '_>> {
            let s = self.0.clone();
            Box::pin(async move { Ok(s.serve(&req)) })
        }
    }

    #[tokio::test]
    async fn webdav_propfind_put_get_delete_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("nya-webdav-test-{}", nya_proto::now_us()));
        std::fs::create_dir_all(tmp.join("docs")).unwrap();
        std::fs::write(tmp.join("docs/hello.txt"), b"hello mac finder").unwrap();

        let shares = Arc::new(Shares(vec![Share {
            name: "共享文档".into(),
            root: tmp.join("docs"),
            read_only: false,
        }]));
        let srv = start_with_backend(Arc::new(LocalSharesBackend(shares))).await.unwrap();

        // 1. PROPFIND root
        let mut tcp = TcpStream::connect(srv.addr).await.unwrap();
        tcp.write_all(b"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await
            .unwrap();
        let mut resp = String::new();
        tcp.read_to_string(&mut resp).await.unwrap();
        assert!(resp.contains("207 Multi-Status"), "{resp}");
        assert!(resp.contains("%E5%85%B1%E4%BA%AB%E6%96%87%E6%A1%A3"), "{resp}");

        // 2. PUT a new file & GET it back
        let mut tcp = TcpStream::connect(srv.addr).await.unwrap();
        tcp.write_all(b"PUT /%E5%85%B1%E4%BA%AB%E6%96%87%E6%A1%A3/new.txt HTTP/1.1\r\nHost: localhost\r\nContent-Length: 9\r\nConnection: close\r\n\r\nmac-write")
            .await
            .unwrap();
        let mut put_resp = String::new();
        tcp.read_to_string(&mut put_resp).await.unwrap();
        assert!(put_resp.contains("201 Created"), "{put_resp}");
        assert_eq!(std::fs::read(tmp.join("docs/new.txt")).unwrap(), b"mac-write");

        let mut tcp = TcpStream::connect(srv.addr).await.unwrap();
        tcp.write_all(b"GET /%E5%85%B1%E4%BA%AB%E6%96%87%E6%A1%A3/hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            .await
            .unwrap();
        let mut get_resp = String::new();
        tcp.read_to_string(&mut get_resp).await.unwrap();
        assert!(get_resp.ends_with("hello mac finder"), "{get_resp}");

        srv.stop();
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
