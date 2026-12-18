use crate::llama::LlamaRunner;
use crate::storage::ProfileSettings;
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::Arc;
use tokio::sync::mpsc;

pub const NVIDIA_BASE_URL: &str = "https://integrate.api.nvidia.com/v1";

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ChatMessage {
    pub role: String,
    #[serde(default)]
    pub content: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_calls: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ChatCompletionRequest {
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    pub messages: Vec<ChatMessage>,
    #[serde(default)]
    pub tools: Option<Vec<Value>>,
    #[serde(default)]
    pub stream: Option<bool>,
    #[serde(default)]
    pub max_tokens: Option<u32>,
    #[serde(default)]
    pub temperature: Option<f32>,
    #[serde(default)]
    pub image_data_url: Option<String>,
    #[serde(default)]
    pub json_mode: Option<bool>,
}

pub fn scrub_keys(text: &str, settings: &ProfileSettings) -> String {
    let mut out = text.chars().take(500).collect::<String>();
    for k in [
        &settings.api_keys.gemini,
        &settings.api_keys.openai,
        &settings.api_keys.anthropic,
        &settings.api_keys.nvidia,
    ] {
        let trimmed = k.trim();
        if trimmed.len() > 6 {
            out = out.replace(trimmed, "[key]");
        }
    }
    out
}

pub fn strip_think_tags(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find("<think>") {
        out.push_str(&rest[..start]);
        if let Some(end) = rest[start + 7..].find("</think>") {
            rest = &rest[start + 7 + end + 8..];
        } else {
            rest = "";
            break;
        }
    }
    out.push_str(rest);
    out.trim().to_string()
}

pub fn resolve_model_for(settings: &ProfileSettings, provider: &str, override_model: Option<&str>) -> String {
    if let Some(m) = override_model {
        let trimmed = m.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    let tier_smart = settings.smart;
    if let Some(m) = settings.models.get(provider) {
        return if tier_smart {
            m.smart.clone()
        } else {
            m.fast.clone()
        };
    }
    match provider {
        "gemini" => if tier_smart { "gemini-3.1-pro" } else { "gemini-3.5-flash" }.into(),
        "openai" => if tier_smart { "gpt-4o" } else { "gpt-4o-mini" }.into(),
        "anthropic" => if tier_smart { "claude-sonnet-4-5" } else { "claude-haiku-4-5" }.into(),
        "nvidia" => "nvidia/nemotron-3.5-super-vl-120b-a12b".into(),
        _ => "Qwen3.5-4B-Q4_K_M".into(),
    }
}

fn build_openai_messages(messages: &[ChatMessage], image_data_url: Option<&str>, allow_vision: bool) -> Vec<Value> {
    let len = messages.len();
    messages
        .iter()
        .enumerate()
        .map(|(i, m)| {
            let is_last_user = i + 1 == len && m.role == "user";
            let mut obj = serde_json::Map::new();
            obj.insert("role".into(), Value::String(m.role.clone()));
            if is_last_user && allow_vision {
                if let Some(url) = image_data_url {
                    let text_part = m.content.as_str().unwrap_or_default().to_string();
                    obj.insert(
                        "content".into(),
                        json!([
                            { "type": "text", "text": text_part },
                            { "type": "image_url", "image_url": { "url": url } }
                        ]),
                    );
                    return Value::Object(obj);
                }
            }
            obj.insert("content".into(), m.content.clone());
            if let Some(tc) = &m.tool_calls {
                obj.insert("tool_calls".into(), tc.clone());
            }
            if let Some(id) = &m.tool_call_id {
                obj.insert("tool_call_id".into(), Value::String(id.clone()));
            }
            if let Some(name) = &m.name {
                obj.insert("name".into(), Value::String(name.clone()));
            }
            Value::Object(obj)
        })
        .collect()
}

fn split_data_url(data_url: &str) -> Option<(String, String)> {
    let rest = data_url.strip_prefix("data:")?;
    let (meta, b64) = rest.split_once(";base64,")?;
    Some((meta.to_string(), b64.to_string()))
}

pub async fn complete_chat(
    req: &ChatCompletionRequest,
    settings: &ProfileSettings,
    llama: &Arc<LlamaRunner>,
    local_client: &reqwest::Client,
    cloud_client: &reqwest::Client,
) -> Result<Value, String> {
    let provider = req
        .provider
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(&settings.provider)
        .to_lowercase();

    if provider != "local" && settings.unload_local_when_cloud {
        llama.unload().await;
    }

    let model = resolve_model_for(settings, &provider, req.model.as_deref());
    let max_tokens = req.max_tokens.unwrap_or(1024);
    let temp = req.temperature.unwrap_or(0.3);

    match provider.as_str() {
        "local" => {
            let _permit = llama
                .inference_lock
                .acquire()
                .await
                .map_err(|_| "Inference lock closed".to_string())?;
            let msgs = build_openai_messages(&req.messages, None, false);
            let mut body = json!({
                "model": model,
                "messages": msgs,
                "stream": false,
                "cache_prompt": true,
                "max_tokens": max_tokens.min(1024),
                "temperature": temp
            });
            if let Some(tools) = &req.tools {
                if !tools.is_empty() {
                    body["tools"] = Value::Array(tools.clone());
                }
            }
            if req.json_mode == Some(true) {
                body["response_format"] = json!({ "type": "json_object" });
            }

            let mut base = llama.ensure_running(settings.local_context_size).await?;
            let resp = match local_client
                .post(format!("{base}/v1/chat/completions"))
                .json(&body)
                .send()
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    // Recover once if llama-server died unexpectedly right before or during inference.
                    llama.unload().await;
                    base = llama.ensure_running(settings.local_context_size).await?;
                    local_client
                        .post(format!("{base}/v1/chat/completions"))
                        .json(&body)
                        .send()
                        .await
                        .map_err(|e| format!("Local HTTPS request failed: {e}"))?
                }
            };
            let status = resp.status();
            let raw_text = resp.text().await.unwrap_or_default();
            if !status.is_success() {
                return Err(format!("Local model error ({status}): {raw_text}"));
            }
            let val: Value = serde_json::from_str(&raw_text)
                .map_err(|e| format!("Local JSON parse error: {e}"))?;
            Ok(normalize_openai_response(val, "local"))
        }
        "openai" | "nvidia" => {
            let (api_key, base_url) = if provider == "openai" {
                (settings.api_keys.openai.trim(), "https://api.openai.com/v1")
            } else {
                (settings.api_keys.nvidia.trim(), NVIDIA_BASE_URL)
            };
            if api_key.is_empty() {
                return Err(format!("No API key set for {provider}. Add it in Settings."));
            }
            let msgs = build_openai_messages(&req.messages, req.image_data_url.as_deref(), true);
            let mut body = json!({
                "model": model,
                "messages": msgs,
                "stream": false,
                "max_tokens": max_tokens,
                "temperature": temp
            });
            if provider == "nvidia" && model.to_lowercase().contains("nemotron") {
                body["reasoning_effort"] = Value::String("none".into());
            }
            if let Some(tools) = &req.tools {
                if !tools.is_empty() {
                    body["tools"] = Value::Array(tools.clone());
                }
            }
            let resp = cloud_client
                .post(format!("{base_url}/chat/completions"))
                .bearer_auth(api_key)
                .json(&body)
                .send()
                .await
                .map_err(|e| scrub_keys(&format!("{provider} connection failed: {e}"), settings))?;
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            if !status.is_success() {
                return Err(scrub_keys(
                    &format!("{provider} HTTP {}: {text}", status.as_u16()),
                    settings,
                ));
            }
            let val: Value =
                serde_json::from_str(&text).map_err(|e| format!("{provider} JSON error: {e}"))?;
            Ok(normalize_openai_response(val, &provider))
        }
        "gemini" => {
            let api_key = settings.api_keys.gemini.trim();
            if api_key.is_empty() {
                return Err("No API key set for Gemini. Add a free key in Settings.".into());
            }
            complete_gemini(req, api_key, &model, max_tokens, temp, cloud_client, settings).await
        }
        "anthropic" => {
            let api_key = settings.api_keys.anthropic.trim();
            if api_key.is_empty() {
                return Err("No API key set for Claude (Anthropic). Add it in Settings.".into());
            }
            complete_anthropic(req, api_key, &model, max_tokens, temp, cloud_client, settings).await
        }
        other => Err(format!("Unknown provider: {other}")),
    }
}

