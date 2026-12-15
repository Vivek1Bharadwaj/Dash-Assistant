use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Component, Path, PathBuf};
use walkdir::WalkDir;

const BLOCKED_PATTERNS: &[&str] = &[
    "/.ssh",
    "/.ssh/",
    "/keychains",
    "/library/keychains",
    "/etc/",
    "/system/",
    "/.aws",
    "/.env",
    ".env.",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "id_dsa",
    ".gnupg",
];

const MAX_READ_BYTES: usize = 64 * 1024;
const MAX_WALK_ENTRIES: usize = 25_000;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size_bytes: u64,
    pub modified_epoch: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsReadResult {
    pub path: String,
    pub size_bytes: u64,
    pub truncated: bool,
    pub encoding: String,
    pub content: String,
}

pub fn expand_user_path(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    if trimmed == "~" {
        return dirs::home_dir().unwrap_or_else(|| PathBuf::from("/"));
    }
    if let Some(rest) = trimmed.strip_prefix("~/") {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

fn normalize_for_check(path: &Path) -> String {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            other => out.push(other.as_os_str()),
        }
    }
    let s = out.to_string_lossy().to_lowercase();
    if s == "/etc" {
        return "/etc/".to_string();
    }
    if s == "/system" {
        return "/system/".to_string();
    }
    s
}

pub fn is_blocked_path(path: &Path) -> Option<String> {
    let normalized = normalize_for_check(path);
    let canonical = fs::canonicalize(path)
        .map(|p| p.to_string_lossy().to_lowercase())
        .unwrap_or_else(|_| normalized.clone());

    for candidate in [&normalized, &canonical] {
        for pat in BLOCKED_PATTERNS {
            if candidate.contains(pat) {
                return Some(format!(
                    "Blocked read-only access to protected path matching '{pat}'."
                ));
            }
        }
        if candidate.ends_with("/.env") || candidate.ends_with("/.ssh") {
            return Some("Blocked read-only access to protected credential file/directory.".to_string());
        }
    }
    None
}

fn modified_secs(meta: &fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn list_directory(raw_path: &str, limit: usize) -> Result<Vec<FsEntry>, String> {
    let target = if raw_path.trim().is_empty() {
        dirs::home_dir().unwrap_or_else(|| PathBuf::from("/"))
    } else {
        expand_user_path(raw_path)
    };
    if let Some(reason) = is_blocked_path(&target) {
        return Err(reason);
    }
    let meta = fs::metadata(&target).map_err(|e| format!("Cannot inspect '{}': {e}", target.display()))?;
    if !meta.is_dir() {
        return Err(format!("'{}' is not a directory.", target.display()));
    }

    let cap = limit.clamp(1, 400);
    let mut entries = Vec::new();
    let rd = fs::read_dir(&target).map_err(|e| format!("Cannot read '{}': {e}", target.display()))?;
    for item in rd.flatten() {
        let path = item.path();
        if is_blocked_path(&path).is_some() {
            continue;
        }
        let name = item.file_name().to_string_lossy().to_string();
        if name == ".DS_Store" {
            continue;
        }
        let m = item.metadata().ok();
        let is_dir = m.as_ref().map(|x| x.is_dir()).unwrap_or(false);
        let size_bytes = m.as_ref().map(|x| x.len()).unwrap_or(0);
        let modified_epoch = m.as_ref().map(modified_secs).unwrap_or(0);
        entries.push(FsEntry {
            name,
            path: path.to_string_lossy().to_string(),
            is_dir,
            size_bytes,
            modified_epoch,
        });
    }
    entries.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| b.modified_epoch.cmp(&a.modified_epoch))
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    entries.truncate(cap);
    Ok(entries)
}

