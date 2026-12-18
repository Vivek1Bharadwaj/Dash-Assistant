# Dash

A native **macOS Apple Silicon** desktop AI companion built cleanly in **Swift**, **Rust**, and **Python** — pairing a draggable 3D **Knot** overlay and Menu Bar runtime with local **Qwen 3.5 4B** (`llama.cpp` over Metal), **WhisperKit** on-device speech-to-text, **Apple Vision** screen reading, and a 3-tier confirmation **SecurityGate**.

No Electron, Chromium, Ollama, or MLX. All local IPC runs over **self-signed P-256 HTTPS** on dynamic loopback ports with constant-time `X-IPC-Token` authentication.

---

## Key Capabilities

- **3D Floating Knot & Top Island Modes** (`SwiftUI` + `AppKit`)
  - Drag the Knot anywhere on screen, enable/stop edge-bouncing **Auto-Roam**, open **Quick Ask**, switch to **Top Island Mode**, or toggle **Menu Bar Only** (`Hide Dock Icon` defaults to enabled so closing Dashboard keeps Dash running quietly in the background).
  - Compact floating controls beside the Knot: **Auto-Roam toggle**, **Local Model Wake / Unload lightning indicator** (glowing blue-violet when Qwen 3.5 4B is loaded in RAM, muted when unloaded, staying unloaded until you send AI input or click Wake), and **Dashboard** shortcut.
- **Low-Latency Voice & Streaming Responses**
  - **Always-Alive Voice (`Left ⌥ × 2`)**: Tiny `SileroVAD` CoreML stays resident (`~35 MB`) and pre-warms `WhisperKit` as soon as you start speaking (without shortening your pause time), then streams tokens from `POST /turn/stream` directly into clause-by-clause macOS speech (`SpeechOutputManager`).
  - **Push-to-Talk & Locked Dictation (`Right ⌥`)**: Fast cursor text injection via `TextInjector` using on-device `WhisperKit` only — never loads `llama-server` into RAM.
  - **Natural Thinking Cues**: Uniform 1-in-3 cue after a `0.35s` beat (*"Wait! Lemme think."*, *"Hmm, I'm working on it."*, or silence), pre-rendered in your selected macOS voice and cleanly faded as soon as the first answer token arrives.
- **Talk-First Screen-Aware Companion (`ProactiveWatcher`)**
  - Periodically inspects active window changes using `DashOCR` (Apple Vision via Unix socket) when a cloud provider or an already-loaded local model is active (never wakes an unloaded local model), speaking concise context-aware nudges on configurable intervals (`20–180s` in Settings).
- **Local First + Cloud Multi-Provider (`rust-core/`)**
  - Embedded `llama-server` running **Qwen 3.5 4B (`Q4_K_M.gguf`)** over Metal (`-ngl 99`, quantized KV `-ctk q8_0 -ctv q8_0`, `128 MiB` prompt KV cache `--cache-ram 128`, serialized semaphore lock, `240s` idle unload, auto-unload when switching to Cloud).
  - Supports **Gemini**, **OpenAI**, **Claude (Anthropic)**, and **NVIDIA NIM** (with native Gemini SSE streaming when no tools are needed).
- **Security & Read-Only Mac Intelligence (`python-backend/` & `rust-core/`)**
  - 3-tier `SecurityGate` + taint tracking: auto-runs Tier 1 read-only queries (`read_file`, `list_dir`, `find_files`, `read_screen_ocr`, `web_search`, `fetch_webpage`, `open_app`, `type_text`), and requires explicit confirmation for Tier 2/3 actions (`draft_communication`, `place_call`, `quit_app`, destructive actions).
  - Hard-blocks credential paths (`~/.ssh`, `Keychains`, `.aws`, `.env`, private keys) and blocks untrusted prompt-injection memory writes during tainted turns.
  - On-device vector memory (`sqlite-vec` + quantized ONNX MiniLM embeddings in `memory/embeddings/`, skipped lazily when empty).

---

## Architecture

