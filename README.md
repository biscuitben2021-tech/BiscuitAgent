# Biscuits

> A native macOS agent workspace. Connect an LLM, choose a workspace folder, and let the agent work with files, terminal sessions, browser tools, databases, notes, and project automation inside a contained environment.

Biscuits is a SwiftUI macOS app for running an AI agent against a real working folder. On first launch, you choose or create a workspace. The agent's readable and writable surface is contained to that workspace, with credentials separated behind an explicit unlock flow.

This public repository is intentionally scoped to the code-side package: Swift sources, tests, resources, scripts, build entrypoint, README, license, and git metadata. Generated app bundles, local VM images, credentials, editor state, and internal planning/workflow notes are not part of the repo.

## Highlights

- **Native workspace shell**: chat, desktop-style app windows, file browser, code editor, terminal sessions, previews, notes, package manager, and database tools.
- **Workspace containment**: symlink-safe path checks, sandbox-aware file access, and a dedicated credentials vault.
- **Permissioned tools**: tool calls route through a permission matrix, approval inbox, shadow plans, and branch review flows.
- **LLM provider support**: OpenAI-compatible endpoints, OpenAI, Anthropic, Google, DeepSeek, Ollama, LM Studio, OpenRouter, and local model workflows.
- **Agent workflows**: planning, multi-session work, task routines, evals, memory stores, skill retrieval, self-checking, and verification gates.
- **Integrations**: MCP tools, browser automation, Slack, Discord, Telegram, WhatsApp, email, calendar, Git forge tools, and local host-control actions.

## Repository Layout

```text
Package.swift              Swift package manifest
build.sh                   Local app bundle build script
Sources/Biscuits/          macOS app and agent runtime
Sources/BiscuitsEvals/     eval case schemas and loaders
Tests/BiscuitsTests/       unit and integration tests
Resources/                 app Info.plist, entitlements, icon, VM build recipe
Scripts/                   build, bundle, and VM artifact helper scripts
```

Generated build outputs, local app bundles, credentials, local VM images, editor state, and assistant/workflow notes are intentionally ignored.

## Requirements

- macOS 13 Ventura or newer
- Apple Silicon Mac for the local Linux VM path
- Xcode 15 or newer
- Swift 5.9 or newer
- Optional: Docker or OrbStack to rebuild the bundled Linux VM image set

## Build

Build the Swift package:

```bash
swift build --product Biscuits
```

Build and refresh a local `Biscuits.app` bundle:

```bash
./build.sh
open Biscuits.app
```

Run the eval CLI through the same binary:

```bash
./build.sh eval
```

## Linux VM Images

Large Linux VM boot artifacts are not committed to this public repository. `build.sh` will bundle them when all three files exist under `Resources/LinuxVM/`:

- `rootfs.img`
- `vmlinuz-extracted.bin`
- `initramfs-virt`

If they are missing, the app still builds. At runtime, Biscuits can use a complete image set from:

```text
~/Library/Application Support/Biscuits/v2/LinuxVM/
```

To build a self-contained app bundle, generate the artifacts locally before running `./build.sh`:

```bash
./Scripts/build-alpine-rootfs.sh --update-sha
./Scripts/fetch-alpine-arm64.sh
./build.sh
```

The root filesystem and initramfs build path uses the recipe in `Resources/LinuxVM-Dockerfile/`. The fetch script downloads and verifies the pinned Alpine kernel, then extracts `vmlinuz-extracted.bin`. Artifact hashes are pinned in `build.sh`.

## Configuration

1. Launch Biscuits.
2. Choose or create a workspace folder.
3. Select an LLM provider and model.
4. Add API keys or OAuth credentials when prompted.
5. Start a chat or open the workspace tools.

Credentials are stored separately from the agent workspace and require an explicit unlock before agent-readable access.

## Testing

Run the full test suite:

```bash
swift test
```

Run a focused test by name:

```bash
swift test --filter PermissionMatrixTests
```

## License

Licensed under the [Business Source License 1.1](LICENSE). Personal, educational, and non-commercial use is permitted under the additional use grant. See `LICENSE` for the full terms.
