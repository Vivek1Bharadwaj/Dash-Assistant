# Dash (Native Swift + Rust + Python)

Dash is a fast, native macOS Apple Silicon AI assistant uniting the 3D Knot interface and engaging Dashboard with Siya's Always-Alive voice loop, WhisperKit STT, native TTS, Floating Dictation Pill, and SecurityGate—written purely in **Swift**, **Rust**, and **Python** (zero Electron, HTML, CSS, JS, Ollama, or MLX).

## Architecture

- **`swift-app/` (Native SwiftUI + AppKit)**:
  - Interactive 3D parametric **Knot** overlay (`KnotEngineView` + `KnotOverlayWindow`, including Quick Ask bar, Confirmation cards, Interactive Tour, and Top Island Mode).
  - Bottom-center **Floating Dictation Pill** (`FloatingPillPanel`) with 11-bar waveform, hover controls, and cursor text injection (`TextInjector`).
  - Always-Alive & Push-to-Talk voice pipeline (`WhisperKit` + `SileroVAD` CoreML + `AVAudioEngineConfigurationChange` recovery) and macOS `/usr/bin/say` TTS (`SpeechOutputManager`).
  - Native macOS Dashboard (`DashboardViews`) with Home, My Dash memories, Saved (History, Reminders, Diary, Activity), Whole-Mac Read-Only File Browser, System Map, Profiles, and Settings.
  - Native macOS helpers: `DashHands` (Accessibility GUI inspection/automation) and `DashOCR` (Apple Vision screen text extraction).
- **`rust-core/` (Rust HTTPS Gateway on dynamic loopback port)**:
  - Self-signed P-256 TLS cert + constant-time `X-IPC-Token` authentication.
  - Embedded `llama-server` (`Qwen3.5-4B-Q4_K_M.gguf`) served locally over **HTTPS** with Metal GPU (`-ngl 99`), quantized KV cache (`-ctk q8_0 -ctv q8_0`), serialized semaphore inference lock, auto-resumable Hugging Face downloader on first launch, and automatic unload when cloud providers are active (`< 4.5 GB` RAM budget).
  - Multi-provider HTTPS router for **Local (Qwen 3.5 4B)**, **Gemini**, **OpenAI**, **Claude (Anthropic)**, and **NVIDIA NIM (Free API)**.
  - High-speed read-only Mac filesystem search/listing/reading (`fs_readonly.rs`) blocking credential paths (`~/.ssh`, `Keychains`, `.aws`, `.env`, private keys).
  - SQLite WAL storage with `0600` permissions and secret masking (`dash-core.db`).
- **`python-backend/` (FastAPI HTTPS Tools & RAG)**:
  - Multi-step tool loop + 3-tier `SecurityGate` + taint tracking.
  - Whole-Mac read-only file inspection (Text, Code, PDF via `Quartz.PDFDocument`, DOCX/RTF via `textutil`), DuckDuckGo web search & SSRF-safe webpage reader, Vision OCR, app launching/actions, comms drafts (confirmation-gated), and ONNX MiniLM + `sqlite-vec` RAG memory (`memory/embeddings/`).

## Hotkeys & Commands

| Shortcut | Action |
| :--- | :--- |
| **Double-Press Left `⌥`** | Toggle Always-Alive Voice Listening ON / OFF |
| **Hold Right `⌥`** | Push-to-Talk Dictation → paste directly at blinking cursor |
| **Double-Press Right `⌥`** | Hands-Free Locked Dictation (tap Right `⌥` to finish) |
| **`Spacebar` / `"Hey Dash"` / `"Hey Siya"`** | Interrupt Dash while speaking |
| **`Esc`** | Cancel locked dictation |

## Build, Verify & Package DMG

```bash
# Rust tests & release build
cargo test --manifest-path rust-core/Cargo.toml
cargo build --release --manifest-path rust-core/Cargo.toml

# Python backend tests
python-backend/.venv/bin/python -m pytest python-backend/tests -v

# Swift build & runtime verification
swift build --package-path swift-app -c release
swift-app/.build/release/Dash --verify-logic
swift-app/.build/release/Dash --verify-runtime

# Build self-contained relocatable macOS Dash.app + Dash.dmg
./scripts/build_dmg.sh
```