pub async fn stream_chat_sse(
    req: ChatCompletionRequest,
    settings: ProfileSettings,
    llama: Arc<LlamaRunner>,
    local_client: reqwest::Client,
    cloud_client: reqwest::Client,
    tx: mpsc::Sender<Result<String, std::convert::Infallible>>,
) {
    let provider = req
        .provider
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(&settings.provider)
        .to_lowercase();

    if provider != "local" && settings.unload_local_when_cloud {
        llama.unload().await;
    }

    if provider == "local" {
        let permit = match llama.inference_lock.acquire().await {
            Ok(p) => p,
            Err(_) => {
                let _ = tx.send(Ok(sse_error("Inference lock closed"))).await;
                return;
            }
        };
        let base = match llama.ensure_running(settings.local_context_size).await {
            Ok(b) => b,
            Err(e) => {
                let _ = tx.send(Ok(sse_error(&e))).await;
                return;
            }
        };
        let model = resolve_model_for(&settings, "local", req.model.as_deref());
        let msgs = build_openai_messages(&req.messages, None, false);
        let mut body = json!({
            "model": model,
            "messages": msgs,
            "stream": true,
            "cache_prompt": true,
            "max_tokens": req.max_tokens.unwrap_or(1024).min(1024),
            "temperature": req.temperature.unwrap_or(0.3)
        });
        if let Some(tools) = &req.tools {
            if !tools.is_empty() {
                body["tools"] = Value::Array(tools.clone());
            }
        }
        let resp = match local_client
            .post(format!("{base}/v1/chat/completions"))
            .json(&body)
            .send()
            .await
        {
            Ok(r) => r,
            Err(e) => {
                let _ = tx.send(Ok(sse_error(&format!("Local stream failed: {e}")))).await;
                return;
            }
        };
        if !resp.status().is_success() {
            let txt = resp.text().await.unwrap_or_default();
            let _ = tx.send(Ok(sse_error(&txt))).await;
            return;
        }
        forward_raw_sse(resp, tx).await;
        drop(permit);
        return;
    }

    if provider == "openai" || provider == "nvidia" {
        let (api_key, base_url) = if provider == "openai" {
            (settings.api_keys.openai.trim(), "https://api.openai.com/v1")
        } else {
            (settings.api_keys.nvidia.trim(), NVIDIA_BASE_URL)
        };
        if api_key.is_empty() {
            let _ = tx.send(Ok(sse_error(&format!("No API key set for {provider}.")))).await;
            return;
        }
        let model = resolve_model_for(&settings, &provider, req.model.as_deref());
        let msgs = build_openai_messages(&req.messages, req.image_data_url.as_deref(), true);
        let mut body = json!({
            "model": model,
            "messages": msgs,
            "stream": true,
            "max_tokens": req.max_tokens.unwrap_or(1024),
            "temperature": req.temperature.unwrap_or(0.3)
        });
        if provider == "nvidia" && model.to_lowercase().contains("nemotron") {
            body["reasoning_effort"] = Value::String("none".into());
        }
        if let Some(tools) = &req.tools {
            if !tools.is_empty() {
                body["tools"] = Value::Array(tools.clone());
            }
        }
        match cloud_client
            .post(format!("{base_url}/chat/completions"))
            .bearer_auth(api_key)
            .json(&body)
            .send()
            .await
        {
            Ok(resp) if resp.status().is_success() => forward_raw_sse(resp, tx).await,
            Ok(resp) => {
                let code = resp.status().as_u16();
                let txt = resp.text().await.unwrap_or_default();
                let _ = tx
                    .send(Ok(sse_error(&scrub_keys(&format!("{provider} HTTP {code}: {txt}"), &settings))))
                    .await;
            }
            Err(e) => {
                let _ = tx
                    .send(Ok(sse_error(&scrub_keys(&format!("{provider} failed: {e}"), &settings))))
                    .await;
            }
        }
        return;
    }

    if provider == "gemini" && req.tools.as_ref().map(|t| t.is_empty()).unwrap_or(true) {
        let api_key = settings.api_keys.gemini.trim();
        if api_key.is_empty() {
            let _ = tx.send(Ok(sse_error("No API key set for Gemini. Add a free key in Settings."))).await;
            return;
        }
        let model = resolve_model_for(&settings, "gemini", req.model.as_deref());
        let max_tokens = req.max_tokens.unwrap_or(1024);
        let temp = req.temperature.unwrap_or(0.3);
        stream_gemini_sse(&req, api_key, &model, max_tokens, temp, &cloud_client, &settings, tx).await;
        return;
    }

    // For Gemini with tools & Anthropic, stream normalized completion cleanly.
    match complete_chat(&req, &settings, &llama, &local_client, &cloud_client).await {
        Ok(val) => {
            if let Some(choice) = val.get("choices").and_then(|c| c.get(0)) {
                let msg = choice.get("message").cloned().unwrap_or(json!({}));
                let chunk = json!({
                    "id": "dash-stream",
                    "object": "chat.completion.chunk",
                    "choices": [{
                        "index": 0,
                        "delta": msg,
                        "finish_reason": "stop"
                    }]
                });
                let _ = tx.send(Ok(format!("data: {chunk}\n\n"))).await;
            }
            let _ = tx.send(Ok("data: [DONE]\n\n".to_string())).await;
        }
        Err(err) => {
            let _ = tx.send(Ok(sse_error(&err))).await;
        }
    }
}

