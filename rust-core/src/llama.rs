use crate::tls::LocalTlsBundle;
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{Mutex, Semaphore};

pub const DEFAULT_MODEL_FILENAME: &str = "Qwen3.5-4B-Q4_K_M.gguf";
pub const DEFAULT_MODEL_URL: &str =
    "https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q4_K_M.gguf";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelStatus {
    pub model_name: String,
    pub model_path: String,
    pub installed: bool,
    pub running: bool,
    pub local_https_url: Option<String>,
    pub context_size: u32,
    pub downloading: bool,
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub last_error: Option<String>,
    pub llama_rss_mb: f64,
    pub core_rss_mb: f64,
    pub llama_pid: Option<u32>,
}

struct RunnerInner {
    child: Option<Child>,
    port: Option<u16>,
    ctx_size: u32,
    downloading: bool,
    downloaded_bytes: u64,
    total_bytes: u64,
    last_error: Option<String>,
    last_used_at: Instant,
}

pub struct LlamaRunner {
    data_dir: PathBuf,
    resources_dir: Option<PathBuf>,
    tls: LocalTlsBundle,
    pinned_client: reqwest::Client,
    inner: Arc<Mutex<RunnerInner>>,
    /// Serializes local LLM inference turns so concurrent callers (e.g. proactive OCR + voice) never collide or spike Metal RAM.
    pub inference_lock: Arc<Semaphore>,
}

impl LlamaRunner {
    pub fn new(
        data_dir: PathBuf,
        resources_dir: Option<PathBuf>,
        tls: LocalTlsBundle,
        pinned_client: reqwest::Client,
    ) -> Self {
        Self {
            data_dir,
            resources_dir,
            tls,
            pinned_client,
            inner: Arc::new(Mutex::new(RunnerInner {
                child: None,
                port: None,
                ctx_size: 4096,
                downloading: false,
                downloaded_bytes: 0,
                total_bytes: 0,
                last_error: None,
                last_used_at: Instant::now(),
            })),
            inference_lock: Arc::new(Semaphore::new(1)),
        }
    }

    pub async fn mark_used(&self) {
        let mut inner = self.inner.lock().await;
        inner.last_used_at = Instant::now();
    }

    pub async fn unload_if_idle(&self, max_idle: Duration) -> bool {
        let Ok(_permit) = self.inference_lock.try_acquire() else {
            return false;
        };
        let mut inner = self.inner.lock().await;
        Self::reap_if_exited(&mut inner);
        if inner.child.is_some() && inner.last_used_at.elapsed() >= max_idle {
            if let Some(mut child) = inner.child.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
            inner.port = None;
            return true;
        }
        false
    }

    pub fn models_dir(&self) -> PathBuf {
        self.data_dir.join("models")
    }

    pub fn model_path(&self) -> PathBuf {
        if let Ok(custom) = std::env::var("DASH_LOCAL_GGUF_PATH") {
            let p = PathBuf::from(custom);
            if p.exists() {
                return p;
            }
        }
        if let Some(res) = &self.resources_dir {
            let bundled = res.join("models").join(DEFAULT_MODEL_FILENAME);
            if bundled.exists() {
                return bundled;
            }
        }
        self.models_dir().join(DEFAULT_MODEL_FILENAME)
    }

    fn find_llama_server_bin(&self) -> Option<(PathBuf, Option<PathBuf>)> {
        if let Some(res) = &self.resources_dir {
            let bundled = res.join("bin").join("llama-server");
            if bundled.exists() {
                let lib_dir = res.join("bin").join("lib");
                return Some((bundled, lib_dir.exists().then_some(lib_dir)));
            }
        }
        if let Ok(env_bin) = std::env::var("DASH_LLAMA_SERVER_BIN").or_else(|_| std::env::var("DASH_LLAMA_SERVER")) {
            let p = PathBuf::from(env_bin);
            if p.exists() {
                let bundled_lib = p.parent().map(|d| d.join("lib")).filter(|d| d.exists());
                let dir = bundled_lib.or_else(find_ggml_backend_dir);
                return Some((p, dir));
            }
        }
        for candidate in ["/opt/homebrew/bin/llama-server", "/usr/local/bin/llama-server"] {
            let p = PathBuf::from(candidate);
            if p.exists() {
                return Some((p, find_ggml_backend_dir()));
            }
        }
        None
    }

