# vision-analyzer-mcp

Higher-level vision analysis for agent UI automation, visual regression, and
document understanding. An MCP server that exposes layout-aware OCR, heuristic
UI-element detection, pixel diffs, WCAG contrast checks, and before/after UI
comparisons.

**Pairs with `media-processor-mcp`**, which handles the basic image ops
(resize, convert, crop, rotate, metadata, thumbnail, plain-text OCR). This
server does not duplicate any of those — it's the higher-level layer.

## Install

```bash
cd vision-analyzer-mcp
npm install
```

Requires Node.js >= 18. Native dependencies (`sharp` binary) install
automatically; on Apple Silicon Macs the prebuilt binary is used.

## Run

As an MCP server (stdio transport):

```bash
node src/index.js
```

Register in your MCP client's config. Example:

```json
{
  "mcpServers": {
    "vision-analyzer": {
      "command": "node",
      "args": ["/absolute/path/to/vision-analyzer-mcp/src/index.js"]
    }
  }
}
```

## Safety limits

- Rejects images larger than **50 MB**.
- Rejects images with any dimension larger than **20000 px**.
- All outputs are written to explicit paths the caller specifies; no hidden
  side-effects.
- Tesseract OCR workers are pooled per language and terminated on SIGINT/
  SIGTERM so the process exits cleanly.

## Tools

| Tool | Purpose |
|------|---------|
| `vision_describe` | Dimensions, aspect ratio, bytes, orientation, top-5 dominant colors, screenshot-likelihood heuristic. |
| `vision_ocr_layout` | OCR with per-line bounding boxes + confidence, sorted top-to-bottom. |
| `vision_extract_ui_elements` | Heuristic detection of button / input / text / image regions. Not a trained model — treat as candidates. |
| `vision_find_text` | Locate every occurrence of a string on the image, with bboxes. Case-insensitive by default. |
| `vision_diff` | Pixel diff between two images. Returns count, %, combined bbox, optional highlighted PNG. |
| `vision_crop_region` | Crop + save a bbox. |
| `vision_tile` | Split an image into an NxM grid for chunked vision-LLM ingestion. |
| `vision_mask_region` | Paint a solid rectangle over a bbox (privacy redaction). |
| `vision_contrast_check` | WCAG contrast-ratio check between a region's dominant color and a reference color. Reports AA/AAA pass/fail. |
| `vision_extract_colors` | Top-N dominant colors from an image or bbox. |
| `vision_compare_ui_states` | Per-element regression: given two screenshots + a list of element bboxes, reports per-element changed/unchanged. |

## Worked example: did the Submit button move between two screenshots?

**Scenario.** You have `before.png` (pre-deploy) and `after.png` (post-deploy)
and you want to assert that the Submit button is in the same place and says
the same thing.

**Step 1 — find the Submit button in `before.png`:**

```json
{
  "tool": "vision_find_text",
  "arguments": {
    "imagePath": "/tmp/before.png",
    "query": "Submit"
  }
}
```

Response:

```json
{
  "query": "Submit",
  "matchCount": 1,
  "matches": [
    {
      "text": "Submit",
      "bbox": [432, 618, 96, 36],
      "confidence": 92.3
    }
  ]
}
```

**Step 2 — compare the same region in `after.png`:**

```json
{
  "tool": "vision_compare_ui_states",
  "arguments": {
    "beforePath": "/tmp/before.png",
    "afterPath": "/tmp/after.png",
    "elements": [
      { "id": "submit-button", "bbox": [432, 618, 96, 36] }
    ],
    "pixelTolerance": 8
  }
}
```

Response (button unchanged):

```json
{
  "elementCount": 1,
  "changedCount": 0,
  "results": [
    {
      "id": "submit-button",
      "bbox": [432, 618, 96, 36],
      "changedPixels": 2,
      "totalPixels": 3456,
      "percentChanged": 0.0579,
      "changed": false
    }
  ]
}
```

**Step 3 — if `changed: true`, locate where Submit ended up in `after.png`:**

```json
{
  "tool": "vision_find_text",
  "arguments": { "imagePath": "/tmp/after.png", "query": "Submit" }
}
```

Compare the bbox to the original and you have a complete regression report.

## Worked example: accessibility audit on a region

Is white text (`#FFFFFF`) readable against the background of a button?

```json
{
  "tool": "vision_contrast_check",
  "arguments": {
    "imagePath": "/tmp/ui.png",
    "bbox": [432, 618, 96, 36],
    "referenceColor": "#FFFFFF"
  }
}
```

Response:

```json
{
  "contrastRatio": 4.73,
  "wcag": {
    "AANormal": true,
    "AALarge": true,
    "AAANormal": false,
    "AAALarge": true
  }
}
```

AA passes for normal text; AAA does not. The button hits accessibility baseline
but misses the stricter tier.

## Worked example: chunked LLM ingestion of a tall screenshot

A 2000x6000 page screenshot is too tall to embed at full resolution in one
vision-LLM call. Tile it:

```json
{
  "tool": "vision_tile",
  "arguments": {
    "imagePath": "/tmp/page.png",
    "rows": 4,
    "cols": 1,
    "outputDir": "/tmp/page_tiles",
    "basename": "page"
  }
}
```

Produces `page_r0_c0.png` through `page_r3_c0.png`. Feed each to the vision
model separately, then stitch the insights.

## Heuristic detector caveat

`vision_extract_ui_elements` uses grid-variance heuristics (flat bright tiles
→ input field, flat mid-tone tiles → button, high-variance tiles → text). It
works well on flat / modern / Material-style UIs. It will mis-classify:

- Gradient buttons (variance too high → classified as image or text)
- Dense text columns (classified as text, but individual words not separated)
- Dark-mode UIs with subtle borders (button/input distinction weakens)

For trustworthy semantic understanding, pair with a vision LLM or verify
individual elements with `vision_ocr_layout` / `vision_find_text`.

## License

Private / unpublished.
