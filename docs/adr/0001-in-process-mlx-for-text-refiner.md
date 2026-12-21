# Use in-process MLXLLM as the sole built-in Text Refiner backend

To clean spoken **Raw Transcript** output into **Refined Text** without breaking SayIt's single-app, zero-external-dependency, macOS 15+ positioning, we run the **Text Refiner** in-process via `MLXLLM` (already pulled into `Package.resolved` through `mlx-swift-lm`) with thinking mode explicitly disabled (`enable_thinking: false`).

## Considered Options

- **Apple `FoundationModels` framework**: Zero extra download and memory footprint, but requires macOS 26+ with Apple Intelligence enabled (excluding macOS 15 users and regions/devices without Apple Intelligence), offers less prompt control over Chinese dictation cleanup, and risks safety-filter false refusals on ordinary speech.
- **External local/cloud OpenAI-compatible HTTP API (e.g., Ollama / LM Studio)**: Supports arbitrary user-managed models, but introduces external server setup and breaks the standalone, offline-out-of-the-box experience.

## Consequences

- Running a second MLX model alongside `Qwen3-ASR` adds ~0.4–2.3 GB of disk/RAM depending on the chosen preset; therefore the **Text Refiner** defaults to off (opt-in) and exposes tiered 4-bit presets (`0.6B`, `1.7B`, `4B`) with immediate memory release when disabled.
- Both ASR and **Text Refiner** share the same MLX runtime and `hf-mirror.com` mirror preference inside one `.app` bundle.
