# media-processor-mcp

Production media-processing MCP server. Everything an agent needs to handle images, audio, and video without shelling out to platform-specific tools.

## Tools

### Image (via sharp — native SIMD, battle-tested in millions of production pipelines)
- `image_resize` — resize with aspect-preserving `fit` modes (inside/outside/cover/contain/fill)
- `image_convert` — jpeg/png/webp/avif/tiff/gif with quality tuning; mozjpeg on JPEG
- `image_crop` — extract a rectangular region
- `image_rotate` — rotate by degrees, or auto-orient from EXIF
- `image_metadata` — width, height, format, channels, color space, density, EXIF tags, GPS
- `image_thumbnail` — 256px-max preview for cards and grids, strips metadata
- `image_exif_scrub` — privacy-preserving strip of EXIF/IPTC/XMP (GPS, camera serial, timestamps)

### OCR (via tesseract.js)
- `image_ocr` — extract text with confidence, supports 100+ languages via Tesseract traineddata

### Audio / Video (via fluent-ffmpeg — requires `ffmpeg` on PATH)
- `media_probe` — ffprobe summary: format, duration, bitrate, per-stream codec / resolution / sample rate / channels
- `audio_transcode` — mp3 / aac / flac / opus / wav with bitrate + sample-rate controls
- `video_extract_audio` — pull the audio track from a video into a standalone file
- `video_extract_frames` — either one-frame-per-N-seconds or N evenly-spaced frames
- `media_trim` — stream-copy trim by start + duration (near-instant, no re-encode)

## Run
```bash
npm install
node src/index.js
```

Requires `ffmpeg` on PATH for audio/video tools. Image + OCR tools work standalone.

## Why it matters
Agents are constantly handed media: screenshots, photos with EXIF-leaked GPS, recorded meetings, screen-capture videos, scanned documents. Without this server, the agent either fails or shells out to `sips` / `ffmpeg` via the terminal tool — both fragile and platform-specific. With this server connected, the agent becomes fluent in media workflows: scrub metadata before sharing a photo, OCR a scanned receipt, extract evenly-spaced frames from a screen recording to summarize what happened, transcode a voice memo into a format the transcription API accepts. Replaces ad-hoc shell commands, proprietary SaaS like CloudConvert (pay-per-file), and brittle per-platform scripts with one deterministic, parameterised interface.

## Notes
- `sharp` ships prebuilt binaries for macOS/Linux/Windows x64 + arm64. No native build step required.
- `tesseract.js` downloads language training data on first use (~10 MB per language).
- `ffmpeg` is not bundled. On macOS: `brew install ffmpeg`. On Debian/Ubuntu: `apt install ffmpeg`.
- All operations are file-in / file-out — no large binary blobs cross the MCP JSON boundary.