async fn forward_raw_sse(
    resp: reqwest::Response,
    tx: mpsc::Sender<Result<String, std::convert::Infallible>>,
) {
    let mut stream = resp.bytes_stream();
    let mut buf: Vec<u8> = Vec::new();
    while let Some(item) = stream.next().await {
        match item {
            Ok(bytes) => {
                buf.extend_from_slice(&bytes);
                while let Some(pos) = buf.iter().position(|&b| b == b'\n') {
                    let line_bytes: Vec<u8> = buf.drain(..=pos).collect();
                    let line = String::from_utf8_lossy(&line_bytes)
                        .trim_end_matches(&['\r', '\n'][..])
                        .to_string();
                    if !line.is_empty() && line.starts_with("data:") {
                        if tx.send(Ok(format!("{line}\n\n"))).await.is_err() {
                            return;
                        }
                    }
                }
            }
            Err(e) => {
                let _ = tx.send(Ok(sse_error(&format!("stream read error: {e}")))).await;
                return;
            }
        }
    }
    if !buf.is_empty() {
        let tail = String::from_utf8_lossy(&buf).trim().to_string();
        if !tail.is_empty() && tail.starts_with("data:") {
            let _ = tx.send(Ok(format!("{tail}\n\n"))).await;
        }
    }
}

