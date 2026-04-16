# Biscuits

> Your AI agent with a full virtual workspace. Connect any LLM, give it a sandboxed Linux VM, and let it work.

**Just want the app?** Download it at [biscuitagent.com](https://biscuitagent.com)

---

Biscuits is a native macOS app that gives any large language model a complete virtual computer to work in. Instead of chatting back and forth about what to do, the agent opens files, runs terminal commands, browses the web, writes code, manages databases, sends emails, and more -- all inside an isolated Linux VM you can watch in real time. When it finishes, you review the results and merge them back to your real filesystem. Think of it as giving your AI a desk, a terminal, and the keys to get things done.

## What Makes Biscuits Different

- **Virtual desktop with windowed apps** -- The agent works inside a real VM with a visual desktop metaphor (dock, windows, file manager, code editor, browser, terminal). You see exactly what it sees.
- **Shadow mode** -- Preview every action the agent wants to take before it executes. Full undo via workspace branching if anything goes wrong.
- **Workspace branching** -- Git-like branch/merge flow between the VM and your real files. The agent works on a branch; you review the diff and merge.
- **Multi-platform gateway** -- Chat with your agent from Telegram, Slack, Discord, or WhatsApp. Same agent, any device.
- **Self-learning loop** -- The agent discovers reusable skills from its own work, validates them, and evolves them over time. It gets better the more you use it.
- **40+ built-in tools** -- Files, terminal, browser, database, email, calendar, code editor, notes, web search, package manager, and more.
- **Any LLM provider** -- Anthropic, OpenAI, Google, DeepSeek, Ollama, LM Studio, OpenRouter, or any OpenAI-compatible endpoint. Swap models mid-conversation.

## Features

| Category | Capabilities |
|----------|-------------|
| **Workspace** | File manager, code editor with syntax highlighting, notes app, image viewer, terminal with tabs & ANSI colors, package manager, database browser |
| **Agent** | Task planning with goal stacks, parallel sub-agents (fast mode), context compaction, cost-aware budgeting, automatic retries, structured output repair |
| **Browser** | Full HTTP browser with SSRF protection, search, page reading, link extraction, history, back navigation |
| **Terminal** | Persistent shell sessions, ANSI color support, command blocks, fullscreen mode, CLI tool auto-discovery, split panes |
| **Communication** | SMTP email sending, IMAP inbox reading, calendar integration (EventKit) |
| **Intelligence** | Self-learning skill loop (detect, author, validate, retrieve, evolve, monitor), anti-hallucination grounding, uncertainty calibration, self-critique, verification gate |
| **Security** | 4-tier permission matrix, shadow mode, VM sandbox, workspace branching, Keychain storage, encrypted settings (AES-256-GCM), VM network firewall |
| **Integrations** | MCP server/client, custom HTTP tools, plugin system, Claude Code integration, device pairing via Bonjour |
| **Gateway** | Telegram (long-polling), Discord (Gateway WebSocket), Slack (Socket Mode), WhatsApp (Meta Cloud API), web client with streaming |
| **Autonomous** | Background task engine, scheduled tasks (cron/daily/weekly/interval), daemon mode with Unix socket transport, sleep/wake awareness |

## Download

**The easiest way to use Biscuits is to download the app directly:**

**[biscuitagent.com](https://biscuitagent.com)**

The .app is self-contained -- VM images, resources, and everything you need is bundled. Just download, open, connect your LLM provider, and start working.

## Build from Source

### Prerequisites

- macOS 13.0+ (Ventura or later)
- Xcode 15+ with Swift 5.9
- An LLM API key (Anthropic, OpenAI, Google, DeepSeek, or local via Ollama/LM Studio)

### VM Images

Biscuits runs a lightweight Linux VM using Apple's Virtualization framework. You need two files:

- `vmlinuz` -- Linux kernel image (arm64)
- `rootfs.img` -- Root filesystem image (Alpine Linux recommended)

Place both in `~/Library/Application Support/Biscuits/v2/LinuxVM/`. The build script will bundle them into the .app automatically.

To build your own from Alpine Linux:

1. Download the Alpine Linux mini root filesystem from [alpinelinux.org/downloads](https://alpinelinux.org/downloads/) (select `aarch64` for Apple Silicon)
2. Extract it into a raw disk image (`dd`, `qemu-img`, or similar)
3. Install a kernel package (`linux-virt`) inside the image to get `vmlinuz`
4. Copy both files to the path above

### Build & Run

```bash
git clone https://github.com/user/biscuits.git
cd biscuits
swift build
./build.sh
open Biscuits.app
```

### Configuration

1. Launch the app
2. Select your LLM provider (Anthropic, OpenAI, Google, DeepSeek, Ollama, LM Studio, etc.)
3. Enter your API key (or select a local model)
4. The agent's virtual workspace boots automatically

## Architecture

```
+----------------------------------------------------------+
|                    BiscuitsApp (SwiftUI)                  |
|  AppCoordinator (wires all subsystems at launch)         |
+----------------------------------------------------------+
        |              |              |              |
  +----------+  +----------+  +----------+  +----------+
  | Chat/UI  |  | Agent    |  | VM       |  | Integra- |
  | Layer    |  | Infra    |  | Layer    |  | tions    |
  +----------+  +----------+  +----------+  +----------+
  |ChatViewModel|TaskPlanner|  |VMState   |  |Gateway   |
  |AssistantSvc |GoalStack  |  |LinuxBridge| |LocalServer|
  |StreamParser |SkillEngine|  |VMFileSystem||PluginMgr |
  |ContextCompac|CollabMgr  |  |VM*Apps   |  |Email/Cal |
  +----------+  +----------+  +----------+  +----------+
```

MVVM with a coordinator pattern. `AppCoordinator` initializes 60+ subsystems at launch. `VMState` is the single source of truth for the virtual workspace. The agent loop in `AssistantService` runs a message-tool-message cycle (up to 15 iterations per turn), dispatching tool calls through `AssistantToolRouter` to VM app providers backed by a real Linux VM.

## Platform Gateway

Access your Biscuits agent from any messaging platform:

- **Telegram** -- Long-polling with backpressure control
- **Discord** -- Gateway WebSocket (heartbeat, resume, message create)
- **Slack** -- Socket Mode with signature verification
- **WhatsApp** -- Meta Cloud API with HMAC-SHA256 webhook verification
- **Web** -- Built-in HTTPS + WebSocket server with pairing, streaming, and a modern web client

Enable adapters in Settings, add your bot tokens, and chat with your agent from anywhere.

## Security

Biscuits is built with defense in depth:

- **VM sandbox** -- All agent work happens inside an isolated Linux VM
- **Permission matrix** -- Four tiers (auto, confirm, restricted, blocked) control what the agent can do
- **Shadow mode** -- Preview every action before execution
- **Workspace branching** -- Agent writes go to a branch; you review and merge
- **Keychain storage** -- API keys in macOS Keychain, never in plaintext
- **Encrypted settings** -- Sensitive fields encrypted at rest (AES-256-GCM)
- **Network firewall** -- iptables rules inside the VM restrict outbound traffic
- **Command blocklist** -- Defense-in-depth terminal blocklist (catches `bash -c` wrappers)
- **SSRF protection** -- Browser blocks private IPs, IPv6 loopback, decimal/octal notation, DNS rebinding

## Contributing

Contributions are welcome. To get started:

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/my-feature`)
3. Make your changes and ensure `swift build` passes clean
4. Submit a pull request with a clear description

Please follow existing conventions: `@MainActor` for UI types, Swift actors for I/O, `BiscuitsLog.<category>` for logging, tool providers implementing `VMAppToolProvider`.

## License

Licensed under the [Business Source License 1.1](LICENSE).

- **Licensor:** Benjamin Yu
- **Additional Use Grant:** Personal, educational, and non-commercial use only. No reselling or redistribution for monetary compensation.
- **Change Date:** April 15, 2030
- **Change License:** GPL v2.0 or later

After the Change Date, the code becomes available under the GPL. See [LICENSE](LICENSE) for full terms.