| Layer | Directory | Responsibilities |
| :--- | :--- | :--- |
| **Native macOS UI, Audio & Helpers** | `swift-app/` (`macOS 14+`) | `Dash` (`AppDelegate`, `KnotEngineView`, `KnotOverlayWindow`, `FloatingPillPanel`, `DashboardViews`, `AudioCaptureManager`, `SpeechOutputManager`, `ProactiveWatcher`, `CoreClient`), `DashHands` (Accessibility UI actions), `DashOCR` (Apple Vision OCR over Unix domain socket) |
| **Rust HTTPS Gateway & Model Runner** | `rust-core/` | Axum + `rustls` TLS gateway, `llama-server` lifecycle & Hugging Face GGUF downloader (`Qwen3.5-4B-Q4_K_M.gguf`), cloud API routers (`providers.rs`), read-only FS engine (`fs_readonly.rs`), SQLite WAL storage (`dash-core.db`, `0600`) |
| **Python Agent Loop, Tools & RAG** | `python-backend/` (`Python 3.11+`) | FastAPI agent loop (`/turn` & NDJSON `/turn/stream`), smart tool-schema pruning, `/proactive/evaluate`, 3-tier `SecurityGate`, ONNX MiniLM + `sqlite-vec` RAG store, DuckDuckGo search, PDF/DOCX/file readers |
| **Persona & Policy Config** | `rules/` | `identity.yaml`, `permissions.yaml`, `persona.md`, `behavior.md` loaded statically to maximize KV prompt cache hits |

---

## Keyboard Shortcuts

| Shortcut | Behavior | Uses LLM? |
| :--- | :--- | :--- |
| **Double-Press Left `⌥`** | Toggle **Always-Alive** voice companion ON / OFF | Yes (when queried) |
| **Hold Right `⌥`** | Push-to-Talk dictation directly into active cursor field | **No** (`WhisperKit` only) |
| **Double-Press Right `⌥`** | Hands-Free Locked dictation (tap Right `⌥` to finish) | **No** (`WhisperKit` only) |
| **`Spacebar` / `"Hey Dash"` / `"Hey Siya"`** | Interrupt spoken reply immediately | No |
| **`Esc`** | Cancel active / locked dictation | No |

---

## First-Launch Behavior & Permissions

- **Self-Contained `Dash.dmg`**: Bundles `Dash.app`, `dash-core`, `dash-hands`, `dash-ocr`, relocatable `llama-server` + `ggml` Metal/CPU backends, embedded Python 3.11 runtime, ONNX embeddings, and `SileroVAD` CoreML assets.
- **Model Setup**: On first launch in Local mode, `Dash.app` automatically downloads `Qwen3.5-4B-Q4_K_M.gguf` over HTTPS into `~/Library/Application Support/Dash/models/` with live MB progress in Home, or lets you switch directly to a Cloud API key in Settings.
- **macOS Permissions** (configurable anytime in **Settings** or Dashboard badges):
  - **Microphone**: Voice dictation & Always-Alive speech capture.
  - **Accessibility**: Global Left/Right `⌥` shortcuts, cursor text insertion, and GUI Hands actions.
  - **Screen Recording**: `DashOCR` window inspection & talk-first screen commentary.

---

## Development & Verification

### Prerequisites
- macOS 14+ on **Apple Silicon (`arm64`)**
- Xcode Command Line Tools (`swift` 5.9+), **Rust** toolchain (`cargo`), **Python 3.11+**, and Homebrew `llama.cpp` (`llama-server`) for packaging

### Run Test Suites

```bash
# Rust core tests & release binary
cargo test --manifest-path rust-core/Cargo.toml
cargo build --release --manifest-path rust-core/Cargo.toml

# Python backend tests
python-backend/.venv/bin/python -m pytest python-backend/tests -v

# Swift release build
swift build --package-path swift-app -c release

# Logic & full HTTPS runtime integration checks
swift-app/.build/release/Dash --verify-logic
swift-app/.build/release/Dash --verify-runtime
```

### Package Self-Contained App & DMG

```bash
./scripts/build_dmg.sh
# Outputs:
#   dist/Dash.app
#   dist/Dash.dmg
```
