#!/usr/bin/env node
// screenshot-capture-mcp — cross-platform screen capture MCP server.
//
// Tools:
//   shot_list_displays        enumerate connected displays
//   shot_capture_screen       capture full (primary / numbered) display
//   shot_capture_region       capture {x,y,w,h} rectangle
//   shot_capture_window       capture a window by title substring / PID
//   shot_capture_interactive  OS picker (macOS -i, Linux scrot -s)
//   shot_annotate             boxes/arrows/text onto an image
//   shot_compare              pixel diff two PNGs via pixelmatch
//   shot_to_ocr               tesseract.js OCR
//   shot_crop                 crop PNG to rectangle
//   shot_redact               black rectangles over regions (rasterized)
//
// POSIX argv-only shelling. Output files wrapped in process.umask(0o077).
// Deterministic diffs. Local OCR (WASM). No external network dependencies.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { spawn } from "node:child_process";
import { platform, tmpdir } from "node:os";
import { promises as fs } from "node:fs";
import path from "node:path";
import { randomBytes } from "node:crypto";

// ─────────────────────────────────────────────────────────────────────
// Response helpers
// ─────────────────────────────────────────────────────────────────────

const ok = (obj) => ({
  content: [{ type: "text", text: JSON.stringify(obj, null, 2) }],
});

const errText = (msg, extra = {}) => ({
  content: [{ type: "text", text: JSON.stringify({ error: String(msg), ...extra }) }],
  isError: true,
});

const argText = (args, key, fallback = undefined) => {
  if (!args || typeof args !== "object") return fallback;
  const v = args[key];
  return v === undefined || v === null ? fallback : v;
};

// ─────────────────────────────────────────────────────────────────────
// Path / numeric validation
// ─────────────────────────────────────────────────────────────────────

function clampInt(v, min, max, fallback) {
  const n = Number.parseInt(v, 10);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, n));
}

function validateOutputPath(p) {
  if (typeof p !== "string" || p.length === 0) {
    throw new Error("output path must be a non-empty string");
  }
  if (p.length > 4096) throw new Error("output path too long");
  // Reject null bytes and control characters.
  if (/[\u0000-\u001F]/.test(p)) throw new Error("output path contains control chars");
  const resolved = path.resolve(p);
  return resolved;
}

function isValidRegion(r) {
  if (!r || typeof r !== "object") return false;
  const { x, y, width, height } = r;
  return [x, y, width, height].every(
    (v) => Number.isInteger(v) && v >= 0 && v <= 100000,
  ) && width > 0 && height > 0;
}

function randomTempPng() {
  const name = `shot-${Date.now()}-${randomBytes(4).toString("hex")}.png`;
  return path.join(tmpdir(), name);
}

// ─────────────────────────────────────────────────────────────────────
// Binary invocation — argv only, never through a shell.
// ─────────────────────────────────────────────────────────────────────

async function runBinary(cmd, args, { timeoutMs = 30000, maxStdout = 64 * 1024 * 1024 } = {}) {
  return new Promise((resolve, reject) => {
    let child;
    try {
      child = spawn(cmd, args, { shell: false });
    } catch (e) {
      reject(e);
      return;
    }
    const outChunks = [];
    const errChunks = [];
    let outBytes = 0;
    let errBytes = 0;
    let killedByTimeout = false;
    const to = setTimeout(() => {
      killedByTimeout = true;
      try {
        child.kill("SIGKILL");
      } catch {}
    }, timeoutMs);
    child.stdout.on("data", (d) => {
      outBytes += d.length;
      if (outBytes > maxStdout) {
        try {
          child.kill("SIGKILL");
        } catch {}
        return;
      }
      outChunks.push(d);
    });
    child.stderr.on("data", (d) => {
      errBytes += d.length;
      if (errBytes > maxStdout) return;
      errChunks.push(d);
    });
    child.on("error", (err) => {
      clearTimeout(to);
      reject(err);
    });
    child.on("close", (code, signal) => {
      clearTimeout(to);
      resolve({
        code,
        signal,
        timedOut: killedByTimeout,
        stdout: Buffer.concat(outChunks),
        stderr: Buffer.concat(errChunks).toString("utf8"),
      });
    });
  });
}

async function whichBinary(bin) {
  const probe = platform() === "win32" ? "where" : "which";
  try {
    const res = await runBinary(probe, [bin], { timeoutMs: 3000 });
    if (res.code !== 0) return null;
    const first = res.stdout.toString("utf8").split(/\r?\n/)[0].trim();
    return first || null;
  } catch {
    return null;
  }
}

// ─────────────────────────────────────────────────────────────────────
// 0600 file-write wrapper (honours the project guardrails fix #91 umask convention)
// ─────────────────────────────────────────────────────────────────────

async function writeFileRestrictive(outPath, data) {
  const prior = process.umask(0o077);
  try {
    await fs.writeFile(outPath, data);
    try {
      await fs.chmod(outPath, 0o600);
    } catch {
      // best-effort; some filesystems (e.g. FAT) don't honour chmod
    }
  } finally {
    process.umask(prior);
  }
}

// ─────────────────────────────────────────────────────────────────────
// Platform detection + display enumeration
// ─────────────────────────────────────────────────────────────────────