async fn stream_gemini_sse(
    req: &ChatCompletionRequest,
    api_key: &str,
    model: &str,
    max_tokens: u32,
    temp: f32,
    client: &reqwest::Client,
    settings: &ProfileSettings,
    tx: mpsc::Sender<Result<String, std::convert::Infallible>>,
) {
    let (clean_model, body) = build_gemini_body(req, model, max_tokens, temp, settings);
    let url = format!(
        "https://generativelanguage.googleapis.com/v1beta/models/{clean_model}:streamGenerateContent?alt=sse"
    );
    let resp = match client
        .post(&url)
        .header("x-goog-api-key", api_key)
        .json(&body)
        .send()
        .await
    {
        Ok(r) => r,
        Err(e) => {
            let _ = tx.send(Ok(sse_error(&scrub_keys(&format!("Gemini stream failed: {e}"), settings)))).await;
            return;
        }
    };
    if !resp.status().is_success() {
        let code = resp.status().as_u16();
        let txt = resp.text().await.unwrap_or_default();
        let _ = tx.send(Ok(sse_error(&scrub_keys(&format!("Gemini HTTP {code}: {txt}"), settings)))).await;
        return;
    }

    let mut stream = resp.bytes_stream();
    let mut buf: Vec<u8> = Vec::new();
    while let Some(item) = stream.next().await {
        match item {
            Ok(bytes) => {
                buf.extend_from_slice(&bytes);
                while let Some(pos) = buf.iter().position(|&b| b == b'\n') {
                    let line_bytes: Vec<u8> = buf.drain(..=pos).collect();
                    let line = String::from_utf8_lossy(&line_bytes).trim().to_string();
                    let Some(raw_json) = line.strip_prefix("data:").map(str::trim) else {
                        continue;
                    };
                    if raw_json.is_empty() || raw_json == "[DONE]" {
                        continue;
                    }
                    let Ok(val) = serde_json::from_str::<Value>(raw_json) else {
                        continue;
                    };
                    if let Some(parts) = val.pointer("/candidates/0/content/parts").and_then(|v| v.as_array()) {
                        let mut text_chunk = String::new();
                        for p in parts {
                            if let Some(t) = p.get("text").and_then(|x| x.as_str()) {
                                text_chunk.push_str(t);
                            }
                        }
                        if !text_chunk.is_empty() {
                            let chunk = json!({
                                "id": "dash-gemini-stream",
                                "object": "chat.completion.chunk",
                                "model": format!("gemini/{clean_model}"),
                                "choices": [{
                                    "index": 0,
                                    "delta": { "content": text_chunk },
                                    "finish_reason": null
                                }]
                            });
                            if tx.send(Ok(format!("data: {chunk}\n\n"))).await.is_err() {
                                return;
                            }
                        }
                    }
                }
            }
            Err(e) => {
                let _ = tx.send(Ok(sse_error(&scrub_keys(&format!("Gemini stream read error: {e}"), settings)))).await;
                return;
            }
        }
    }
    let _ = tx.send(Ok("data: [DONE]\n\n".to_string())).await;
}

fn sse_error(message: &str) -> String {
    let payload = json!({ "error": { "message": message } });
    format!("data: {payload}\n\ndata: [DONE]\n\n")
}

fn normalize_openai_response(mut val: Value, provider: &str) -> Value {
    if let Some(choices) = val.get_mut("choices").and_then(|c| c.as_array_mut()) {
        for choice in choices {
            if let Some(content) = choice
                .get("message")
                .and_then(|m| m.get("content"))
                .and_then(|c| c.as_str())
                .map(strip_think_tags)
            {
                if let Some(msg) = choice.get_mut("message") {
                    msg["content"] = Value::String(content);
                }
            }
        }
    }
    val["dash_provider"] = Value::String(provider.to_string());
    val
}

fn strip_unsupported_gemini_schema_keys(val: &mut Value) {
    match val {
        Value::Object(map) => {
            map.remove("default");
            map.remove("additionalProperties");
            map.remove("$schema");
            for v in map.values_mut() {
                strip_unsupported_gemini_schema_keys(v);
            }
        }
        Value::Array(arr) => {
            for item in arr {
                strip_unsupported_gemini_schema_keys(item);
            }
        }
        _ => {}
    }
}

