use chrono::Utc;
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::Mutex;
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ApiKeys {
    #[serde(default)]
    pub gemini: String,
    #[serde(default)]
    pub openai: String,
    #[serde(default)]
    pub anthropic: String,
    #[serde(default)]
    pub nvidia: String,
}

impl Default for ApiKeys {
    fn default() -> Self {
        Self {
            gemini: String::new(),
            openai: String::new(),
            anthropic: String::new(),
            nvidia: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderModels {
    pub fast: String,
    pub smart: String,
}

fn default_true() -> bool {
    true
}

fn default_proactive_interval_sec() -> u32 {
    40
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProfileSettings {
    pub provider: String, // "local" | "gemini" | "openai" | "anthropic" | "nvidia"
    pub smart: bool,
    pub always_alive: bool,
    pub speak_replies: bool,
    pub hands_enabled: bool,
    pub island_mode: bool,
    pub notch_mode: bool,
    pub hide_from_capture: bool,
    #[serde(default = "default_true")]
    pub hide_dock_icon: bool,
    pub sounds: bool,
    pub proactive: bool,
    #[serde(default = "default_proactive_interval_sec")]
    pub proactive_interval_sec: u32,
    pub diary_enabled: bool,
    pub local_context_size: u32,
    pub unload_local_when_cloud: bool,
    pub knot_corner: String,
    pub voice_name: String,
    pub google_account_email: String,
    pub api_keys: ApiKeys,
    pub models: HashMap<String, ProviderModels>,
}

impl Default for ProfileSettings {
    fn default() -> Self {
        let mut models = HashMap::new();
        models.insert(
            "local".into(),
            ProviderModels {
                fast: "Qwen3.5-4B-Q4_K_M".into(),
                smart: "Qwen3.5-4B-Q4_K_M".into(),
            },
        );
        models.insert(
            "gemini".into(),
            ProviderModels {
                fast: "gemini-3.5-flash".into(),
                smart: "gemini-3.1-pro".into(),
            },
        );
        models.insert(
            "openai".into(),
            ProviderModels {
                fast: "gpt-4o-mini".into(),
                smart: "gpt-4o".into(),
            },
        );
        models.insert(
            "anthropic".into(),
            ProviderModels {
                fast: "claude-haiku-4-5".into(),
                smart: "claude-sonnet-4-5".into(),
            },
        );
        models.insert(
            "nvidia".into(),
            ProviderModels {
                fast: "nvidia/nemotron-3.5-super-vl-120b-a12b".into(),
                smart: "nvidia/nemotron-3.5-super-vl-120b-a12b".into(),
            },
        );
        Self {
            provider: "local".into(),
            smart: false,
            always_alive: true,
            speak_replies: true,
            hands_enabled: false,
            island_mode: false,
            notch_mode: true,
            hide_from_capture: false,
            hide_dock_icon: true,
            sounds: true,
            proactive: true,
            proactive_interval_sec: 40,
            diary_enabled: true,
            local_context_size: 4096,
            unload_local_when_cloud: true,
            knot_corner: "br".into(),
            voice_name: "Tara".into(),
            google_account_email: String::new(),
            api_keys: ApiKeys::default(),
            models,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PublicProfileSettings {
    pub profile_id: String,
    pub profile_name: String,
    pub provider: String,
    pub smart: bool,
    pub always_alive: bool,
    pub speak_replies: bool,
    pub hands_enabled: bool,
    pub island_mode: bool,
    pub notch_mode: bool,
    pub hide_from_capture: bool,
    pub hide_dock_icon: bool,
    pub sounds: bool,
    pub proactive: bool,
    pub proactive_interval_sec: u32,
    pub diary_enabled: bool,
    pub local_context_size: u32,
    pub unload_local_when_cloud: bool,
    pub knot_corner: String,
    pub voice_name: String,
    pub google_account_email: String,
    pub keys_set: HashMap<String, bool>,
    pub models: HashMap<String, ProviderModels>,
}

impl ProfileSettings {
    pub fn to_public(&self, profile_id: &str, profile_name: &str) -> PublicProfileSettings {
        let mut keys_set = HashMap::new();
        keys_set.insert("gemini".into(), !self.api_keys.gemini.trim().is_empty());
        keys_set.insert("openai".into(), !self.api_keys.openai.trim().is_empty());
        keys_set.insert("anthropic".into(), !self.api_keys.anthropic.trim().is_empty());
        keys_set.insert("nvidia".into(), !self.api_keys.nvidia.trim().is_empty());
        PublicProfileSettings {
            profile_id: profile_id.to_string(),
            profile_name: profile_name.to_string(),
            provider: self.provider.clone(),
            smart: self.smart,
            always_alive: self.always_alive,
            speak_replies: self.speak_replies,
            hands_enabled: self.hands_enabled,
            island_mode: self.island_mode,
            notch_mode: self.notch_mode,
            hide_from_capture: self.hide_from_capture,
            hide_dock_icon: self.hide_dock_icon,
            sounds: self.sounds,
            proactive: self.proactive,
            proactive_interval_sec: self.proactive_interval_sec.clamp(20, 180),
            diary_enabled: self.diary_enabled,
            local_context_size: self.local_context_size,
            unload_local_when_cloud: self.unload_local_when_cloud,
            knot_corner: self.knot_corner.clone(),
            voice_name: self.voice_name.clone(),
            google_account_email: self.google_account_email.clone(),
            keys_set,
            models: self.models.clone(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UserProfile {
    pub id: String,
    pub name: String,
    pub email: String,
    pub active: bool,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryFact {
    pub id: String,
    pub key: String,
    pub value: String,
    pub sensitive: bool,
    pub source: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiaryEntry {
    pub id: String,
    pub kind: String,
    pub text: String,
    pub app: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReminderItem {
    pub id: String,
    pub kind: String,
    pub title: String,
    pub due_epoch_ms: i64,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HistoryItem {
    pub id: String,
    pub channel: String,
    pub user_text: String,
    pub assistant_text: String,
    pub provider: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActivityItem {
    pub id: String,
    pub feature: String,
    pub provider: String,
    pub outcome: String,
    pub latency_ms: i64,
    pub note: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchedFolder {
    pub id: String,
    pub path: String,
    pub label: String,
    pub enabled: bool,
    pub created_at: String,
}

pub fn looks_sensitive(key: &str, value: &str) -> bool {
    let combined = format!("{} {}", key.to_lowercase(), value.to_lowercase());
    let needles = [
        "passport",
        "social security",
        "ssn",
        "card number",
        "credit card",
        "debit card",
        "cvv",
        "cvc",
        "routing",
        "account number",
        "iban",
        "password",
        "passcode",
        "pin",
        "driver license",
        "tax id",
        "sk-",
        "aiza",
        "nvapi-",
    ];
    if needles.iter().any(|n| combined.contains(n)) {
        return true;
    }
    let digits: String = value.chars().filter(|c| c.is_ascii_digit()).collect();
    digits.len() >= 13 && digits.len() <= 19
}

pub fn mask_value(value: &str) -> String {
    let chars: Vec<char> = value.chars().collect();
    if chars.len() > 4 {
        let tail: String = chars[chars.len() - 4..].iter().collect();
        format!("•••• {tail}")
    } else {
        "••••".to_string()
    }
}

pub struct Storage {
    conn: Mutex<Connection>,
}

impl Storage {
    pub fn open(db_path: &Path) -> Result<Self, String> {
        if let Some(parent) = db_path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("create db dir: {e}"))?;
        }
        let conn = Connection::open(db_path).map_err(|e| format!("open sqlite: {e}"))?;
        let _ = fs::set_permissions(db_path, fs::Permissions::from_mode(0o600));
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA busy_timeout = 5000;

            CREATE TABLE IF NOT EXISTS profiles (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                email TEXT NOT NULL DEFAULT '',
                settings_json TEXT NOT NULL,
                active INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS memories (
                id TEXT PRIMARY KEY,
                profile_id TEXT NOT NULL,
                fact_key TEXT NOT NULL,
                fact_value TEXT NOT NULL,
                sensitive INTEGER NOT NULL DEFAULT 0,
                source TEXT NOT NULL DEFAULT 'you',
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS diary (
                id TEXT PRIMARY KEY,
                profile_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                text TEXT NOT NULL,
                app TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS reminders (
                id TEXT PRIMARY KEY,
                profile_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                due_epoch_ms INTEGER NOT NULL,
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS history (
                id TEXT PRIMARY KEY,
                profile_id TEXT NOT NULL,
                channel TEXT NOT NULL,
                user_text TEXT NOT NULL,
                assistant_text TEXT NOT NULL,
                provider TEXT NOT NULL,
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS activity (
                id TEXT PRIMARY KEY,
                profile_id TEXT NOT NULL,
                feature TEXT NOT NULL,
                provider TEXT NOT NULL,
                outcome TEXT NOT NULL,
                latency_ms INTEGER NOT NULL DEFAULT 0,
                note TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS folders (
                id TEXT PRIMARY KEY,
                profile_id TEXT NOT NULL,
                path TEXT NOT NULL,
                label TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL
            );
            ",
        )
        .map_err(|e| format!("init schema: {e}"))?;

        let storage = Self {
            conn: Mutex::new(conn),
        };
        storage.ensure_default_profile()?;
        Ok(storage)
    }

    fn ensure_default_profile(&self) -> Result<(), String> {
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM profiles", [], |r| r.get(0))
            .map_err(|e| format!("count profiles: {e}"))?;
        if count == 0 {
            let id = "default".to_string();
            let now = Utc::now().to_rfc3339();
            let settings_json =
                serde_json::to_string(&ProfileSettings::default()).map_err(|e| e.to_string())?;
            conn.execute(
                "INSERT INTO profiles (id, name, email, settings_json, active, created_at) VALUES (?1, ?2, '', ?3, 1, ?4)",
                params![id, "Default Profile", settings_json, now],
            )
            .map_err(|e| format!("insert default profile: {e}"))?;
        }
        Ok(())
    }

    pub fn active_profile(&self) -> Result<(UserProfile, ProfileSettings), String> {
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare("SELECT id, name, email, settings_json, active, created_at FROM profiles ORDER BY active DESC, created_at ASC LIMIT 1")
            .map_err(|e| e.to_string())?;
        let row = stmt
            .query_row([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)? != 0,
                    r.get::<_, String>(5)?,
                ))
            })
            .map_err(|e| format!("load active profile: {e}"))?;

        let settings: ProfileSettings =
            serde_json::from_str(&row.3).unwrap_or_else(|_| ProfileSettings::default());
        Ok((
            UserProfile {
                id: row.0,
                name: row.1,
                email: row.2,
                active: row.4,
                created_at: row.5,
            },
            settings,
        ))
    }

    pub fn list_profiles(&self) -> Result<Vec<UserProfile>, String> {
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare("SELECT id, name, email, active, created_at FROM profiles ORDER BY active DESC, created_at ASC")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |r| {
                Ok(UserProfile {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    email: r.get(2)?,
                    active: r.get::<_, i64>(3)? != 0,
                    created_at: r.get(4)?,
                })
            })
            .map_err(|e| e.to_string())?;
        Ok(rows.flatten().collect())
    }

    pub fn create_profile(&self, name: &str, email: &str) -> Result<UserProfile, String> {
        let clean_name = name.trim();
        if clean_name.is_empty() {
            return Err("Profile name cannot be empty.".into());
        }
        let id = Uuid::new_v4().simple().to_string()[..10].to_string();
        let now = Utc::now().to_rfc3339();
        let mut settings = ProfileSettings::default();
        settings.google_account_email = email.trim().to_string();
        let settings_json = serde_json::to_string(&settings).map_err(|e| e.to_string())?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute("UPDATE profiles SET active = 0", [])
            .map_err(|e| e.to_string())?;
        conn.execute(
            "INSERT INTO profiles (id, name, email, settings_json, active, created_at) VALUES (?1, ?2, ?3, ?4, 1, ?5)",
            params![id, clean_name, email.trim(), settings_json, now],
        )
        .map_err(|e| e.to_string())?;
        Ok(UserProfile {
            id,
            name: clean_name.to_string(),
            email: email.trim().to_string(),
            active: true,
            created_at: now,
        })
    }

    pub fn select_profile(&self, profile_id: &str) -> Result<UserProfile, String> {
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let exists: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM profiles WHERE id = ?1",
                params![profile_id],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;
        if exists == 0 {
            return Err("Profile not found.".into());
        }
        conn.execute("UPDATE profiles SET active = 0", [])
            .map_err(|e| e.to_string())?;
        conn.execute(
            "UPDATE profiles SET active = 1 WHERE id = ?1",
            params![profile_id],
        )
        .map_err(|e| e.to_string())?;
        drop(conn);
        Ok(self.active_profile()?.0)
    }

    pub fn save_active_settings(&self, settings: &ProfileSettings) -> Result<(), String> {
        let (prof, _) = self.active_profile()?;
        let json = serde_json::to_string(settings).map_err(|e| e.to_string())?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute(
            "UPDATE profiles SET settings_json = ?1, email = ?2 WHERE id = ?3",
            params![json, settings.google_account_email, prof.id],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn add_memory(&self, key: &str, value: &str, source: &str) -> Result<MemoryFact, String> {
        let (prof, _) = self.active_profile()?;
        let clean_key = if key.trim().is_empty() { "note" } else { key.trim() };
        let clean_val = value.trim();
        if clean_val.is_empty() {
            return Err("Memory value cannot be empty.".into());
        }
        let sensitive = looks_sensitive(clean_key, clean_val);
        let stored_val = if sensitive {
            mask_value(clean_val)
        } else {
            clean_val.to_string()
        };
        let id = Uuid::new_v4().simple().to_string()[..10].to_string();
        let now = Utc::now().to_rfc3339();
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute(
            "INSERT INTO memories (id, profile_id, fact_key, fact_value, sensitive, source, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![id, prof.id, clean_key, stored_val, sensitive as i64, source, now],
        )
        .map_err(|e| e.to_string())?;
        Ok(MemoryFact {
            id,
            key: clean_key.to_string(),
            value: stored_val,
            sensitive,
            source: source.to_string(),
            created_at: now,
        })
    }

    pub fn list_memories(&self) -> Result<Vec<MemoryFact>, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare("SELECT id, fact_key, fact_value, sensitive, source, created_at FROM memories WHERE profile_id = ?1 ORDER BY created_at DESC LIMIT 200")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![prof.id], |r| {
                Ok(MemoryFact {
                    id: r.get(0)?,
                    key: r.get(1)?,
                    value: r.get(2)?,
                    sensitive: r.get::<_, i64>(3)? != 0,
                    source: r.get(4)?,
                    created_at: r.get(5)?,
                })
            })
            .map_err(|e| e.to_string())?;
        Ok(rows.flatten().collect())
    }

    pub fn delete_memory(&self, id: &str) -> Result<bool, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let changed = conn
            .execute(
                "DELETE FROM memories WHERE id = ?1 AND profile_id = ?2",
                params![id, prof.id],
            )
            .map_err(|e| e.to_string())?;
        Ok(changed > 0)
    }

    pub fn add_history(
        &self,
        channel: &str,
        user_text: &str,
        assistant_text: &str,
        provider: &str,
    ) -> Result<HistoryItem, String> {
        let (prof, _) = self.active_profile()?;
        let id = Uuid::new_v4().simple().to_string()[..10].to_string();
        let now = Utc::now().to_rfc3339();
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute(
            "INSERT INTO history (id, profile_id, channel, user_text, assistant_text, provider, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![id, prof.id, channel, user_text, assistant_text, provider, now],
        )
        .map_err(|e| e.to_string())?;
        Ok(HistoryItem {
            id,
            channel: channel.to_string(),
            user_text: user_text.to_string(),
            assistant_text: assistant_text.to_string(),
            provider: provider.to_string(),
            created_at: now,
        })
    }

    pub fn list_history(&self, query: &str) -> Result<Vec<HistoryItem>, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let q = query.trim().to_lowercase();
        let mut stmt = conn
            .prepare("SELECT id, channel, user_text, assistant_text, provider, created_at FROM history WHERE profile_id = ?1 ORDER BY created_at DESC LIMIT 200")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![prof.id], |r| {
                Ok(HistoryItem {
                    id: r.get(0)?,
                    channel: r.get(1)?,
                    user_text: r.get(2)?,
                    assistant_text: r.get(3)?,
                    provider: r.get(4)?,
                    created_at: r.get(5)?,
                })
            })
            .map_err(|e| e.to_string())?;
        let items: Vec<HistoryItem> = rows
            .flatten()
            .filter(|h| {
                q.is_empty()
                    || h.user_text.to_lowercase().contains(&q)
                    || h.assistant_text.to_lowercase().contains(&q)
            })
            .collect();
        Ok(items)
    }

    pub fn add_diary(&self, kind: &str, text: &str, app: &str) -> Result<DiaryEntry, String> {
        let (prof, settings) = self.active_profile()?;
        if !settings.diary_enabled || looks_sensitive("diary", text) {
            return Ok(DiaryEntry {
                id: String::new(),
                kind: kind.into(),
                text: String::new(),
                app: app.into(),
                created_at: Utc::now().to_rfc3339(),
            });
        }
        let id = Uuid::new_v4().simple().to_string()[..10].to_string();
        let now = Utc::now().to_rfc3339();
        let clipped: String = text.chars().take(200).collect();
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute(
            "INSERT INTO diary (id, profile_id, kind, text, app, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![id, prof.id, kind, clipped, app, now],
        )
        .map_err(|e| e.to_string())?;
        Ok(DiaryEntry {
            id,
            kind: kind.into(),
            text: clipped,
            app: app.into(),
            created_at: now,
        })
    }

    pub fn list_diary(&self) -> Result<Vec<DiaryEntry>, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare("SELECT id, kind, text, app, created_at FROM diary WHERE profile_id = ?1 ORDER BY created_at DESC LIMIT 200")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![prof.id], |r| {
                Ok(DiaryEntry {
                    id: r.get(0)?,
                    kind: r.get(1)?,
                    text: r.get(2)?,
                    app: r.get(3)?,
                    created_at: r.get(4)?,
                })
            })
            .map_err(|e| e.to_string())?;
        Ok(rows.flatten().collect())
    }

    pub fn clear_diary(&self) -> Result<(), String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute("DELETE FROM diary WHERE profile_id = ?1", params![prof.id])
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn add_reminder(&self, kind: &str, title: &str, due_epoch_ms: i64) -> Result<ReminderItem, String> {
        let (prof, _) = self.active_profile()?;
        let id = Uuid::new_v4().simple().to_string()[..10].to_string();
        let now = Utc::now().to_rfc3339();
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute(
            "INSERT INTO reminders (id, profile_id, kind, title, due_epoch_ms, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![id, prof.id, kind, title, due_epoch_ms, now],
        )
        .map_err(|e| e.to_string())?;
        Ok(ReminderItem {
            id,
            kind: kind.into(),
            title: title.into(),
            due_epoch_ms,
            created_at: now,
        })
    }

    pub fn list_reminders(&self) -> Result<Vec<ReminderItem>, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare("SELECT id, kind, title, due_epoch_ms, created_at FROM reminders WHERE profile_id = ?1 ORDER BY due_epoch_ms ASC")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![prof.id], |r| {
                Ok(ReminderItem {
                    id: r.get(0)?,
                    kind: r.get(1)?,
                    title: r.get(2)?,
                    due_epoch_ms: r.get(3)?,
                    created_at: r.get(4)?,
                })
            })
            .map_err(|e| e.to_string())?;
        Ok(rows.flatten().collect())
    }

    pub fn delete_reminder(&self, id: &str) -> Result<bool, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let changed = conn
            .execute(
                "DELETE FROM reminders WHERE id = ?1 AND profile_id = ?2",
                params![id, prof.id],
            )
            .map_err(|e| e.to_string())?;
        Ok(changed > 0)
    }

    pub fn record_activity(
        &self,
        feature: &str,
        provider: &str,
        outcome: &str,
        latency_ms: i64,
        note: &str,
    ) -> Result<(), String> {
        let (prof, _) = self.active_profile()?;
        let id = Uuid::new_v4().simple().to_string()[..10].to_string();
        let now = Utc::now().to_rfc3339();
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute(
            "INSERT INTO activity (id, profile_id, feature, provider, outcome, latency_ms, note, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![id, prof.id, feature, provider, outcome, latency_ms, note, now],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn list_activity(&self) -> Result<Vec<ActivityItem>, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare("SELECT id, feature, provider, outcome, latency_ms, note, created_at FROM activity WHERE profile_id = ?1 ORDER BY created_at DESC LIMIT 80")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![prof.id], |r| {
                Ok(ActivityItem {
                    id: r.get(0)?,
                    feature: r.get(1)?,
                    provider: r.get(2)?,
                    outcome: r.get(3)?,
                    latency_ms: r.get(4)?,
                    note: r.get(5)?,
                    created_at: r.get(6)?,
                })
            })
            .map_err(|e| e.to_string())?;
        Ok(rows.flatten().collect())
    }

    pub fn add_folder(&self, path: &str, label: &str) -> Result<WatchedFolder, String> {
        let (prof, _) = self.active_profile()?;
        let id = Uuid::new_v4().simple().to_string()[..10].to_string();
        let now = Utc::now().to_rfc3339();
        let clean_label = if label.trim().is_empty() {
            Path::new(path)
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| path.to_string())
        } else {
            label.trim().to_string()
        };
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        conn.execute(
            "INSERT INTO folders (id, profile_id, path, label, enabled, created_at) VALUES (?1, ?2, ?3, ?4, 1, ?5)",
            params![id, prof.id, path.trim(), clean_label, now],
        )
        .map_err(|e| e.to_string())?;
        Ok(WatchedFolder {
            id,
            path: path.trim().to_string(),
            label: clean_label,
            enabled: true,
            created_at: now,
        })
    }

    pub fn list_folders(&self) -> Result<Vec<WatchedFolder>, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare("SELECT id, path, label, enabled, created_at FROM folders WHERE profile_id = ?1 ORDER BY created_at DESC")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![prof.id], |r| {
                Ok(WatchedFolder {
                    id: r.get(0)?,
                    path: r.get(1)?,
                    label: r.get(2)?,
                    enabled: r.get::<_, i64>(3)? != 0,
                    created_at: r.get(4)?,
                })
            })
            .map_err(|e| e.to_string())?;
        Ok(rows.flatten().collect())
    }

    pub fn delete_folder(&self, id: &str) -> Result<bool, String> {
        let (prof, _) = self.active_profile()?;
        let conn = self.conn.lock().map_err(|_| "db lock poisoned".to_string())?;
        let changed = conn
            .execute(
                "DELETE FROM folders WHERE id = ?1 AND profile_id = ?2",
                params![id, prof.id],
            )
            .map_err(|e| e.to_string())?;
        Ok(changed > 0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn profile_and_sensitive_memory_masking() {
        let dir = tempdir().unwrap();
        let db = Storage::open(&dir.path().join("dash.db")).unwrap();
        let (prof, settings) = db.active_profile().unwrap();
        assert_eq!(prof.id, "default");
        assert_eq!(settings.provider, "local");
        assert!(settings.hide_dock_icon);
        assert_eq!(settings.proactive_interval_sec, 40);

        let fact = db.add_memory("note", "my password is supersecret123", "you").unwrap();
        assert!(fact.sensitive);
        assert!(!fact.value.contains("supersecret123"));

        let work = db.create_profile("Work", "work@example.com").unwrap();
        assert!(work.active);
        let (active_now, _) = db.active_profile().unwrap();
        assert_eq!(active_now.id, work.id);
    }
}