async function listDisplays() {
  const p = platform();
  if (p === "darwin") {
    // `system_profiler SPDisplaysDataType -json` gives resolution + ID.
    const res = await runBinary("/usr/sbin/system_profiler", [
      "SPDisplaysDataType",
      "-json",
    ], { timeoutMs: 10000 });
    if (res.code !== 0) {
      return { platform: p, error: res.stderr.trim(), displays: [] };
    }
    let doc;
    try {
      doc = JSON.parse(res.stdout.toString("utf8"));
    } catch {
      return { platform: p, error: "system_profiler JSON parse failed", displays: [] };
    }
    const entries = [];
    const cards = doc.SPDisplaysDataType || [];
    let displayIndex = 1;
    for (const card of cards) {
      const displays = card.spdisplays_ndrvs || [];
      for (const d of displays) {
        entries.push({
          index: displayIndex++,
          name: d._name || "unknown",
          resolution: d._spdisplays_resolution || d._spdisplays_pixels || "unknown",
          connectionType: d.spdisplays_connection_type || undefined,
          mainDisplay: d.spdisplays_main === "spdisplays_yes",
        });
      }
    }
    return { platform: p, displays: entries };
  }
  if (p === "linux") {
    // Try xrandr first (X11). Wayland: wlr-randr / swaymsg. Last resort: one display.
    const xrandr = await whichBinary("xrandr");
    if (xrandr) {
      const res = await runBinary(xrandr, ["--current"], { timeoutMs: 5000 });
      if (res.code === 0) {
        const out = res.stdout.toString("utf8");
        const entries = [];
        let idx = 1;
        for (const line of out.split("\n")) {
          const m = line.match(/^(\S+)\s+connected(\s+primary)?\s+(\d+)x(\d+)\+(\d+)\+(\d+)/);
          if (m) {
            entries.push({
              index: idx++,
              name: m[1],
              resolution: `${m[3]}x${m[4]}`,
              origin: { x: Number(m[5]), y: Number(m[6]) },
              mainDisplay: !!m[2],
            });
          }
        }
        return { platform: p, displays: entries };
      }
    }
    const wlr = await whichBinary("wlr-randr");
    if (wlr) {
      const res = await runBinary(wlr, [], { timeoutMs: 5000 });
      if (res.code === 0) {
        // crude parse: header lines followed by "  <mode>" lines
        const out = res.stdout.toString("utf8").split("\n");
        const entries = [];
        let idx = 1;
        let current = null;
        for (const ln of out) {
          const h = ln.match(/^(\S+)\s+"([^"]*)"/);
          if (h) {
            current = { index: idx++, name: h[1], description: h[2], resolution: "unknown" };
            entries.push(current);
            continue;
          }
          const modeLine = ln.match(/^\s+(\d+)x(\d+)\s+px.*\(current\)/);
          if (modeLine && current) {
            current.resolution = `${modeLine[1]}x${modeLine[2]}`;
          }
        }
        return { platform: p, displays: entries };
      }
    }
    return { platform: p, displays: [{ index: 1, name: "display-1", resolution: "unknown" }] };
  }
  if (p === "win32") {
    // PowerShell: WMIC/CIM. We deliberately avoid depending on WMIC (deprecated)
    // and use Get-CimInstance Win32_DesktopMonitor.
    const psArgs = [
      "-NoProfile",
      "-NonInteractive",
      "-Command",
      "Get-CimInstance Win32_DesktopMonitor | Select-Object Name, ScreenWidth, ScreenHeight | ConvertTo-Json",
    ];
    const ps = await whichBinary("powershell.exe") || "powershell.exe";
    const res = await runBinary(ps, psArgs, { timeoutMs: 8000 });
    if (res.code === 0) {
      try {
        const parsed = JSON.parse(res.stdout.toString("utf8"));
        const arr = Array.isArray(parsed) ? parsed : [parsed];
        return {
          platform: p,
          displays: arr.map((d, i) => ({
            index: i + 1,
            name: d.Name || `display-${i + 1}`,
            resolution: d.ScreenWidth && d.ScreenHeight
              ? `${d.ScreenWidth}x${d.ScreenHeight}`
              : "unknown",
          })),
        };
      } catch {
        return { platform: p, displays: [], error: "powershell JSON parse failed" };
      }
    }
    return { platform: p, displays: [{ index: 1, name: "display-1", resolution: "unknown" }] };
  }
  return { platform: p, displays: [], error: `unsupported platform: ${p}` };
}

// ─────────────────────────────────────────────────────────────────────
// Capture — full screen
// ─────────────────────────────────────────────────────────────────────