pub fn search_files(
    query: &str,
    root_opt: Option<&str>,
    max_results: usize,
) -> Result<Vec<FsEntry>, String> {
    let q = query.trim().to_lowercase();
    if q.is_empty() {
        return Err("Search query cannot be empty.".to_string());
    }
    let roots: Vec<PathBuf> = match root_opt {
        Some(r) if !r.trim().is_empty() => vec![expand_user_path(r)],
        _ => {
            let home = dirs::home_dir().unwrap_or_else(|| PathBuf::from("/"));
            vec![
                home.join("Desktop"),
                home.join("Documents"),
                home.join("Downloads"),
                home,
            ]
        }
    };

    let cap = max_results.clamp(1, 50);
    let mut hits = Vec::new();
    let mut seen_paths = std::collections::HashSet::new();
    let mut walked = 0usize;

    let home = dirs::home_dir().unwrap_or_else(|| PathBuf::from("/"));
    for root in roots {
        if !root.exists() || is_blocked_path(&root).is_some() {
            continue;
        }
        let skip_top_library = root == home;
        let walker = WalkDir::new(&root)
            .max_depth(5)
            .follow_links(false)
            .into_iter()
            .filter_entry(move |e| {
                let name = e.file_name().to_string_lossy();
                if e.depth() > 0 && (name.starts_with('.') || name == "node_modules" || name == ".venv" || name == "target" || name == ".git") {
                    return false;
                }
                if skip_top_library && e.depth() == 1 && name == "Library" {
                    return false;
                }
                if name.ends_with(".app") || name.ends_with(".photoslibrary") {
                    return false;
                }
                is_blocked_path(e.path()).is_none()
            });

        for entry in walker.flatten() {
            walked += 1;
            if walked > MAX_WALK_ENTRIES {
                break;
            }
            let p = entry.path();
            if is_blocked_path(p).is_some() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            let path_str = p.to_string_lossy().to_string();
            if !name.to_lowercase().contains(&q) && !path_str.to_lowercase().contains(&q) {
                continue;
            }
            if !seen_paths.insert(path_str.clone()) {
                continue;
            }
            let meta = match entry.metadata() {
                Ok(m) => m,
                Err(_) => continue,
            };
            hits.push(FsEntry {
                name,
                path: path_str,
                is_dir: meta.is_dir(),
                size_bytes: meta.len(),
                modified_epoch: modified_secs(&meta),
            });
            if hits.len() >= cap * 3 {
                break;
            }
        }
        if hits.len() >= cap * 3 || walked > MAX_WALK_ENTRIES {
            break;
        }
    }

    hits.sort_by(|a, b| b.modified_epoch.cmp(&a.modified_epoch));
    hits.truncate(cap);
    Ok(hits)
}

pub fn read_file_readonly_at(raw_path: &str, offset: u64, max_bytes: Option<usize>) -> Result<FsReadResult, String> {
    let target = expand_user_path(raw_path);
    if let Some(reason) = is_blocked_path(&target) {
        return Err(reason);
    }
    let meta = fs::metadata(&target).map_err(|e| format!("Cannot read '{}': {e}", target.display()))?;
    if meta.is_dir() {
        return Err(format!("'{}' is a directory; use list_dir instead.", target.display()));
    }
    let limit = max_bytes.unwrap_or(MAX_READ_BYTES).clamp(1, 256 * 1024);
    let mut file = File::open(&target).map_err(|e| format!("Failed opening '{}': {e}", target.display()))?;
    if offset > 0 {
        file.seek(SeekFrom::Start(offset))
            .map_err(|e| format!("Failed seeking '{}': {e}", target.display()))?;
    }
    let mut buf = Vec::with_capacity(limit.min(64 * 1024));
    file.take(limit as u64)
        .read_to_end(&mut buf)
        .map_err(|e| format!("Failed reading '{}': {e}", target.display()))?;

    let truncated = offset.saturating_add(buf.len() as u64) < meta.len();

    // Detect likely binary files (e.g. Mach-O, images, zip) except UTF-8 text.
    let nul_count = buf.iter().take(1024).filter(|&&b| b == 0).count();
    if nul_count > 4 {
        return Ok(FsReadResult {
            path: target.to_string_lossy().to_string(),
            size_bytes: meta.len(),
            truncated: true,
            encoding: "binary".to_string(),
            content: format!(
                "[Binary file: {} ({} bytes). Use Python document extractor if PDF/DOCX, or open_path to view.]",
                target.file_name().unwrap_or_default().to_string_lossy(),
                meta.len()
            ),
        });
    }

    let text = String::from_utf8_lossy(&buf).to_string();
    Ok(FsReadResult {
        path: target.to_string_lossy().to_string(),
        size_bytes: meta.len(),
        truncated,
        encoding: "utf-8".to_string(),
        content: text,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn blocks_sensitive_paths_and_reads_normal_files() {
        assert!(is_blocked_path(Path::new("/Users/test/.ssh/id_rsa")).is_some());
        assert!(is_blocked_path(Path::new("/Users/test/project/.env")).is_some());
        assert!(is_blocked_path(Path::new("/Users/test/Library/Keychains/login.keychain-db")).is_some());
        assert!(is_blocked_path(Path::new("/etc/passwd")).is_some());
        assert!(is_blocked_path(Path::new("/Users/test/Documents/../.ssh/config")).is_some());

        let dir = tempdir().unwrap();
        let note = dir.path().join("notes.md");
        fs::write(&note, "# Hello\nMac read-only check").unwrap();

        let listed = list_directory(dir.path().to_str().unwrap(), 20).unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].name, "notes.md");

        let read = read_file_readonly_at(note.to_str().unwrap(), 0, None).unwrap();
        assert!(!read.truncated);
        assert!(read.content.contains("Mac read-only check"));

        let chunked = read_file_readonly_at(note.to_str().unwrap(), 8, Some(13)).unwrap();
        assert_eq!(chunked.content, "Mac read-only");
        assert!(chunked.truncated);
    }
}