pub fn build_gemini_body(
    req: &ChatCompletionRequest,
    model: &str,
    max_tokens: u32,
    temp: f32,
    settings: &ProfileSettings,
) -> (String, Value) {
    let clean_model = model.trim().trim_start_matches("models/").to_string();
    let mut system_parts = Vec::new();
    let mut contents: Vec<Value> = Vec::new();
    let mut call_names: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    let len = req.messages.len();

    for (i, m) in req.messages.iter().enumerate() {
        let text = m.content.as_str().unwrap_or_default().to_string();
        if m.role == "system" {
            if !text.is_empty() {
                system_parts.push(json!({ "text": text }));
            }
            continue;
        }
        if m.role == "tool" {
            let fn_name = m
                .name
                .clone()
                .or_else(|| m.tool_call_id.as_deref().and_then(|id| call_names.get(id).cloned()))
                .unwrap_or_else(|| "tool".to_string());
            let resp_val: Value = serde_json::from_str(&text)
                .map(|v: Value| if v.is_object() { v } else { json!({ "result": v }) })
                .unwrap_or_else(|_| json!({ "result": text }));
            let fr_part = json!({
                "functionResponse": {
                    "name": fn_name,
                    "response": resp_val
                }
            });
            if let Some(last) = contents.last_mut() {
                if last.get("role").and_then(|r| r.as_str()) == Some("user")
                    && last.pointer("/parts/0/functionResponse").is_some()
                {
                    if let Some(arr) = last.get_mut("parts").and_then(|p| p.as_array_mut()) {
                        arr.push(fr_part);
                        continue;
                    }
                }
            }
            contents.push(json!({ "role": "user", "parts": [fr_part] }));
            continue;
        }

        let role = if m.role == "assistant" { "model" } else { "user" };
        let mut parts = Vec::new();
        if !text.is_empty() {
            parts.push(json!({ "text": text }));
        }
        if m.role == "assistant" {
            if let Some(tcs) = m.tool_calls.as_ref().and_then(|v| v.as_array()) {
                for (idx, tc) in tcs.iter().enumerate() {
                    let fname = tc.pointer("/function/name").and_then(|v| v.as_str()).unwrap_or("");
                    if fname.is_empty() {
                        continue;
                    }
                    let cid = tc
                        .get("id")
                        .and_then(|v| v.as_str())
                        .map(String::from)
                        .unwrap_or_else(|| format!("call_gemini_{idx}"));
                    call_names.insert(cid, fname.to_string());
                    let raw_args = tc.pointer("/function/arguments").and_then(|v| v.as_str()).unwrap_or("{}");
                    let parsed_args: Value = serde_json::from_str(raw_args).unwrap_or_else(|_| json!({}));
                    let mut fc_part = json!({
                        "functionCall": {
                            "name": fname,
                            "args": parsed_args
                        }
                    });
                    if let Some(sig) = tc
                        .get("thought_signature")
                        .or_else(|| tc.get("thoughtSignature"))
                        .or_else(|| tc.pointer("/extra_content/google/thought_signature"))
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                    {
                        fc_part["thoughtSignature"] = Value::String(sig.to_string());
                    }
                    parts.push(fc_part);
                }
            }
        }
        if i + 1 == len && m.role == "user" {
            if let Some(url) = &req.image_data_url {
                if let Some((mime, b64)) = split_data_url(url) {
                    parts.push(json!({ "inlineData": { "mimeType": mime, "data": b64 } }));
                }
            }
        }
        if parts.is_empty() {
            parts.push(json!({ "text": " " }));
        }
        contents.push(json!({ "role": role, "parts": parts }));
    }

    let mut generation_config = json!({
        "maxOutputTokens": max_tokens.max(1024),
        "temperature": temp
    });
    if clean_model.to_lowercase().contains("flash") && !settings.smart {
        generation_config["thinkingConfig"] = json!({ "thinkingBudget": 0 });
    }
    if req.json_mode == Some(true) {
        generation_config["responseMimeType"] = Value::String("application/json".into());
    }

    let mut body = json!({
        "contents": contents,
        "generationConfig": generation_config
    });
    if !system_parts.is_empty() {
        body["systemInstruction"] = json!({ "parts": system_parts });
    }
    if let Some(tools) = &req.tools {
        let decls: Vec<Value> = tools
            .iter()
            .filter_map(|t| {
                let mut f = t.get("function")?.clone();
                if let Some(params) = f.get_mut("parameters") {
                    strip_unsupported_gemini_schema_keys(params);
                }
                Some(f)
            })
            .collect();
        if !decls.is_empty() {
            body["tools"] = json!([{ "functionDeclarations": decls }]);
        }
    }
    (clean_model, body)
}

async fn complete_gemini(
    req: &ChatCompletionRequest,
    api_key: &str,
    model: &str,
    max_tokens: u32,
    temp: f32,
    client: &reqwest::Client,
    settings: &ProfileSettings,
) -> Result<Value, String> {
    let (clean_model, body) = build_gemini_body(req, model, max_tokens, temp, settings);
    let url = format!(
        "https://generativelanguage.googleapis.com/v1beta/models/{clean_model}:generateContent"
    );
    let resp = client
        .post(&url)
        .header("x-goog-api-key", api_key)
        .json(&body)
        .send()
        .await
        .map_err(|e| scrub_keys(&format!("Gemini request failed: {e}"), settings))?;
    let status = resp.status();
    let text = resp.text().await.unwrap_or_default();
    if !status.is_success() {
        return Err(scrub_keys(&format!("Gemini HTTP {}: {text}", status.as_u16()), settings));
    }
    let val: Value = serde_json::from_str(&text).map_err(|e| format!("Gemini JSON error: {e}"))?;
    parse_gemini_response(&clean_model, &val)
}