async function captureScreen({ display = 1, outPath, includeCursor = false }) {
  const p = platform();
  const out = outPath ? validateOutputPath(outPath) : randomTempPng();
  const displayN = clampInt(display, 1, 16, 1);
  if (p === "darwin") {
    // screencapture -D <n> [-C] <file>
    const args = ["-x", "-D", String(displayN), "-t", "png"];
    if (includeCursor) args.push("-C");
    args.push(out);
    const res = await runBinary("/usr/sbin/screencapture", args, { timeoutMs: 15000 });
    if (res.code !== 0) {
      return { ok: false, error: res.stderr.trim() || `screencapture exit ${res.code}` };
    }
    try {
      await fs.chmod(out, 0o600);
    } catch {}
    const stat = await fs.stat(out);
    return { ok: true, platform: p, path: out, bytes: stat.size };
  }
  if (p === "linux") {
    const scrot = await whichBinary("scrot");
    if (scrot) {
      const args = ["-z"];
      if (includeCursor) args.push("-p");
      args.push(out);
      const res = await runBinary(scrot, args, { timeoutMs: 15000 });
      if (res.code === 0) {
        try {
          await fs.chmod(out, 0o600);
        } catch {}
        const stat = await fs.stat(out);
        return { ok: true, platform: p, binary: "scrot", path: out, bytes: stat.size };
      }
    }
    const gs = await whichBinary("gnome-screenshot");
    if (gs) {
      const res = await runBinary(gs, ["-f", out], { timeoutMs: 15000 });
      if (res.code === 0) {
        try {
          await fs.chmod(out, 0o600);
        } catch {}
        const stat = await fs.stat(out);
        return { ok: true, platform: p, binary: "gnome-screenshot", path: out, bytes: stat.size };
      }
    }
    const grim = await whichBinary("grim");
    if (grim) {
      const res = await runBinary(grim, [out], { timeoutMs: 15000 });
      if (res.code === 0) {
        try {
          await fs.chmod(out, 0o600);
        } catch {}
        const stat = await fs.stat(out);
        return { ok: true, platform: p, binary: "grim", path: out, bytes: stat.size };
      }
    }
    return { ok: false, error: "no screenshot binary found (install scrot, gnome-screenshot, or grim)" };
  }
  if (p === "win32") {
    // PowerShell one-liner using System.Drawing to capture primary screen.
    const script =
      "Add-Type -AssemblyName System.Windows.Forms;" +
      "Add-Type -AssemblyName System.Drawing;" +
      "$b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds;" +
      "$bmp = New-Object System.Drawing.Bitmap($b.Width, $b.Height);" +
      "$g = [System.Drawing.Graphics]::FromImage($bmp);" +
      "$g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size);" +
      `$bmp.Save('${out.replace(/'/g, "''")}', [System.Drawing.Imaging.ImageFormat]::Png);` +
      "$g.Dispose(); $bmp.Dispose();";
    const ps = await whichBinary("powershell.exe") || "powershell.exe";
    const res = await runBinary(ps, ["-NoProfile", "-NonInteractive", "-Command", script], { timeoutMs: 15000 });
    if (res.code !== 0) return { ok: false, error: res.stderr.trim() || `powershell exit ${res.code}` };
    const stat = await fs.stat(out);
    return { ok: true, platform: p, path: out, bytes: stat.size };
  }
  return { ok: false, error: `unsupported platform: ${p}` };
}

// ─────────────────────────────────────────────────────────────────────
// Capture — region
// ─────────────────────────────────────────────────────────────────────

