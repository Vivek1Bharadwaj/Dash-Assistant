mod fs_readonly;
mod llama;
mod providers;
mod storage;
mod tls;

use axum::{
    extract::{Path as AxumPath, Request, State},
    http::{HeaderMap, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response, Sse},
    routing::{delete, get, post},
    Json, Router,
};
use axum::response::sse::Event;
use llama::LlamaRunner;
use providers::{complete_chat, stream_chat_sse, ChatCompletionRequest, ChatMessage};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use storage::Storage;
use tokio::sync::mpsc;
use tokio_stream::wrappers::ReceiverStream;
use tokio_stream::StreamExt;

#[derive(Clone)]
struct AppState {
    ipc_token: String,
    storage: Arc<Storage>,
    llama: Arc<LlamaRunner>,
    local_client: reqwest::Client,
    cloud_client: reqwest::Client,
}

#[derive(Debug, Deserialize)]
struct SettingsPatch {
    provider: Option<String>,
    smart: Option<bool>,
    always_alive: Option<bool>,
    speak_replies: Option<bool>,
    hands_enabled: Option<bool>,
    island_mode: Option<bool>,
    notch_mode: Option<bool>,
    hide_from_capture: Option<bool>,
    hide_dock_icon: Option<bool>,
    sounds: Option<bool>,
    proactive: Option<bool>,
    proactive_interval_sec: Option<u32>,
    diary_enabled: Option<bool>,
    local_context_size: Option<u32>,
    unload_local_when_cloud: Option<bool>,
    knot_corner: Option<String>,
    voice_name: Option<String>,
    google_account_email: Option<String>,
    api_keys: Option<HashMap<String, String>>,
    models: Option<HashMap<String, storage::ProviderModels>>,
}

#[derive(Debug, Deserialize)]
struct KeyTestRequest {
    provider: String,
}

#[derive(Debug, Deserialize)]
struct CreateProfileRequest {
    name: String,
    #[serde(default)]
    email: String,
}

#[derive(Debug, Deserialize)]
struct SelectProfileRequest {
    profile_id: String,
}

#[derive(Debug, Deserialize)]
struct AddMemoryRequest {
    #[serde(default)]
    key: String,
    value: String,
    #[serde(default = "default_source")]
    source: String,
}

fn default_source() -> String {
    "you".to_string()
}

#[derive(Debug, Deserialize)]
struct AddHistoryRequest {
    channel: String,
    user_text: String,
    assistant_text: String,
    provider: String,
}

#[derive(Debug, Deserialize)]
struct AddDiaryRequest {
    kind: String,
    text: String,
    #[serde(default)]
    app: String,
}

#[derive(Debug, Deserialize)]
struct AddReminderRequest {
    kind: String,
    title: String,
    due_epoch_ms: i64,
}

#[derive(Debug, Deserialize)]
struct AddFolderRequest {
    path: String,
    #[serde(default)]
    label: String,
}

#[derive(Debug, Deserialize)]
struct FsListRequest {
    #[serde(default)]
    path: String,
    #[serde(default = "default_limit")]
    limit: usize,
}

fn default_limit() -> usize {
    120
}

#[derive(Debug, Deserialize)]
struct FsSearchRequest {
    query: String,
    #[serde(default)]
    root: Option<String>,
    #[serde(default = "default_search_limit")]
    max_results: usize,
}

fn default_search_limit() -> usize {
    12
}

#[derive(Debug, Deserialize)]
struct FsReadRequest {
    path: String,
    #[serde(default)]
    offset: u64,
    #[serde(default)]
    max_bytes: Option<usize>,
}

#[derive(Debug, Serialize)]
struct KeyTestResult {
    ok: bool,
    ms: u128,
    error: String,
}