pub fn parse_gemini_response(clean_model: &str, val: &Value) -> Result<Value, String> {
    let candidates = val.get("candidates").and_then(|c| c.as_array());
    if candidates.map(|c| c.is_empty()).unwrap_or(true) {
        if let Some(reason) = val.pointer("/promptFeedback/blockReason").and_then(|r| r.as_str()) {
            return Err(format!("Gemini blocked response: {reason}"));
        }
    }
    let parts = val
        .pointer("/candidates/0/content/parts")
        .and_then(|p| p.as_array())
        .cloned()
        .unwrap_or_default();

    let mut reply_text = String::new();
    let mut tool_calls = Vec::new();
    let mut pending_thought_sig: Option<String> = None;
    for (idx, p) in parts.iter().enumerate() {
        let is_thought = p.get("thought").and_then(|v| v.as_bool()).unwrap_or(false);
        let part_sig = p
            .get("thoughtSignature")
            .or_else(|| p.get("thought_signature"))
            .and_then(|s| s.as_str())
            .filter(|s| !s.is_empty())
            .map(String::from);

        if is_thought {
            if let Some(sig) = part_sig {
                pending_thought_sig = Some(sig);
            }
            continue;
        }

        if let Some(t) = p.get("text").and_then(|x| x.as_str()) {
            reply_text.push_str(t);
        }
        if let Some(fc) = p.get("functionCall") {
            let name = fc.get("name").and_then(|x| x.as_str()).unwrap_or("");
            let args = fc.get("args").cloned().unwrap_or(json!({}));
            let sig = part_sig.or_else(|| pending_thought_sig.take());
            let mut tc = json!({
                "id": format!("call_gemini_{idx}"),
                "type": "function",
                "function": {
                    "name": name,
                    "arguments": serde_json::to_string(&args).unwrap_or_else(|_| "{}".into())
                }
            });
            if let Some(s) = sig {
                tc["thought_signature"] = Value::String(s);
            }
            tool_calls.push(tc);
        } else if let Some(sig) = part_sig {
            pending_thought_sig = Some(sig);
        }
    }

    if reply_text.trim().is_empty() && tool_calls.is_empty() {
        if let Some(reason) = val.pointer("/candidates/0/finishReason").and_then(|r| r.as_str()) {
            if !matches!(reason, "STOP" | "MAX_TOKENS") {
                return Err(format!("Gemini stopped early: {reason}"));
            }
        }
    }

    let mut msg = json!({
        "role": "assistant",
        "content": strip_think_tags(&reply_text)
    });
    if !tool_calls.is_empty() {
        msg["tool_calls"] = Value::Array(tool_calls);
    }

    Ok(json!({
        "id": "gemini-chat",
        "object": "chat.completion",
        "model": clean_model,
        "dash_provider": "gemini",
        "choices": [{
            "index": 0,
            "message": msg,
            "finish_reason": "stop"
        }]
    }))
}

pub fn build_anthropic_body(
    req: &ChatCompletionRequest,
    model: &str,
    max_tokens: u32,
    temp: f32,
) -> Value {
    let mut system_blocks = Vec::new();
    let mut messages: Vec<Value> = Vec::new();
    let len = req.messages.len();

    for (i, m) in req.messages.iter().enumerate() {
        let text = m.content.as_str().unwrap_or_default().to_string();
        if m.role == "system" {
            if !text.is_empty() {
                system_blocks.push(text);
            }
            continue;
        }
        if m.role == "tool" {
            let block = json!({
                "type": "tool_result",
                "tool_use_id": m.tool_call_id.clone().unwrap_or_else(|| "tool_0".into()),
                "content": text
            });
            if let Some(last) = messages.last_mut() {
                if last.get("role").and_then(|r| r.as_str()) == Some("user")
                    && last.get("content").and_then(|c| c.as_array()).is_some()
                {
                    if let Some(arr) = last.get_mut("content").and_then(|c| c.as_array_mut()) {
                        arr.push(block);
                        continue;
                    }
                }
            }
            messages.push(json!({ "role": "user", "content": [block] }));
            continue;
        }
        if m.role == "assistant" {
            if let Some(tcs) = m.tool_calls.as_ref().and_then(|v| v.as_array()) {
                if !tcs.is_empty() {
                    let mut blocks = Vec::new();
                    if !text.is_empty() {
                        blocks.push(json!({ "type": "text", "text": text }));
                    }
                    for (idx, tc) in tcs.iter().enumerate() {
                        let id = tc.get("id").and_then(|v| v.as_str()).map(String::from).unwrap_or_else(|| format!("tool_use_{idx}"));
                        let name = tc.pointer("/function/name").and_then(|v| v.as_str()).unwrap_or("");
                        let raw_args = tc.pointer("/function/arguments").and_then(|v| v.as_str()).unwrap_or("{}");
                        let input: Value = serde_json::from_str(raw_args).unwrap_or_else(|_| json!({}));
                        blocks.push(json!({ "type": "tool_use", "id": id, "name": name, "input": input }));
                    }
                    messages.push(json!({ "role": "assistant", "content": blocks }));
                    continue;
                }
            }
            messages.push(json!({ "role": "assistant", "content": if text.is_empty() { " " } else { &text } }));
            continue;
        }
        if i + 1 == len && m.role == "user" {
            if let Some(url) = &req.image_data_url {
                if let Some((mime, b64)) = split_data_url(url) {
                    messages.push(json!({
                        "role": "user",
                        "content": [
                            { "type": "image", "source": { "type": "base64", "media_type": mime, "data": b64 } },
                            { "type": "text", "text": text }
                        ]
                    }));
                    continue;
                }
            }
        }
        let content_val = if text.is_empty() { " " } else { text.as_str() };
        if let Some(last) = messages.last_mut() {
            if last.get("role").and_then(|r| r.as_str()) == Some(m.role.as_str())
                && m.role == "user"
            {
                if let Some(prev) = last.get("content").and_then(|c| c.as_str()).map(String::from) {
                    last["content"] = Value::String(format!("{prev}\n{content_val}"));
                    continue;
                }
            }
        }
        messages.push(json!({ "role": m.role, "content": content_val }));
    }

    let mut body = json!({
        "model": model,
        "max_tokens": max_tokens.max(1024),
        "temperature": temp,
        "messages": messages
    });
    if !system_blocks.is_empty() {
        body["system"] = Value::String(system_blocks.join("\n\n"));
    }
    if let Some(tools) = &req.tools {
        let mapped: Vec<Value> = tools
            .iter()
            .filter_map(|t| {
                let f = t.get("function")?;
                Some(json!({
                    "name": f.get("name")?.as_str()?,
                    "description": f.get("description").and_then(|d| d.as_str()).unwrap_or(""),
                    "input_schema": f.get("parameters").cloned().unwrap_or(json!({ "type": "object", "properties": {} }))
                }))
            })
            .collect();
        if !mapped.is_empty() {
            body["tools"] = Value::Array(mapped);
        }
    }
    body
}