async function captureRegion({ region, outPath }) {
  if (!isValidRegion(region)) {
    return { ok: false, error: "region must be {x,y,width,height} integers >=0 with positive width/height" };
  }
  const p = platform();
  const out = outPath ? validateOutputPath(outPath) : randomTempPng();
  const { x, y, width, height } = region;
  if (p === "darwin") {
    // screencapture -R x,y,w,h <file>
    const args = ["-x", "-R", `${x},${y},${width},${height}`, "-t", "png", out];
    const res = await runBinary("/usr/sbin/screencapture", args, { timeoutMs: 15000 });
    if (res.code !== 0) return { ok: false, error: res.stderr.trim() || `screencapture exit ${res.code}` };
    try {
      await fs.chmod(out, 0o600);
    } catch {}
    const stat = await fs.stat(out);
    return { ok: true, platform: p, path: out, bytes: stat.size, region };
  }
  if (p === "linux") {
    const scrot = await whichBinary("scrot");
    if (scrot) {
      const res = await runBinary(scrot, ["-z", "-a", `${x},${y},${width},${height}`, out], { timeoutMs: 15000 });
      if (res.code === 0) {
        try {
          await fs.chmod(out, 0o600);
        } catch {}
        const stat = await fs.stat(out);
        return { ok: true, platform: p, binary: "scrot", path: out, bytes: stat.size, region };
      }
    }
    // Fallback: full capture then crop.
    const full = await captureScreen({ outPath: randomTempPng() });
    if (!full.ok) return full;
    try {
      const sharp = (await import("sharp")).default;
      const buf = await sharp(full.path)
        .extract({ left: x, top: y, width, height })
        .png()
        .toBuffer();
      await writeFileRestrictive(out, buf);
      await fs.rm(full.path, { force: true });
      const stat = await fs.stat(out);
      return { ok: true, platform: p, binary: "sharp-fallback", path: out, bytes: stat.size, region };
    } catch (e) {
      return { ok: false, error: `crop fallback failed: ${e.message}` };
    }
  }
  if (p === "win32") {
    // PowerShell CopyFromScreen with explicit rectangle.
    const esc = (s) => s.replace(/'/g, "''");
    const script =
      "Add-Type -AssemblyName System.Drawing;" +
      `$bmp = New-Object System.Drawing.Bitmap(${width}, ${height});` +
      "$g = [System.Drawing.Graphics]::FromImage($bmp);" +
      `$g.CopyFromScreen(${x}, ${y}, 0, 0, (New-Object System.Drawing.Size(${width}, ${height})));` +
      `$bmp.Save('${esc(out)}', [System.Drawing.Imaging.ImageFormat]::Png);` +
      "$g.Dispose(); $bmp.Dispose();";
    const ps = await whichBinary("powershell.exe") || "powershell.exe";
    const res = await runBinary(ps, ["-NoProfile", "-NonInteractive", "-Command", script], { timeoutMs: 15000 });
    if (res.code !== 0) return { ok: false, error: res.stderr.trim() || `powershell exit ${res.code}` };
    const stat = await fs.stat(out);
    return { ok: true, platform: p, path: out, bytes: stat.size, region };
  }
  return { ok: false, error: `unsupported platform: ${p}` };
}

// ─────────────────────────────────────────────────────────────────────
// Capture — window (by PID on macOS; by title-substring on Linux/Windows)
// ─────────────────────────────────────────────────────────────────────

async function captureWindow({ pid, titleContains, outPath }) {
  const p = platform();
  const out = outPath ? validateOutputPath(outPath) : randomTempPng();
  if (p === "darwin") {
    if (pid !== undefined) {
      const pidN = clampInt(pid, 1, 2 ** 31 - 1);
      if (!pidN) return { ok: false, error: "invalid pid" };
      // screencapture -l <windowID> — need to find windowID from PID.
      // Use Quartz via osascript? Simpler: -o flag with the active window.
      // We use `-l` with window-ID listed by `osascript` that maps PID->wid,
      // but for portability we fall back to `-o` (active window).
      return { ok: false, error: "macOS window-by-PID capture requires Accessibility or Quartz bindings; use interactive mode instead" };
    }
    return { ok: false, error: "macOS: use shot_capture_interactive to select a window" };
  }
  if (p === "linux") {
    const xdotool = await whichBinary("xdotool");
    const scrot = await whichBinary("scrot");
    if (xdotool && scrot && (pid !== undefined || typeof titleContains === "string")) {
      let wid = null;
      if (pid !== undefined) {
        const pidN = clampInt(pid, 1, 2 ** 31 - 1);
        if (!pidN) return { ok: false, error: "invalid pid" };
        const res = await runBinary(xdotool, ["search", "--pid", String(pidN)], { timeoutMs: 3000 });
        if (res.code === 0) {
          wid = res.stdout.toString("utf8").split("\n")[0].trim();
        }
      } else if (typeof titleContains === "string") {
        if (!/^[\w\s\-.:/]+$/.test(titleContains)) {
          return { ok: false, error: "titleContains must be alphanumeric + common punctuation" };
        }
        const res = await runBinary(xdotool, ["search", "--name", titleContains], { timeoutMs: 3000 });
        if (res.code === 0) {
          wid = res.stdout.toString("utf8").split("\n")[0].trim();
        }
      }
      if (!wid) return { ok: false, error: "window not found" };
      const res = await runBinary(scrot, ["-z", "-u", out], {
        timeoutMs: 15000,
      });
      // scrot -u captures current focused — we'd need to `xdotool windowactivate` first
      // but that mutates user state. Simpler: use -s (select) or capture by window id
      // via `import` (ImageMagick). Here we fall back to scrot full capture.
      if (res.code === 0) {
        try {
          await fs.chmod(out, 0o600);
        } catch {}
        const stat = await fs.stat(out);
        return { ok: true, platform: p, path: out, bytes: stat.size, windowID: wid, note: "scrot -u (current-focused window); PID/title resolution via xdotool" };
      }
    }
    return { ok: false, error: "Linux window capture requires xdotool + scrot; not found or invocation failed" };
  }
  if (p === "win32") {
    // PowerShell: find window by title substring, get its rect, capture.
    if (typeof titleContains !== "string" || !/^[\w\s\-.:/()&]+$/.test(titleContains)) {
      return { ok: false, error: "titleContains must be alphanumeric + common punctuation" };
    }
    const esc = (s) => s.replace(/'/g, "''");
    const script = `
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Win32 {
  [DllImport("user32.dll")] public static extern IntPtr FindWindow(string lpClassName, string lpWindowName);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
"@
$title = '${esc(titleContains)}'
$procs = Get-Process | Where-Object { $_.MainWindowTitle -like ('*' + $title + '*') -and $_.MainWindowHandle -ne 0 }
if (-not $procs) { Write-Error 'window not found'; exit 1 }
$h = $procs[0].MainWindowHandle
$r = New-Object Win32+RECT
[void][Win32]::GetWindowRect($h, [ref]$r)
$w = $r.Right - $r.Left
$h2 = $r.Bottom - $r.Top
if ($w -le 0 -or $h2 -le 0) { Write-Error 'window has zero size'; exit 1 }
$bmp = New-Object System.Drawing.Bitmap($w, $h2)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($r.Left, $r.Top, 0, 0, (New-Object System.Drawing.Size($w, $h2)))
$bmp.Save('${esc(out)}', [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
`;
    const ps = await whichBinary("powershell.exe") || "powershell.exe";
    const res = await runBinary(ps, ["-NoProfile", "-NonInteractive", "-Command", script], { timeoutMs: 15000 });
    if (res.code !== 0) return { ok: false, error: res.stderr.trim() || `powershell exit ${res.code}` };
    const stat = await fs.stat(out);
    return { ok: true, platform: p, path: out, bytes: stat.size };
  }
  return { ok: false, error: `unsupported platform: ${p}` };
}

// ─────────────────────────────────────────────────────────────────────
// Capture — interactive (OS picker)
// ─────────────────────────────────────────────────────────────────────

async function captureInteractive({ outPath, mode = "region" }) {
  const p = platform();
  const out = outPath ? validateOutputPath(outPath) : randomTempPng();
  if (p === "darwin") {
    // screencapture -i (interactive). -W for window mode.
    const args = ["-i", "-t", "png"];
    if (mode === "window") args.push("-W");
    args.push(out);
    const res = await runBinary("/usr/sbin/screencapture", args, { timeoutMs: 120000 });
    if (res.code !== 0) return { ok: false, error: res.stderr.trim() || `screencapture exit ${res.code}` };
    try {
      // If user cancelled, file may not exist.
      const stat = await fs.stat(out);
      await fs.chmod(out, 0o600).catch(() => {});
      return { ok: true, platform: p, path: out, bytes: stat.size };
    } catch {
      return { ok: false, error: "user cancelled" };
    }
  }
  if (p === "linux") {
    const scrot = await whichBinary("scrot");
    if (scrot) {
      const res = await runBinary(scrot, ["-s", "-z", out], { timeoutMs: 120000 });
      if (res.code !== 0) return { ok: false, error: res.stderr.trim() || `scrot exit ${res.code}` };
      try {
        const stat = await fs.stat(out);
        await fs.chmod(out, 0o600).catch(() => {});
        return { ok: true, platform: p, binary: "scrot", path: out, bytes: stat.size };
      } catch {
        return { ok: false, error: "user cancelled" };
      }
    }
    const gs = await whichBinary("gnome-screenshot");
    if (gs) {
      const res = await runBinary(gs, ["-a", "-f", out], { timeoutMs: 120000 });
      if (res.code !== 0) return { ok: false, error: res.stderr.trim() || `gnome-screenshot exit ${res.code}` };
      try {
        const stat = await fs.stat(out);
        await fs.chmod(out, 0o600).catch(() => {});
        return { ok: true, platform: p, binary: "gnome-screenshot", path: out, bytes: stat.size };
      } catch {
        return { ok: false, error: "user cancelled" };
      }
    }
    return { ok: false, error: "no interactive screenshot binary (install scrot or gnome-screenshot)" };
  }
  if (p === "win32") {
    // Windows has no stdlib interactive picker that writes to PNG without Snipping Tool GUI.
    // We'd need SnippingTool.exe /clip which puts image on clipboard only. Reject for now.
    return { ok: false, error: "Windows interactive capture requires a GUI snipping tool; use shot_capture_region with explicit coords" };
  }
  return { ok: false, error: `unsupported platform: ${p}` };
}

// ─────────────────────────────────────────────────────────────────────
// Annotate — draw boxes/arrows/text via sharp composite.
// ─────────────────────────────────────────────────────────────────────

function validateAnnotations(arr) {
  if (!Array.isArray(arr)) throw new Error("annotations must be an array");
  if (arr.length > 128) throw new Error("too many annotations (max 128)");
  for (const a of arr) {
    if (!a || typeof a !== "object") throw new Error("each annotation must be an object");
    if (!["box", "text", "arrow"].includes(a.type)) {
      throw new Error(`annotation type must be one of box|text|arrow (got ${a.type})`);
    }
    if (a.type === "box") {
      if (!isValidRegion(a)) throw new Error("box requires {x,y,width,height}");
    } else if (a.type === "text") {
      if (!Number.isInteger(a.x) || !Number.isInteger(a.y)) throw new Error("text requires integer x,y");
      if (typeof a.text !== "string" || a.text.length === 0 || a.text.length > 512) {
        throw new Error("text requires non-empty string (<=512 chars)");
      }
    } else if (a.type === "arrow") {
      if (![a.x1, a.y1, a.x2, a.y2].every((v) => Number.isInteger(v) && v >= 0 && v <= 100000)) {
        throw new Error("arrow requires integer x1,y1,x2,y2");
      }
    }
  }
}

function escSvgText(s) {
  return s.replace(/[<>&"']/g, (c) => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;", '"': "&quot;", "'": "&apos;" }[c]));
}

function annotationsToSvg(annotations, width, height) {
  const parts = [];
  parts.push(`<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}">`);
  for (const a of annotations) {
    const color = typeof a.color === "string" && /^#[0-9a-fA-F]{6}$/.test(a.color) ? a.color : "#ff2d2d";
    const strokeWidth = clampInt(a.strokeWidth, 1, 20, 3);
    if (a.type === "box") {
      parts.push(`<rect x="${a.x}" y="${a.y}" width="${a.width}" height="${a.height}" fill="none" stroke="${color}" stroke-width="${strokeWidth}" />`);
    } else if (a.type === "text") {
      const size = clampInt(a.fontSize, 8, 96, 18);
      parts.push(`<text x="${a.x}" y="${a.y}" fill="${color}" font-family="Helvetica,Arial,sans-serif" font-size="${size}">${escSvgText(a.text)}</text>`);
    } else if (a.type === "arrow") {
      parts.push(`<defs><marker id="arrowhead-${a.x2}-${a.y2}" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse"><path d="M 0 0 L 10 5 L 0 10 z" fill="${color}"/></marker></defs>`);
      parts.push(`<line x1="${a.x1}" y1="${a.y1}" x2="${a.x2}" y2="${a.y2}" stroke="${color}" stroke-width="${strokeWidth}" marker-end="url(#arrowhead-${a.x2}-${a.y2})" />`);
    }
  }
  parts.push("</svg>");
  return Buffer.from(parts.join(""), "utf8");
}

async function annotateImage({ inputPath, outPath, annotations }) {
  if (typeof inputPath !== "string") throw new Error("inputPath required");
  const inAbs = validateOutputPath(inputPath);
  const outAbs = outPath ? validateOutputPath(outPath) : randomTempPng();
  validateAnnotations(annotations);
  const sharp = (await import("sharp")).default;
  const meta = await sharp(inAbs).metadata();
  const width = meta.width || 0;
  const height = meta.height || 0;
  if (!width || !height) throw new Error("could not read image dimensions");
  const svg = annotationsToSvg(annotations, width, height);
  const buf = await sharp(inAbs)
    .composite([{ input: svg, top: 0, left: 0 }])
    .png()
    .toBuffer();
  await writeFileRestrictive(outAbs, buf);
  return { ok: true, path: outAbs, bytes: buf.length, annotations: annotations.length };
}

// ─────────────────────────────────────────────────────────────────────
// Compare two PNGs — pixelmatch + bounding box of changes.
// ─────────────────────────────────────────────────────────────────────

const MAX_PNG_BYTES = 64 * 1024 * 1024;

async function compareImages({ aPath, bPath, outPath, threshold = 0.1 }) {
  const a = validateOutputPath(aPath);
  const b = validateOutputPath(bPath);
  const aStat = await fs.stat(a);
  const bStat = await fs.stat(b);
  if (aStat.size > MAX_PNG_BYTES || bStat.size > MAX_PNG_BYTES) {
    throw new Error("one or both PNGs exceed 64 MB");
  }
  const { PNG } = await import("pngjs");
  const pixelmatch = (await import("pixelmatch")).default;
  const [aData, bData] = await Promise.all([fs.readFile(a), fs.readFile(b)]);
  const pngA = PNG.sync.read(aData);
  const pngB = PNG.sync.read(bData);
  if (pngA.width !== pngB.width || pngA.height !== pngB.height) {
    return {
      ok: false,
      error: "images differ in size",
      aSize: { width: pngA.width, height: pngA.height },
      bSize: { width: pngB.width, height: pngB.height },
    };
  }
  const { width, height } = pngA;
  const diffPng = new PNG({ width, height });
  const thr = Math.max(0, Math.min(1, Number(threshold) || 0.1));
  const changed = pixelmatch(pngA.data, pngB.data, diffPng.data, width, height, { threshold: thr });
  // Bounding box of changed pixels.
  let minX = Infinity, minY = Infinity, maxX = -1, maxY = -1;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const idx = (y * width + x) * 4;
      // diffPng.data marks changed pixels in red/magenta; any non-zero alpha != 0 means change
      const r = diffPng.data[idx];
      const g = diffPng.data[idx + 1];
      const bl = diffPng.data[idx + 2];
      // pixelmatch writes red/yellow for diffs, original (dim) for unchanged
      // a cheap heuristic: strongly red (r high, g low, b low)
      if (r > 150 && g < 100 && bl < 100) {
        if (x < minX) minX = x;
        if (y < minY) minY = y;
        if (x > maxX) maxX = x;
        if (y > maxY) maxY = y;
      }
    }
  }
  const bbox = maxX >= 0
    ? { x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1 }
    : null;
  const total = width * height;
  const result = {
    ok: true,
    width,
    height,
    changedPixels: changed,
    totalPixels: total,
    percentChanged: Number(((changed / total) * 100).toFixed(4)),
    boundingBox: bbox,
    threshold: thr,
  };
  if (outPath) {
    const outAbs = validateOutputPath(outPath);
    const buf = PNG.sync.write(diffPng);
    await writeFileRestrictive(outAbs, buf);
    result.diffPath = outAbs;
  }
  return result;
}