async fn auth_middleware(
    State(state): State<AppState>,
    headers: HeaderMap,
    request: Request,
    next: Next,
) -> Result<Response, StatusCode> {
    if !state.ipc_token.is_empty() {
        let supplied = headers
            .get("x-ipc-token")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("");
        if !constant_time_eq(supplied.as_bytes(), state.ipc_token.as_bytes()) {
            return Err(StatusCode::UNAUTHORIZED);
        }
    }
    Ok(next.run(request).await)
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

async fn health(State(state): State<AppState>) -> impl IntoResponse {
    let model = state.llama.status().await;
    let active = state.storage.active_profile();
    match active {
        Ok((prof, settings)) => Json(json!({
            "status": "ok",
            "protocol": "https",
            "profile": prof,
            "provider": settings.provider,
            "model": model
        }))
        .into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn get_settings(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.active_profile() {
        Ok((prof, settings)) => Json(settings.to_public(&prof.id, &prof.name)).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn patch_settings(
    State(state): State<AppState>,
    Json(patch): Json<SettingsPatch>,
) -> impl IntoResponse {
    let (prof, mut s) = match state.storage.active_profile() {
        Ok(x) => x,
        Err(e) => return (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    };
    if let Some(p) = patch.provider {
        if ["local", "gemini", "openai", "anthropic", "nvidia"].contains(&p.as_str()) {
            s.provider = p;
        }
    }
    if let Some(v) = patch.smart { s.smart = v; }
    if let Some(v) = patch.always_alive { s.always_alive = v; }
    if let Some(v) = patch.speak_replies { s.speak_replies = v; }
    if let Some(v) = patch.hands_enabled { s.hands_enabled = v; }
    if let Some(v) = patch.island_mode { s.island_mode = v; }
    if let Some(v) = patch.notch_mode { s.notch_mode = v; }
    if let Some(v) = patch.hide_from_capture { s.hide_from_capture = v; }
    if let Some(v) = patch.hide_dock_icon { s.hide_dock_icon = v; }
    if let Some(v) = patch.sounds { s.sounds = v; }
    if let Some(v) = patch.proactive { s.proactive = v; }
    if let Some(v) = patch.proactive_interval_sec { s.proactive_interval_sec = v.clamp(20, 180); }
    if let Some(v) = patch.diary_enabled { s.diary_enabled = v; }
    if let Some(v) = patch.local_context_size { s.local_context_size = v.clamp(2048, 8192); }
    if let Some(v) = patch.unload_local_when_cloud { s.unload_local_when_cloud = v; }
    if let Some(v) = patch.knot_corner {
        if ["tl", "tr", "bl", "br"].contains(&v.as_str()) {
            s.knot_corner = v;
        }
    }
    if let Some(v) = patch.voice_name { s.voice_name = v; }
    if let Some(v) = patch.google_account_email { s.google_account_email = v.trim().to_string(); }
    if let Some(keys) = patch.api_keys {
        if let Some(v) = keys.get("gemini") { s.api_keys.gemini = v.trim().to_string(); }
        if let Some(v) = keys.get("openai") { s.api_keys.openai = v.trim().to_string(); }
        if let Some(v) = keys.get("anthropic") { s.api_keys.anthropic = v.trim().to_string(); }
        if let Some(v) = keys.get("nvidia") { s.api_keys.nvidia = v.trim().to_string(); }
    }
    if let Some(models) = patch.models {
        for (k, v) in models {
            s.models.insert(k, v);
        }
    }

    if s.provider != "local" && s.unload_local_when_cloud {
        state.llama.unload().await;
    }

    if let Err(e) = state.storage.save_active_settings(&s) {
        return (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response();
    }
    Json(s.to_public(&prof.id, &prof.name)).into_response()
}

async fn test_key(
    State(state): State<AppState>,
    Json(req): Json<KeyTestRequest>,
) -> impl IntoResponse {
    let (_, settings) = match state.storage.active_profile() {
        Ok(x) => x,
        Err(e) => return (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    };
    let t0 = std::time::Instant::now();
    let ping = ChatCompletionRequest {
        provider: Some(req.provider.clone()),
        model: None,
        messages: vec![
            ChatMessage {
                role: "system".into(),
                content: Value::String("Reply with OK.".into()),
                tool_calls: None,
                tool_call_id: None,
                name: None,
            },
            ChatMessage {
                role: "user".into(),
                content: Value::String("ping".into()),
                tool_calls: None,
                tool_call_id: None,
                name: None,
            },
        ],
        tools: None,
        stream: Some(false),
        max_tokens: Some(16),
        temperature: Some(0.0),
        image_data_url: None,
        json_mode: None,
    };
    match complete_chat(
        &ping,
        &settings,
        &state.llama,
        &state.local_client,
        &state.cloud_client,
    )
    .await
    {
        Ok(_) => Json(KeyTestResult {
            ok: true,
            ms: t0.elapsed().as_millis(),
            error: String::new(),
        })
        .into_response(),
        Err(err) => Json(KeyTestResult {
            ok: false,
            ms: t0.elapsed().as_millis(),
            error: err,
        })
        .into_response(),
    }
}

async fn chat_completions(
    State(state): State<AppState>,
    Json(req): Json<ChatCompletionRequest>,
) -> Response {
    let (_, settings) = match state.storage.active_profile() {
        Ok(x) => x,
        Err(e) => return (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    };

    if req.stream == Some(true) {
        let active_provider = req
            .provider
            .clone()
            .unwrap_or_else(|| settings.provider.clone());
        if active_provider.eq_ignore_ascii_case("local") {
            state.llama.mark_used().await;
        }
        let (tx, rx) = mpsc::channel::<Result<String, std::convert::Infallible>>(64);
        let llama = state.llama.clone();
        let local_client = state.local_client.clone();
        let cloud_client = state.cloud_client.clone();
        tokio::spawn(async move {
            stream_chat_sse(req, settings, llama, local_client, cloud_client, tx).await;
        });
        let stream = ReceiverStream::new(rx).map(|item| {
            let text = item.unwrap_or_default();
            let clean = text.trim_start_matches("data: ").trim();
            Ok::<Event, std::convert::Infallible>(Event::default().data(clean))
        });
        return Sse::new(stream).into_response();
    }

    let t0 = std::time::Instant::now();
    let active_provider = req
        .provider
        .clone()
        .unwrap_or_else(|| settings.provider.clone());
    if active_provider.eq_ignore_ascii_case("local") {
        state.llama.mark_used().await;
    }
    match complete_chat(
        &req,
        &settings,
        &state.llama,
        &state.local_client,
        &state.cloud_client,
    )
    .await
    {
        Ok(val) => {
            let _ = state.storage.record_activity(
                "ask",
                &active_provider,
                "ok",
                t0.elapsed().as_millis() as i64,
                "",
            );
            Json(val).into_response()
        }
        Err(err) => {
            let _ = state.storage.record_activity(
                "ask",
                &active_provider,
                "error",
                t0.elapsed().as_millis() as i64,
                &err,
            );
            (StatusCode::BAD_GATEWAY, Json(json!({ "error": { "message": err } }))).into_response()
        }
    }
}

async fn model_status(State(state): State<AppState>) -> impl IntoResponse {
    Json(state.llama.status().await)
}

async fn model_ensure(State(state): State<AppState>) -> impl IntoResponse {
    let llama = state.llama.clone();
    let (_, settings) = match state.storage.active_profile() {
        Ok(x) => x,
        Err(e) => return (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    };
    if !llama.is_model_installed() {
        tokio::spawn(async move {
            if llama.download_model_if_missing().await.is_ok() {
                let _ = llama.ensure_running(settings.local_context_size).await;
            }
        });
        return Json(json!({ "started": true, "message": "Downloading Qwen 3.5 4B (4-bit) over HTTPS in background." })).into_response();
    }
    match llama.ensure_running(settings.local_context_size).await {
        Ok(url) => Json(json!({ "running": true, "local_https_url": url })).into_response(),
        Err(e) => (StatusCode::BAD_GATEWAY, Json(json!({ "error": e }))).into_response(),
    }
}

async fn model_unload(State(state): State<AppState>) -> impl IntoResponse {
    state.llama.unload().await;
    Json(state.llama.status().await)
}

async fn list_profiles(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.list_profiles() {
        Ok(list) => Json(list).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn create_profile(
    State(state): State<AppState>,
    Json(req): Json<CreateProfileRequest>,
) -> impl IntoResponse {
    match state.storage.create_profile(&req.name, &req.email) {
        Ok(p) => Json(p).into_response(),
        Err(e) => (StatusCode::BAD_REQUEST, Json(json!({ "error": e }))).into_response(),
    }
}

async fn select_profile(
    State(state): State<AppState>,
    Json(req): Json<SelectProfileRequest>,
) -> impl IntoResponse {
    match state.storage.select_profile(&req.profile_id) {
        Ok(p) => Json(p).into_response(),
        Err(e) => (StatusCode::NOT_FOUND, Json(json!({ "error": e }))).into_response(),
    }
}

async fn list_memories(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.list_memories() {
        Ok(list) => Json(list).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn add_memory(
    State(state): State<AppState>,
    Json(req): Json<AddMemoryRequest>,
) -> impl IntoResponse {
    match state.storage.add_memory(&req.key, &req.value, &req.source) {
        Ok(item) => Json(item).into_response(),
        Err(e) => (StatusCode::BAD_REQUEST, Json(json!({ "error": e }))).into_response(),
    }
}

async fn delete_memory(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> impl IntoResponse {
    match state.storage.delete_memory(&id) {
        Ok(ok) => Json(json!({ "deleted": ok })).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn list_history(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.list_history("") {
        Ok(items) => Json(items).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn add_history(
    State(state): State<AppState>,
    Json(req): Json<AddHistoryRequest>,
) -> impl IntoResponse {
    match state
        .storage
        .add_history(&req.channel, &req.user_text, &req.assistant_text, &req.provider)
    {
        Ok(item) => Json(item).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn list_diary(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.list_diary() {
        Ok(items) => Json(items).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn add_diary(
    State(state): State<AppState>,
    Json(req): Json<AddDiaryRequest>,
) -> impl IntoResponse {
    match state.storage.add_diary(&req.kind, &req.text, &req.app) {
        Ok(item) => Json(item).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn clear_diary(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.clear_diary() {
        Ok(()) => Json(json!({ "ok": true })).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn list_reminders(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.list_reminders() {
        Ok(items) => Json(items).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn add_reminder(
    State(state): State<AppState>,
    Json(req): Json<AddReminderRequest>,
) -> impl IntoResponse {
    match state
        .storage
        .add_reminder(&req.kind, &req.title, req.due_epoch_ms)
    {
        Ok(item) => Json(item).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn delete_reminder(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> impl IntoResponse {
    match state.storage.delete_reminder(&id) {
        Ok(ok) => Json(json!({ "deleted": ok })).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn list_activity(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.list_activity() {
        Ok(items) => Json(items).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn list_folders(State(state): State<AppState>) -> impl IntoResponse {
    match state.storage.list_folders() {
        Ok(items) => Json(items).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn add_folder(
    State(state): State<AppState>,
    Json(req): Json<AddFolderRequest>,
) -> impl IntoResponse {
    match state.storage.add_folder(&req.path, &req.label) {
        Ok(item) => Json(item).into_response(),
        Err(e) => (StatusCode::BAD_REQUEST, Json(json!({ "error": e }))).into_response(),
    }
}

async fn delete_folder(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> impl IntoResponse {
    match state.storage.delete_folder(&id) {
        Ok(ok) => Json(json!({ "deleted": ok })).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(json!({ "error": e }))).into_response(),
    }
}

async fn fs_list(Json(req): Json<FsListRequest>) -> impl IntoResponse {
    match fs_readonly::list_directory(&req.path, req.limit) {
        Ok(entries) => Json(json!({ "entries": entries })).into_response(),
        Err(e) => (StatusCode::FORBIDDEN, Json(json!({ "error": e }))).into_response(),
    }
}

async fn fs_search(Json(req): Json<FsSearchRequest>) -> impl IntoResponse {
    match fs_readonly::search_files(&req.query, req.root.as_deref(), req.max_results) {
        Ok(entries) => Json(json!({ "entries": entries })).into_response(),
        Err(e) => (StatusCode::BAD_REQUEST, Json(json!({ "error": e }))).into_response(),
    }
}

async fn fs_read(Json(req): Json<FsReadRequest>) -> impl IntoResponse {
    match fs_readonly::read_file_readonly_at(&req.path, req.offset, req.max_bytes) {
        Ok(res) => Json(res).into_response(),
        Err(e) => (StatusCode::FORBIDDEN, Json(json!({ "error": e }))).into_response(),
    }
}

fn arg_value(args: &[String], flag: &str) -> Option<String> {
    args.iter()
        .position(|a| a == flag)
        .and_then(|i| args.get(i + 1))
        .cloned()
}

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

fn parent_is_alive(expected_ppid: u32) -> bool {
    let current_ppid = std::os::unix::process::parent_id();
    if current_ppid != expected_ppid {
        return false;
    }
    unsafe { kill(expected_ppid as i32, 0) == 0 }
}

#[tokio::main]
async fn main() {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    let args: Vec<String> = std::env::args().collect();
    let port: u16 = arg_value(&args, "--port")
        .and_then(|s| s.parse().ok())
        .unwrap_or(18422);
    let parent_pid: Option<u32> = arg_value(&args, "--parent-pid").and_then(|s| s.parse().ok());
    let data_dir = arg_value(&args, "--data-dir")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            dirs::data_dir()
                .unwrap_or_else(|| PathBuf::from("/tmp"))
                .join("Dash")
        });
    let resources_dir = arg_value(&args, "--resources-dir").map(PathBuf::from);
    let ipc_token = arg_value(&args, "--ipc-token")
        .or_else(|| std::env::var("DASH_IPC_TOKEN").ok())
        .unwrap_or_default();

    let tls_bundle = tls::ensure_local_tls_cert(&data_dir.join("tls"))
        .expect("Failed to create local HTTPS certificate");
    let tls_config = tls::build_server_tls_config(&tls_bundle)
        .await
        .expect("Failed to load rustls server config");
    let local_client =
        tls::build_pinned_local_client(&tls_bundle.cert_pem).expect("local HTTPS client");
    let cloud_client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(90))
        .build()
        .expect("cloud HTTPS client");

    let storage = Arc::new(
        Storage::open(&data_dir.join("dash-core.db")).expect("Failed to open dash-core SQLite DB"),
    );
    let llama = Arc::new(LlamaRunner::new(
        data_dir.clone(),
        resources_dir,
        tls_bundle,
        local_client.clone(),
    ));

    let state = AppState {
        ipc_token,
        storage,
        llama,
        local_client,
        cloud_client,
    };

    let app = Router::new()
        .route("/health", get(health))
        .route("/v1/settings", get(get_settings).patch(patch_settings))
        .route("/v1/keys/test", post(test_key))
        .route("/v1/chat/completions", post(chat_completions))
        .route("/v1/model/status", get(model_status))
        .route("/v1/model/ensure", post(model_ensure))
        .route("/v1/model/unload", post(model_unload))
        .route("/v1/profiles", get(list_profiles).post(create_profile))
        .route("/v1/profiles/select", post(select_profile))
        .route("/v1/memory", get(list_memories).post(add_memory))
        .route("/v1/memory/:id", delete(delete_memory))
        .route("/v1/history", get(list_history).post(add_history))
        .route("/v1/diary", get(list_diary).post(add_diary).delete(clear_diary))
        .route("/v1/reminders", get(list_reminders).post(add_reminder))
        .route("/v1/reminders/:id", delete(delete_reminder))
        .route("/v1/activity", get(list_activity))
        .route("/v1/folders", get(list_folders).post(add_folder))
        .route("/v1/folders/:id", delete(delete_folder))
        .route("/v1/fs/list", post(fs_list))
        .route("/v1/fs/search", post(fs_search))
        .route("/v1/fs/read", post(fs_read))
        .layer(middleware::from_fn_with_state(state.clone(), auth_middleware))
        .with_state(state.clone());

    let shutdown_llama = state.llama.clone();
    tokio::spawn(async move {
        let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();
        let mut sigint = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt()).ok();
        let mut tick = tokio::time::interval(std::time::Duration::from_millis(800));
        loop {
            tokio::select! {
                _ = tick.tick() => {
                    if let Some(ppid) = parent_pid {
                        if !parent_is_alive(ppid) {
                            break;
                        }
                    }
                }
                _ = async {
                    match term.as_mut() {
                        Some(s) => s.recv().await,
                        None => std::future::pending::<Option<()>>().await,
                    }
                } => break,
                _ = async {
                    match sigint.as_mut() {
                        Some(s) => s.recv().await,
                        None => std::future::pending::<Option<()>>().await,
                    }
                } => break,
            }
        }
        shutdown_llama.unload().await;
        std::process::exit(0);
    });

    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    println!("READY https://{addr}");
    axum_server::bind_rustls(addr, tls_config)
        .serve(app.into_make_service())
        .await
        .expect("dash-core HTTPS server failed");
}