async fn complete_anthropic(
    req: &ChatCompletionRequest,
    api_key: &str,
    model: &str,
    max_tokens: u32,
    temp: f32,
    client: &reqwest::Client,
    settings: &ProfileSettings,
) -> Result<Value, String> {
    let body = build_anthropic_body(req, model, max_tokens, temp);
    let resp = client
        .post("https://api.anthropic.com/v1/messages")
        .header("x-api-key", api_key)
        .header("anthropic-version", "2023-06-01")
        .json(&body)
        .send()
        .await
        .map_err(|e| scrub_keys(&format!("Anthropic request failed: {e}"), settings))?;
    let status = resp.status();
    let text = resp.text().await.unwrap_or_default();
    if !status.is_success() {
        return Err(scrub_keys(&format!("Anthropic HTTP {}: {text}", status.as_u16()), settings));
    }
    let val: Value =
        serde_json::from_str(&text).map_err(|e| format!("Anthropic JSON error: {e}"))?;
    let blocks = val
        .get("content")
        .and_then(|c| c.as_array())
        .cloned()
        .unwrap_or_default();

    let mut reply_text = String::new();
    let mut tool_calls = Vec::new();
    for b in blocks {
        match b.get("type").and_then(|t| t.as_str()).unwrap_or("") {
            "text" => {
                if let Some(t) = b.get("text").and_then(|x| x.as_str()) {
                    reply_text.push_str(t);
                }
            }
            "tool_use" => {
                let id = b.get("id").and_then(|x| x.as_str()).unwrap_or("tool_use");
                let name = b.get("name").and_then(|x| x.as_str()).unwrap_or("");
                let input = b.get("input").cloned().unwrap_or(json!({}));
                tool_calls.push(json!({
                    "id": id,
                    "type": "function",
                    "function": {
                        "name": name,
                        "arguments": serde_json::to_string(&input).unwrap_or_else(|_| "{}".into())
                    }
                }));
            }
            _ => {}
        }
    }

    let mut msg = json!({
        "role": "assistant",
        "content": strip_think_tags(&reply_text)
    });
    if !tool_calls.is_empty() {
        msg["tool_calls"] = Value::Array(tool_calls);
    }

    Ok(json!({
        "id": "anthropic-chat",
        "object": "chat.completion",
        "model": model,
        "dash_provider": "anthropic",
        "choices": [{
            "index": 0,
            "message": msg,
            "finish_reason": "stop"
        }]
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strip_think_and_scrub_keys() {
        assert_eq!(
            strip_think_tags("<think>hidden step</think>Hello there."),
            "Hello there."
        );
        let mut s = ProfileSettings::default();
        s.api_keys.gemini = "AIzaTestKeySecret123456".into();
        let scrubbed = scrub_keys("bad key AIzaTestKeySecret123456 failed", &s);
        assert!(!scrubbed.contains("AIzaTestKeySecret123456"));
        assert!(scrubbed.contains("[key]"));

        let normalized = normalize_openai_response(json!({}), "openai");
        assert_eq!(normalized.get("dash_provider").and_then(|v| v.as_str()), Some("openai"));
    }

    #[test]
    fn gemini_and_anthropic_multi_turn_tool_payloads() {
        let s = ProfileSettings::default();
        let req = ChatCompletionRequest {
            provider: Some("gemini".into()),
            model: Some("models/gemini-3.5-flash".into()),
            messages: vec![
                ChatMessage { role: "system".into(), content: Value::String("Be concise.".into()), tool_calls: None, tool_call_id: None, name: None },
                ChatMessage { role: "user".into(), content: Value::String("Find notes.md".into()), tool_calls: None, tool_call_id: None, name: None },
                ChatMessage {
                    role: "assistant".into(),
                    content: Value::String(String::new()),
                    tool_calls: Some(json!([{
                        "id": "call_1",
                        "type": "function",
                        "thought_signature": "sig_test_abc",
                        "function": { "name": "find_files", "arguments": "{\"query\":\"notes.md\"}" }
                    }])),
                    tool_call_id: None,
                    name: None,
                },
                ChatMessage {
                    role: "tool".into(),
                    content: Value::String("{\"entries\":[{\"name\":\"notes.md\"}]}".into()),
                    tool_calls: None,
                    tool_call_id: Some("call_1".into()),
                    name: Some("find_files".into()),
                },
            ],
            tools: Some(vec![json!({
                "type": "function",
                "function": {
                    "name": "find_files",
                    "description": "Find files",
                    "parameters": {
                        "type": "object",
                        "properties": {
                            "query": { "type": "string" },
                            "max_results": { "type": "integer", "default": 30 }
                        },
                        "required": ["query"]
                    }
                }
            })]),
            stream: Some(false),
            max_tokens: Some(256),
            temperature: Some(0.2),
            image_data_url: None,
            json_mode: None,
        };

        let (gemini_model, gemini_body) = build_gemini_body(&req, "models/gemini-3.5-flash", 256, 0.2, &s);
        assert_eq!(gemini_model, "gemini-3.5-flash");
        assert!(gemini_body.pointer("/tools/0/functionDeclarations/0/parameters/properties/max_results/default").is_none());
        let contents = gemini_body["contents"].as_array().unwrap();
        assert_eq!(contents[1]["role"], "model");
        assert_eq!(contents[1]["parts"][0]["functionCall"]["name"], "find_files");
        assert_eq!(contents[1]["parts"][0]["thoughtSignature"], "sig_test_abc");
        assert_eq!(contents[2]["role"], "user");
        assert_eq!(contents[2]["parts"][0]["functionResponse"]["name"], "find_files");

        let anthropic_body = build_anthropic_body(&req, "claude-haiku-4-5", 256, 0.2);
        let a_msgs = anthropic_body["messages"].as_array().unwrap();
        assert_eq!(a_msgs[1]["role"], "assistant");
        assert_eq!(a_msgs[1]["content"][0]["type"], "tool_use");
        assert_eq!(a_msgs[1]["content"][0]["id"], "call_1");
        assert_eq!(a_msgs[2]["role"], "user");
        assert_eq!(a_msgs[2]["content"][0]["type"], "tool_result");
        assert_eq!(a_msgs[2]["content"][0]["tool_use_id"], "call_1");

        let consecutive_req = ChatCompletionRequest {
            provider: Some("anthropic".into()),
            model: None,
            messages: vec![
                ChatMessage { role: "user".into(), content: Value::String("Part 1".into()), tool_calls: None, tool_call_id: None, name: None },
                ChatMessage { role: "user".into(), content: Value::String("Part 2".into()), tool_calls: None, tool_call_id: None, name: None },
            ],
            tools: None,
            stream: Some(false),
            max_tokens: Some(64),
            temperature: Some(0.0),
            image_data_url: None,
            json_mode: None,
        };
        let merged_anthropic = build_anthropic_body(&consecutive_req, "claude-haiku-4-5", 64, 0.0);
        let merged_msgs = merged_anthropic["messages"].as_array().unwrap();
        assert_eq!(merged_msgs.len(), 1);
        assert_eq!(merged_msgs[0]["content"], "Part 1\nPart 2");

        let raw_gemini = json!({
            "candidates": [{
                "finishReason": "STOP",
                "content": {
                    "parts": [
                        { "thought": true, "text": "internal secret plan" },
                        {
                            "functionCall": { "name": "web_search", "args": { "query": "swift 6" } },
                            "thoughtSignature": "sig_roundtrip_xyz"
                        }
                    ]
                }
            }]
        });
        let parsed_gemini = parse_gemini_response("gemini-3.5-flash", &raw_gemini).unwrap();
        let parsed_msg = &parsed_gemini["choices"][0]["message"];
        assert_eq!(parsed_msg["content"], "");
        assert_eq!(parsed_msg["tool_calls"][0]["thought_signature"], "sig_roundtrip_xyz");

        let replay_req = ChatCompletionRequest {
            provider: Some("gemini".into()),
            model: Some("gemini-3.5-flash".into()),
            messages: vec![
                ChatMessage { role: "user".into(), content: Value::String("search".into()), tool_calls: None, tool_call_id: None, name: None },
                ChatMessage {
                    role: "assistant".into(),
                    content: parsed_msg["content"].clone(),
                    tool_calls: Some(parsed_msg["tool_calls"].clone()),
                    tool_call_id: None,
                    name: None,
                },
            ],
            tools: None,
            stream: Some(false),
            max_tokens: Some(128),
            temperature: Some(0.1),
            image_data_url: None,
            json_mode: None,
        };
        let (_, replay_body) = build_gemini_body(&replay_req, "gemini-3.5-flash", 128, 0.1, &s);
        assert_eq!(replay_body["contents"][1]["parts"][0]["thoughtSignature"], "sig_roundtrip_xyz");
    }
}