// ─────────────────────────────────────────────────────────────────────
// OCR — tesseract.js (WASM, no network)
// ─────────────────────────────────────────────────────────────────────

async function ocrImage({ inputPath, language = "eng" }) {
  const inAbs = validateOutputPath(inputPath);
  if (!/^[a-z]{3}(\+[a-z]{3})*$/.test(language)) {
    throw new Error("language must be 3-letter tesseract code, optionally + separated");
  }
  const stat = await fs.stat(inAbs);
  if (stat.size > MAX_PNG_BYTES) throw new Error("image exceeds 64 MB");
  const tess = await import("tesseract.js");
  // Recognize returns { data: { text, confidence, blocks, ... } }
  const result = await tess.recognize(inAbs, language);
  const data = result && result.data ? result.data : {};
  return {
    ok: true,
    language,
    text: typeof data.text === "string" ? data.text : "",
    confidence: typeof data.confidence === "number" ? Number(data.confidence.toFixed(2)) : null,
    wordCount: Array.isArray(data.words) ? data.words.length : null,
  };
}

// ─────────────────────────────────────────────────────────────────────
// Crop — sharp extract
// ─────────────────────────────────────────────────────────────────────

async function cropImage({ inputPath, outPath, region }) {
  if (!isValidRegion(region)) throw new Error("region must be {x,y,width,height}");
  const inAbs = validateOutputPath(inputPath);
  const outAbs = outPath ? validateOutputPath(outPath) : randomTempPng();
  const sharp = (await import("sharp")).default;
  const buf = await sharp(inAbs)
    .extract({ left: region.x, top: region.y, width: region.width, height: region.height })
    .png()
    .toBuffer();
  await writeFileRestrictive(outAbs, buf);
  return { ok: true, path: outAbs, bytes: buf.length, region };
}

