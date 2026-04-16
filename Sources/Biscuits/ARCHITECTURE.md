# Biscuits v2 — VM Architecture

## Concept

The app has two main areas:
1. **Chat** — where 90% of interaction happens. Simple question → answer in chat. Complex task → agent works in VM, result card pops up in chat with "Open in Workspace" button.
2. **Workspace** — a virtual computer the user and agent share. Looks like a simplified macOS. Has a dock, windows, and apps.

## Two Layers, One State

```
┌─────────────────────┐    ┌─────────────────────┐
│   User (GUI)        │    │   Agent (MCP)        │
│   Sees windows,     │    │   Calls tools like   │
│   clicks buttons,   │    │   code_create,       │
│   edits documents   │    │   browser_search,    │
│   in the VM         │    │   notes_write        │
└────────┬────────────┘    └────────┬────────────┘
         │                          │
         └────────┬─────────────────┘
                  ▼
         ┌────────────────┐
         │   VMState      │
         │   (single      │
         │   source of    │
         │   truth)       │
         └────────────────┘
```

Both the user and the agent read/write the same `VMState`. When the agent creates a file, the user sees it appear. When the user edits a document, the agent can read the changes.

## File Structure

```
Sources/
├── Core/
│   ├── BiscuitsFoundation.swift    — storage, logging, helpers
│   └── BiscuitsSettings.swift      — settings, profiles, settings store
├── Assistant/
│   ├── AssistantModels.swift       — messages, tool calls, conversations
│   ├── AssistantService.swift      — sends messages, handles tool loop
│   └── AssistantToolRouter.swift   — dispatches tools to VM apps
├── Chat/
│   └── ChatViewModel.swift         — chat UI state
├── Setup/
│   └── SetupFlow.swift             — 2-step onboarding
├── Tasks/
│   └── SavedTask.swift             — simple automation sequences
├── Plugins/
│   └── PluginModels.swift          — app store, install states, gallery
└── VM/
    ├── VMModels.swift              — windows, notifications, clipboard, sessions
    ├── VMState.swift               — observable state + session store
    ├── VMAppProtocol.swift         — VMApp protocol + registry + MCP helpers
    ├── VMFileSystem.swift          — sandboxed file operations
    ├── VMMCPServer.swift           — routes all agent tool calls
    └── Apps/
        ├── VMFilesApp.swift        — 9 tools: list, read, write, delete, move, etc.
        ├── VMBrowserApp.swift      — 5 tools: navigate, search, read page, etc.
        ├── VMNotesApp.swift        — 7 tools: create, open, edit, append, save, etc.
        ├── VMCodeEditorApp.swift   — 7 tools: create, open, view, edit, insert, save, etc.
        └── VMTerminalApp.swift     — 4 tools: run (sandboxed), read, clear, echo
```

## Profiles

Each profile stores: name, color, model provider, API key, model name, automation mode, special instructions. Switching profiles switches the entire assistant configuration. Conversations are tagged with profile IDs.

## How the Agent Controls the VM

The agent has 40 MCP tools across 6 categories:

**System (8):** vm_open_app, vm_close_app, vm_list_windows, vm_focus_window, vm_clipboard_read, vm_clipboard_write, vm_status, vm_get_state

**Files (9):** files_list, files_read, files_write, files_append, files_delete, files_move, files_mkdir, files_search, files_info

**Browser (5):** browser_navigate, browser_search, browser_read_page, browser_history, browser_back

**Notes (7):** notes_create, notes_open, notes_read, notes_edit, notes_append, notes_save, notes_list

**Code (7):** code_create, code_open, code_view, code_write, code_edit, code_insert, code_save

**Terminal (4):** terminal_run, terminal_read, terminal_clear, terminal_echo

Every tool returns plain text. No vision needed. Any model (Claude, GPT, Ollama, etc.) can drive the VM through these tools.

## Security

- All file operations sandboxed to ~/Library/Application Support/Biscuits/v2/VMFiles/
- Terminal only allows: ls, cat, head, tail, wc, grep, find, echo, pwd, date
- Browser is read-only (no form submission)
- "Ask first" mode requires approval for write operations
- Path traversal (..) blocked at the file system layer
