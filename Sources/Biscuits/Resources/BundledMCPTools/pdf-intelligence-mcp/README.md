# pdf-intelligence-mcp

MCP server for deep PDF operations. Read text with layout preserved, pull tables out of free-form PDFs, fill AcroForm fields, split / merge / rotate / reorder pages, watermark, box-redact, read/write metadata, render pages to PNG, and fall back to macOS Vision OCR when the PDF is image-only.

## Why this exists
Most PDF libraries give you bytes-to-bytes. An agent needs semantics: "what are the column values in this table", "which fields in this form are required", "what did page 3 change between v1 and v2". This server is a single-binary layer that turns a PDF into something an LLM can reason about, without shelling out to Python or a SaaS.

## Tools
| Tool | What it does |
|---|---|
| `pdf_extract_text` | Layout-aware text extraction: sorts items by (y, x), groups into lines within a 2.5pt epsilon. Returns per-page text + raw item positions. |
| `pdf_extract_tables` | X-coordinate histogram clustering → column boundaries; y-epsilon 3.5 for rows. Requires ≥50% cell density per row and ≥2 columns to emit a table. |
| `pdf_read_form` | Enumerate AcroForm fields: name, type (text/checkbox/radio/dropdown/option-list), current value, options, required flag. |
| `pdf_fill_form` | Fill fields by name. Handles PDFTextField / PDFCheckBox / PDFRadioGroup / PDFDropdown / PDFOptionList. Optional `flatten: true` to lock values post-fill. |
| `pdf_split` | Split a PDF into N page-range outputs. Accepts `"1,3,5-7"` syntax or `"all"` / `"*"`. |
| `pdf_merge` | Concatenate N PDFs in order. Preserves document metadata from the first input. |
| `pdf_rotate` | Rotate specified pages by 90 / 180 / 270 degrees. |
| `pdf_reorder` | Reorder pages according to a provided permutation array. |
| `pdf_watermark` | Diagonal rotated text watermark at configurable opacity, angle, font size, position. |
| `pdf_redact_boxes` | Draw opaque rectangles over specified regions. **Warning: this is visual-only; for true redaction, render-to-image + re-embed is the only safe path. The tool surfaces this caveat to the caller.** |
| `pdf_metadata_read` | Read title, author, subject, keywords, creator, producer, creation date, modification date. |
| `pdf_metadata_write` | Set any subset of metadata fields. |
| `pdf_render_page_png` | Render a single page to PNG via `pdftoppm` at configurable DPI. |
| `pdf_ocr_image` | macOS Vision fallback via `VNRecognizeTextRequest`. Returns `{available: false}` on non-macOS so callers can branch without crashing. |

## Install
```bash
cd pdf-intelligence-mcp
npm install
```

External requirements:
- `pdftoppm` (Poppler) on PATH for `pdf_render_page_png`. `brew install poppler`.
- macOS 10.15+ for `pdf_ocr_image`. Other platforms return `{available: false}`.

Register in your MCP client config:
```json
{
  "mcpServers": {
    "pdf-intelligence": {
      "command": "node",
      "args": ["/absolute/path/to/pdf-intelligence-mcp/src/index.js"]
    }
  }
}
```

## Notes
- `pdfjs-dist` is loaded via dynamic import of the `legacy/build/pdf.mjs` entrypoint. The legacy build runs in a plain Node process without worker-thread setup.
- Table extraction uses x-histogram clustering rather than ruling-line detection (pdf.js does not expose drawing operators). This handles the common case of column-aligned text; tables with merged cells or heavy styling may need manual cleanup.
- `pdf_redact_boxes` overlays rectangles. The underlying text still exists in the content stream. For true redaction of sensitive PDFs, use `pdf_render_page_png` → re-embed-as-image → strip text layer.
- All tools accept absolute paths. No path traversal guards — the server is trusted by its MCP host.
- Font embedding uses pdf-lib's default StandardFonts (Helvetica). For CJK / extended Unicode, embed a TTF via pdf-lib's `registerFontkit` (not exposed as a tool yet).