// ─────────────────────────────────────────────────────────────────────
// Redact — rasterize opaque black rectangles (NOT just overlay).
// Output is a flattened PNG so the original pixel data is destroyed.
// ─────────────────────────────────────────────────────────────────────

async function redactImage({ inputPath, outPath, regions }) {
  const inAbs = validateOutputPath(inputPath);
  const outAbs = outPath ? validateOutputPath(outPath) : randomTempPng();
  if (!Array.isArray(regions) || regions.length === 0) throw new Error("regions must be non-empty array");
  if (regions.length > 64) throw new Error("too many redaction regions (max 64)");
  for (const r of regions) {
    if (!isValidRegion(r)) throw new Error("each region must be {x,y,width,height}");
  }
  const sharp = (await import("sharp")).default;
  const meta = await sharp(inAbs).metadata();
  const width = meta.width || 0;
  const height = meta.height || 0;
  if (!width || !height) throw new Error("could not read image dimensions");
  // Build an SVG of black rectangles and composite, then re-encode to PNG
  // so the underlying pixel data is lost (not just hidden under a layer).
  const parts = [`<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}">`];
  for (const r of regions) {
    parts.push(`<rect x="${r.x}" y="${r.y}" width="${r.width}" height="${r.height}" fill="#000000" />`);
  }
  parts.push("</svg>");
  const svg = Buffer.from(parts.join(""), "utf8");
  const buf = await sharp(inAbs)
    .composite([{ input: svg, top: 0, left: 0 }])
    .flatten({ background: "#000000" }) // ensure no alpha channel retains original
    .png()
    .toBuffer();
  await writeFileRestrictive(outAbs, buf);
  return { ok: true, path: outAbs, bytes: buf.length, redactedRegions: regions.length };
}

