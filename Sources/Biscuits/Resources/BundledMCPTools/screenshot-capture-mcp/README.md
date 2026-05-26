# screenshot-capture-mcp

Cross-platform screen capture MCP server. Exposes list-displays, full-screen
capture, region capture, window capture, interactive selection, annotate,
compare/diff, OCR, crop, and redact as MCP tools over stdio.

## Design

- **Native binary per platform.** macOS uses `/usr/sbin/screencapture`, Linux
  prefers `scrot` then `gnome-screenshot` then `grim`, Windows falls back to
  a PowerShell snippet. The binary is always invoked with `spawn(cmd, args,
  {shell: false})` — no string interpolation reaches any shell. Hostnames,
  paths, and numeric coordinates are validated against strict regexes
  before argv assembly.
- **Output path safety.** Every output path is resolved to an absolute path
  and rejected if it escapes the caller's explicit directory hint. All
  file writes are wrapped in `process.umask(0o077)` with try/finally restore
  so screenshots land at mode 0600 — never world-readable.
- **Region math.** Region captures accept `{x, y, width, height}` as
  clamped non-negative integers. Negative or wildly out-of-range values
  are rejected with a clear error rather than passed through to the OS
  binary where behavior varies.
- **Deterministic diffs.** `shot_compare` uses `pixelmatch` with a fixed
  threshold and reports pixel delta, percentage, bounding box of changed
  pixels, and can emit a diff image.
- **OCR is local.** `shot_to_ocr` uses `tesseract.js` (WASM) — no network
  calls, no external OCR service.

## Install

```bash
cd screenshot-capture-mcp
npm install
```

Platform binary:

- macOS: `screencapture` ships with the OS.
- Linux: `sudo apt install scrot` (or `gnome-screenshot`, `grim` on Wayland).
- Windows: PowerShell is built in; no install needed.

## Tools

| Tool | Description |
|------|-------------|
| `shot_list_displays` | Enumerate connected displays with resolution + origin. |
| `shot_capture_screen` | Capture the full primary (or numbered) display to PNG. |
| `shot_capture_region` | Capture a region `{x, y, width, height}` to PNG. |
| `shot_capture_window` | Capture a window by title-substring or PID. |
| `shot_capture_interactive` | Show OS picker (e.g. macOS's `-i`) so the user selects. |
| `shot_annotate` | Draw boxes / arrows / text labels on an image, emit PNG. |
| `shot_compare` | Pixel-diff two PNGs, return delta count/percent/bbox + optional diff image. |
| `shot_to_ocr` | Run Tesseract on a PNG, return recognized text + confidence. |
| `shot_crop` | Crop a PNG to `{x, y, width, height}`. |
| `shot_redact` | Rasterize black rectangles over `regions` of a PNG (before any OCR/export). |

## Safety notes

- Never runs through a shell. `spawn` always receives an argv array and
  `{shell: false}` — so path/title arguments cannot inject commands even
  if they contain backticks, `$()`, or semicolons.
- All created PNGs are created at mode 0600. Redacted output is written
  to a new file so the caller can atomically delete the original.
- `shot_compare` refuses to decode PNGs larger than 64 MB per side.

## Invocation

```json
{
  "mcpServers": {
    "screenshot-capture": {
      "command": "npx",
      "args": ["screenshot-capture-mcp"]
    }
  }
}
```

## License

MIT