    pub fn is_model_installed(&self) -> bool {
        let p = self.model_path();
        fs::metadata(&p).map(|m| m.len() > 500_000_000).unwrap_or(false) && has_valid_gguf_header(&p)
    }

    pub async fn status(&self) -> ModelStatus {
        let _ = self.unload_if_idle(Duration::from_secs(240)).await;
        let child_pid = {
            let mut inner = self.inner.lock().await;
            Self::reap_if_exited(&mut inner);
            inner.child.as_ref().map(|c| c.id())
        };
        let (llama_rss_mb, core_rss_mb) = tokio::task::spawn_blocking(move || {
            let l = child_pid.map(read_rss_mb).unwrap_or(0.0);
            let c = read_rss_mb(std::process::id());
            (l, c)
        })
        .await
        .unwrap_or((0.0, 0.0));

        let mut inner = self.inner.lock().await;
        Self::reap_if_exited(&mut inner);
        let model_path = self.model_path();
        let installed = fs::metadata(&model_path)
            .map(|m| m.len() > 500_000_000)
            .unwrap_or(false)
            && has_valid_gguf_header(&model_path);
        ModelStatus {
            model_name: DEFAULT_MODEL_FILENAME.to_string(),
            model_path: model_path.to_string_lossy().to_string(),
            installed,
            running: inner.child.is_some(),
            local_https_url: inner.port.map(|p| format!("https://127.0.0.1:{p}")),
            context_size: inner.ctx_size,
            downloading: inner.downloading,
            downloaded_bytes: inner.downloaded_bytes,
            total_bytes: inner.total_bytes,
            last_error: inner.last_error.clone(),
            llama_rss_mb,
            core_rss_mb,
            llama_pid: inner.child.as_ref().map(|c| c.id()),
        }
    }

    fn reap_if_exited(inner: &mut RunnerInner) {
        if let Some(child) = inner.child.as_mut() {
            if let Ok(Some(status)) = child.try_wait() {
                inner.child = None;
                inner.port = None;
                if !status.success() {
                    inner.last_error = Some(format!("llama-server exited with status {status}"));
                }
            }
        }
    }

    pub async fn unload(&self) {
        let mut inner = self.inner.lock().await;
        if let Some(mut child) = inner.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        inner.port = None;
    }