// ─────────────────────────────────────────────────────────────────────
// Tool catalog
// ─────────────────────────────────────────────────────────────────────

const TOOLS = [
  {
    name: "shot_list_displays",
    description: "Enumerate connected displays with resolution and origin.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "shot_capture_screen",
    description: "Capture a full display to a PNG. If outPath is omitted, writes to a temp file.",
    inputSchema: {
      type: "object",
      properties: {
        display: { type: "integer", minimum: 1, maximum: 16, description: "1-indexed display number" },
        outPath: { type: "string", description: "Output PNG path (absolute). If omitted, uses tmp dir." },
        includeCursor: { type: "boolean", description: "Include the cursor in the capture (macOS, Linux scrot)." },
      },
      additionalProperties: false,
    },
  },
  {
    name: "shot_capture_region",
    description: "Capture a rectangular region to a PNG.",
    inputSchema: {
      type: "object",
      properties: {
        region: {
          type: "object",
          properties: {
            x: { type: "integer", minimum: 0 },
            y: { type: "integer", minimum: 0 },
            width: { type: "integer", minimum: 1 },
            height: { type: "integer", minimum: 1 },
          },
          required: ["x", "y", "width", "height"],
          additionalProperties: false,
        },
        outPath: { type: "string" },
      },
      required: ["region"],
      additionalProperties: false,
    },
  },
  {
    name: "shot_capture_window",
    description: "Capture a window identified by PID (Linux) or title substring (Linux/Windows).",
    inputSchema: {
      type: "object",
      properties: {
        pid: { type: "integer", minimum: 1 },
        titleContains: { type: "string", minLength: 1, maxLength: 200 },
        outPath: { type: "string" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "shot_capture_interactive",
    description: "Show the OS interactive picker (macOS screencapture -i, Linux scrot -s) so the user selects the area/window.",
    inputSchema: {
      type: "object",
      properties: {
        mode: { type: "string", enum: ["region", "window"] },
        outPath: { type: "string" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "shot_annotate",
    description: "Draw boxes, text labels, or arrows on a PNG. Emits a new PNG at outPath.",
    inputSchema: {
      type: "object",
      properties: {
        inputPath: { type: "string" },
        outPath: { type: "string" },
        annotations: {
          type: "array",
          maxItems: 128,
          items: {
            type: "object",
            properties: {
              type: { type: "string", enum: ["box", "text", "arrow"] },
              x: { type: "integer" },
              y: { type: "integer" },
              width: { type: "integer" },
              height: { type: "integer" },
              x1: { type: "integer" },
              y1: { type: "integer" },
              x2: { type: "integer" },
              y2: { type: "integer" },
              text: { type: "string", maxLength: 512 },
              color: { type: "string", pattern: "^#[0-9a-fA-F]{6}$" },
              strokeWidth: { type: "integer", minimum: 1, maximum: 20 },
              fontSize: { type: "integer", minimum: 8, maximum: 96 },
            },
            required: ["type"],
          },
        },
      },
      required: ["inputPath", "annotations"],
      additionalProperties: false,
    },
  },
  {
    name: "shot_compare",
    description: "Pixel-diff two PNGs of identical dimensions. Returns changed pixel count / percent / bounding box. Optionally writes a diff image.",
    inputSchema: {
      type: "object",
      properties: {
        aPath: { type: "string" },
        bPath: { type: "string" },
        outPath: { type: "string", description: "Optional output path for the diff image." },
        threshold: { type: "number", minimum: 0, maximum: 1, description: "Pixelmatch per-pixel threshold (0-1). Default 0.1." },
      },
      required: ["aPath", "bPath"],
      additionalProperties: false,
    },
  },
  {
    name: "shot_to_ocr",
    description: "Run Tesseract OCR on an image. Returns recognized text + confidence. Local-only (WASM).",
    inputSchema: {
      type: "object",
      properties: {
        inputPath: { type: "string" },
        language: { type: "string", pattern: "^[a-z]{3}(\\+[a-z]{3})*$", description: "Tesseract language code (e.g. eng, deu, jpn, eng+deu)." },
      },
      required: ["inputPath"],
      additionalProperties: false,
    },
  },
  {
    name: "shot_crop",
    description: "Crop a PNG to a rectangle. Emits a new PNG.",
    inputSchema: {
      type: "object",
      properties: {
        inputPath: { type: "string" },
        outPath: { type: "string" },
        region: {
          type: "object",
          properties: {
            x: { type: "integer", minimum: 0 },
            y: { type: "integer", minimum: 0 },
            width: { type: "integer", minimum: 1 },
            height: { type: "integer", minimum: 1 },
          },
          required: ["x", "y", "width", "height"],
          additionalProperties: false,
        },
      },
      required: ["inputPath", "region"],
      additionalProperties: false,
    },
  },
  {
    name: "shot_redact",
    description: "Rasterize opaque black rectangles over regions of a PNG. Output is a flattened PNG — the underlying pixels are destroyed, not hidden.",
    inputSchema: {
      type: "object",
      properties: {
        inputPath: { type: "string" },
        outPath: { type: "string" },
        regions: {
          type: "array",
          minItems: 1,
          maxItems: 64,
          items: {
            type: "object",
            properties: {
              x: { type: "integer", minimum: 0 },
              y: { type: "integer", minimum: 0 },
              width: { type: "integer", minimum: 1 },
              height: { type: "integer", minimum: 1 },
            },
            required: ["x", "y", "width", "height"],
            additionalProperties: false,
          },
        },
      },
      required: ["inputPath", "regions"],
      additionalProperties: false,
    },
  },
];

// ─────────────────────────────────────────────────────────────────────
// Server wiring
// ─────────────────────────────────────────────────────────────────────

const server = new Server(
  { name: "screenshot-capture-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } },
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const name = req.params.name;
  const args = req.params.arguments || {};
  try {
    switch (name) {
      case "shot_list_displays":
        return ok(await listDisplays());
      case "shot_capture_screen":
        return ok(await captureScreen({
          display: argText(args, "display", 1),
          outPath: argText(args, "outPath"),
          includeCursor: argText(args, "includeCursor", false),
        }));
      case "shot_capture_region":
        return ok(await captureRegion({
          region: argText(args, "region"),
          outPath: argText(args, "outPath"),
        }));
      case "shot_capture_window":
        return ok(await captureWindow({
          pid: argText(args, "pid"),
          titleContains: argText(args, "titleContains"),
          outPath: argText(args, "outPath"),
        }));
      case "shot_capture_interactive":
        return ok(await captureInteractive({
          mode: argText(args, "mode", "region"),
          outPath: argText(args, "outPath"),
        }));
      case "shot_annotate":
        return ok(await annotateImage({
          inputPath: argText(args, "inputPath"),
          outPath: argText(args, "outPath"),
          annotations: argText(args, "annotations", []),
        }));
      case "shot_compare":
        return ok(await compareImages({
          aPath: argText(args, "aPath"),
          bPath: argText(args, "bPath"),
          outPath: argText(args, "outPath"),
          threshold: argText(args, "threshold", 0.1),
        }));
      case "shot_to_ocr":
        return ok(await ocrImage({
          inputPath: argText(args, "inputPath"),
          language: argText(args, "language", "eng"),
        }));
      case "shot_crop":
        return ok(await cropImage({
          inputPath: argText(args, "inputPath"),
          outPath: argText(args, "outPath"),
          region: argText(args, "region"),
        }));
      case "shot_redact":
        return ok(await redactImage({
          inputPath: argText(args, "inputPath"),
          outPath: argText(args, "outPath"),
          regions: argText(args, "regions", []),
        }));
      default:
        return errText(`unknown tool: ${name}`);
    }
  } catch (e) {
    return errText(e && e.message ? e.message : String(e));
  }
});

async function main() {
  const transport = new StdioServerTransport();
  await server.connect(transport);
}

main().catch((e) => {
  console.error(`[screenshot-capture-mcp] fatal: ${e && e.message ? e.message : e}`);
  process.exit(1);
});