    pub async fn download_model_if_missing(&self) -> Result<PathBuf, String> {
        let dest = self.model_path();
        if fs::metadata(&dest).map(|m| m.len() > 500_000_000).unwrap_or(false)
            && has_valid_gguf_header(&dest)
        {
            return Ok(dest);
        }
        if let Some(parent) = dest.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("create models dir: {e}"))?;
        }

        {
            let mut inner = self.inner.lock().await;
            if inner.downloading {
                return Err("Model download already in progress.".to_string());
            }
            inner.downloading = true;
            inner.last_error = None;
        }

        let inner_arc = self.inner.clone();
        let part_path = PathBuf::from(format!("{}.part", dest.display()));
        let res = Self::download_resumable(&part_path, &dest, &inner_arc).await;

        let mut inner = self.inner.lock().await;
        inner.downloading = false;
        if let Err(ref e) = res {
            inner.last_error = Some(e.clone());
        }
        res.map(|()| dest)
    }

    async fn download_resumable(
        part_path: &Path,
        dest_path: &Path,
        inner: &Arc<Mutex<RunnerInner>>,
    ) -> Result<(), String> {
        let have = fs::metadata(part_path).map(|m| m.len()).unwrap_or(0);
        let client = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(3600))
            .build()
            .map_err(|e| format!("download client: {e}"))?;

        let mut req = client
            .get(DEFAULT_MODEL_URL)
            .header("User-Agent", "dash/1.0");
        if have > 0 {
            req = req.header("Range", format!("bytes={have}-"));
        }
        let resp = req
            .send()
            .await
            .map_err(|e| format!("HTTPS download request failed: {e}"))?;

        let status = resp.status();
        if status.as_u16() == 416 && have > 0 {
            let _ = fs::remove_file(part_path);
            return Err("Download offset invalid; cleaned partial file, retry.".to_string());
        }
        let resumed = status.as_u16() == 206 && have > 0;
        if !status.is_success() && !resumed {
            return Err(format!("Model server returned HTTP {}", status.as_u16()));
        }

        let content_len = resp.content_length().unwrap_or(0);
        let total = if resumed && content_len > 0 {
            have + content_len
        } else {
            content_len
        };
        let mut got = if resumed { have } else { 0 };
        {
            let mut st = inner.lock().await;
            st.downloaded_bytes = got;
            st.total_bytes = total;
        }

        let mut file = OpenOptions::new()
            .create(true)
            .write(true)
            .append(resumed)
            .truncate(!resumed)
            .open(part_path)
            .map_err(|e| format!("open part file: {e}"))?;

        let mut stream = resp.bytes_stream();
        let mut last_report = 0u64;
        while let Some(chunk) = stream.next().await {
            let bytes = chunk.map_err(|e| format!("stream error during download: {e}"))?;
            file.write_all(&bytes)
                .map_err(|e| format!("write model bytes: {e}"))?;
            got += bytes.len() as u64;
            if got.saturating_sub(last_report) >= 2 * 1024 * 1024 {
                last_report = got;
                let mut st = inner.lock().await;
                st.downloaded_bytes = got;
                if total > 0 {
                    st.total_bytes = total;
                }
            }
        }
        file.flush().map_err(|e| format!("flush model file: {e}"))?;
        drop(file);

        if total > 0 && got < total {
            return Err(format!("Model download cut off at {got} of {total} bytes."));
        }
        fs::rename(part_path, dest_path).map_err(|e| format!("finalize model file: {e}"))?;
        let mut st = inner.lock().await;
        st.downloaded_bytes = got;
        st.total_bytes = got;
        Ok(())
    }

    pub async fn ensure_running(&self, ctx_size: u32) -> Result<String, String> {
        let clamped_ctx = ctx_size.clamp(2048, 8192);
        let mut download_note: Option<String> = None;
        {
            let mut inner = self.inner.lock().await;
            Self::reap_if_exited(&mut inner);
            if inner.child.is_some() && inner.ctx_size == clamped_ctx {
                if let Some(port) = inner.port {
                    inner.last_used_at = Instant::now();
                    return Ok(format!("https://127.0.0.1:{port}"));
                }
            }
            if inner.downloading {
                let pct = if inner.total_bytes > 0 {
                    (inner.downloaded_bytes * 100) / inner.total_bytes
                } else {
                    0
                };
                download_note = Some(format!(
                    "Local Qwen 3.5 4B model is currently downloading over HTTPS ({pct}%). Wait a moment or switch to a cloud API key in Settings."
                ));
            }
            if let Some(mut old) = inner.child.take() {
                let _ = old.kill();
                let _ = old.wait();
                inner.port = None;
            }
        }

        let model_path = self.model_path();
        if !fs::metadata(&model_path).map(|m| m.len() > 500_000_000).unwrap_or(false)
            || !has_valid_gguf_header(&model_path)
        {
            return Err(download_note.unwrap_or_else(|| {
                "Local Qwen 3.5 4B model is not downloaded yet.".to_string()
            }));
        }

        let (bin, backend_dir) = self
            .find_llama_server_bin()
            .ok_or_else(|| "Embedded llama-server binary not found.".to_string())?;
        let port = pick_free_port()?;

        let mut cmd = Command::new(&bin);
        cmd.args([
            "--model",
            &model_path.to_string_lossy(),
            "--host",
            "127.0.0.1",
            "--port",
            &port.to_string(),
            "--ssl-cert-file",
            &self.tls.cert_path.to_string_lossy(),
            "--ssl-key-file",
            &self.tls.key_path.to_string_lossy(),
            "-c",
            &clamped_ctx.to_string(),
            "-t",
            "4",
            "-b",
            "512",
            "-ub",
            "256",
            "--cache-ram",
            "128",
            "-ctk",
            "q8_0",
            "-ctv",
            "q8_0",
            "-fa",
            "on",
            "-np",
            "1",
            "-ngl",
            "99",
            "--jinja",
            "--reasoning",
            "off",
            "--no-webui",
        ]);
        if let Some(dir) = &backend_dir {
            let metal_so = dir.join("libggml-metal.so");
            if metal_so.exists() {
                cmd.env("GGML_BACKEND_PATH", &metal_so);
            }
            cmd.env("DYLD_LIBRARY_PATH", dir);
        }
        let log_path = self.data_dir.join("llama-server.log");
        let stderr_cfg = match File::create(&log_path) {
            Ok(f) => Stdio::from(f),
            Err(_) => Stdio::null(),
        };
        cmd.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(stderr_cfg);

        let child = cmd
            .spawn()
            .map_err(|e| format!("Failed to spawn llama-server: {e}"))?;

        {
            let mut inner = self.inner.lock().await;
            inner.child = Some(child);
            inner.port = Some(port);
            inner.ctx_size = clamped_ctx;
            inner.last_error = None;
            inner.last_used_at = Instant::now();
        }

        let base_url = format!("https://127.0.0.1:{port}");
        let health_url = format!("{base_url}/health");
        for attempt in 0..110 {
            let step_ms = if attempt < 15 { 80 } else { 150 };
            tokio::time::sleep(std::time::Duration::from_millis(step_ms)).await;
            {
                let mut inner = self.inner.lock().await;
                Self::reap_if_exited(&mut inner);
                if inner.child.is_none() {
                    let tail = fs::read_to_string(&log_path)
                        .ok()
                        .and_then(|s| s.lines().rev().find(|l| !l.trim().is_empty()).map(|l| l.trim().to_string()));
                    let msg = match (inner.last_error.clone(), tail) {
                        (Some(e), Some(t)) => format!("{e}: {t}"),
                        (Some(e), None) => e,
                        (None, Some(t)) => format!("llama-server exited: {t}"),
                        (None, None) => "llama-server stopped unexpectedly during startup.".into(),
                    };
                    inner.last_error = Some(msg.clone());
                    return Err(msg);
                }
            }
            if let Ok(resp) = self.pinned_client.get(&health_url).send().await {
                if resp.status().is_success() {
                    return Ok(base_url);
                }
            }
        }
        self.unload().await;
        Err("Local Qwen 3.5 4B HTTPS server timed out starting.".to_string())
    }
}

impl Drop for LlamaRunner {
    fn drop(&mut self) {
        if let Ok(mut inner) = self.inner.try_lock() {
            if let Some(mut child) = inner.child.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
        }
    }
}

pub fn has_valid_gguf_header(path: &Path) -> bool {
    let Ok(mut f) = File::open(path) else {
        return false;
    };
    let mut magic = [0u8; 4];
    f.read_exact(&mut magic).is_ok() && magic == *b"GGUF"
}

fn find_ggml_backend_dir() -> Option<PathBuf> {
    for candidate in ["/opt/homebrew/opt/ggml/libexec", "/usr/local/opt/ggml/libexec"] {
        let p = PathBuf::from(candidate);
        if p.exists() {
            return Some(p);
        }
    }
    None
}

fn pick_free_port() -> Result<u16, String> {
    let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| format!("bind port: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("local addr: {e}"))?
        .port();
    Ok(port)
}

#[cfg(target_os = "macos")]
#[repr(C)]
struct RusageInfoV4 {
    ri_uuid: [u8; 16],
    ri_user_time: u64,
    ri_system_time: u64,
    ri_pkg_idle_wkups: u64,
    ri_interrupt_wkups: u64,
    ri_pageins: u64,
    ri_wired_size: u64,
    ri_resident_size: u64,
    ri_phys_footprint: u64,
    _rest: [u64; 27],
}

#[cfg(target_os = "macos")]
extern "C" {
    fn proc_pid_rusage(pid: i32, flavor: i32, buffer: *mut std::ffi::c_void) -> i32;
}

pub fn read_rss_mb(pid: u32) -> f64 {
    #[cfg(target_os = "macos")]
    {
        if pid == 0 {
            return 0.0;
        }
        let mut info = std::mem::MaybeUninit::<RusageInfoV4>::zeroed();
        // RUSAGE_INFO_V4 = 4
        let rc = unsafe { proc_pid_rusage(pid as i32, 4, info.as_mut_ptr() as *mut std::ffi::c_void) };
        if rc == 0 {
            let info = unsafe { info.assume_init() };
            let mb = (info.ri_phys_footprint as f64) / (1024.0 * 1024.0);
            return (mb * 10.0).round() / 10.0;
        }
    }
    0.0
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn gguf_magic_header_validation() {
        let dir = tempdir().unwrap();
        let bad = dir.path().join("bad.gguf");
        fs::write(&bad, b"<!DOCTYPE html>error").unwrap();
        assert!(!has_valid_gguf_header(&bad));

        let good = dir.path().join("good.gguf");
        fs::write(&good, b"GGUF\x03\x00\x00\x00").unwrap();
        assert!(has_valid_gguf_header(&good));

        let self_mb = read_rss_mb(std::process::id());
        assert!(self_mb > 0.0 && self_mb < 2048.0, "unexpected self_mb={self_mb}");
    }
}
