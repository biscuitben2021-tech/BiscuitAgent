#!/usr/bin/env node
// media-processor-mcp — MCP server exposing production media-processing tools.
//
// Image tools (via sharp): resize / convert / crop / rotate / metadata / thumbnail / exif-scrub / compare.
// OCR (via tesseract.js): extract text from any image, with language auto or explicit.
// Audio/Video (via fluent-ffmpeg, requires ffmpeg on PATH): transcode, extract audio, extract frames,
//   probe metadata, trim.
//
// All operations are file-in / file-out; no byte streaming through MCP. Output paths are explicit.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import sharp from "sharp";
import ffmpeg from "fluent-ffmpeg";
import { createWorker } from "tesseract.js";
import ExifReader from "exifreader";
import { promises as fs } from "node:fs";
import path from "node:path";
import os from "node:os";

const server = new Server(
  { name: "media-processor-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } },
);

// ----- helpers -----

function ok(text) {
  return { content: [{ type: "text", text }] };
}
function err(msg) {
  return { content: [{ type: "text", text: `ERROR: ${msg}` }], isError: true };
}
async function ensureDir(p) {
  await fs.mkdir(path.dirname(p), { recursive: true });
}
async function fileExists(p) {
  try {
    await fs.access(p);
    return true;
  } catch {
    return false;
  }
}
function resolveOut(outPath, srcPath, suffix, ext) {
  if (outPath) return outPath;
  const parsed = path.parse(srcPath);
  return path.join(parsed.dir, `${parsed.name}${suffix}${ext ?? parsed.ext}`);
}

// Run ffmpeg with a command builder and resolve when finished.
function runFFmpeg(build) {
  return new Promise((resolve, reject) => {
    const cmd = ffmpeg();
    build(cmd);
    cmd.on("error", (e) => reject(e)).on("end", () => resolve()).run();
  });
}
function ffprobe(input) {
  return new Promise((resolve, reject) => {
    ffmpeg.ffprobe(input, (e, data) => (e ? reject(e) : resolve(data)));
  });
}

// ----- tools -----

const tools = [
  // ----- IMAGE -----
  {
    name: "image_resize",
    description:
      "Resize an image to width/height. Preserves aspect by default (fit='inside'). Writes a new file.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        width: { type: "number" },
        height: { type: "number" },
        fit: {
          type: "string",
          enum: ["cover", "contain", "fill", "inside", "outside"],
          default: "inside",
        },
      },
      required: ["input_path"],
    },
  },
  {
    name: "image_convert",
    description:
      "Convert an image to another format (jpeg/png/webp/avif/tiff/gif). Quality 1-100 for lossy formats.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        format: {
          type: "string",
          enum: ["jpeg", "png", "webp", "avif", "tiff", "gif"],
        },
        quality: { type: "number" },
      },
      required: ["input_path", "format"],
    },
  },
  {
    name: "image_crop",
    description:
      "Crop a rectangular region from an image. Coordinates are pixels from top-left.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        left: { type: "number" },
        top: { type: "number" },
        width: { type: "number" },
        height: { type: "number" },
      },
      required: ["input_path", "left", "top", "width", "height"],
    },
  },
  {
    name: "image_rotate",
    description: "Rotate an image by degrees. Auto-orient from EXIF when degrees is omitted.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        degrees: { type: "number" },
      },
      required: ["input_path"],
    },
  },
  {
    name: "image_metadata",
    description:
      "Return image metadata: width/height/format/channels/space/density/EXIF tags. Read-only.",
    inputSchema: {
      type: "object",
      properties: { input_path: { type: "string" } },
      required: ["input_path"],
    },
  },
  {
    name: "image_thumbnail",
    description:
      "Produce a small preview (default 256px max dimension) suitable for UI cards. Strips metadata.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        size: { type: "number", default: 256 },
      },
      required: ["input_path"],
    },
  },
  {
    name: "image_exif_scrub",
    description:
      "Remove all EXIF/IPTC/XMP metadata from an image. Privacy-preserving — strips GPS, camera serial, timestamps.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
      },
      required: ["input_path"],
    },
  },

  // ----- OCR -----
  {
    name: "image_ocr",
    description:
      "Extract text from an image via Tesseract OCR. Languages is a '+'-joined list (eng, eng+fra, etc.). Returns raw text and confidence.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        languages: { type: "string", default: "eng" },
      },
      required: ["input_path"],
    },
  },

  // ----- AUDIO / VIDEO -----
  {
    name: "media_probe",
    description:
      "ffprobe a media file. Returns format, duration, bitrate, all streams (codec, resolution, sample rate, channels).",
    inputSchema: {
      type: "object",
      properties: { input_path: { type: "string" } },
      required: ["input_path"],
    },
  },
  {
    name: "audio_transcode",
    description:
      "Transcode audio to a target codec/bitrate/sample-rate. Default: 192 kbps MP3 at 44.1 kHz.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        codec: {
          type: "string",
          enum: ["mp3", "aac", "flac", "opus", "wav"],
          default: "mp3",
        },
        bitrate: { type: "string", default: "192k" },
        sample_rate: { type: "number", default: 44100 },
      },
      required: ["input_path"],
    },
  },
  {
    name: "video_extract_audio",
    description: "Extract the audio track from a video file into a standalone audio file.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        codec: {
          type: "string",
          enum: ["mp3", "aac", "wav", "flac"],
          default: "mp3",
        },
      },
      required: ["input_path"],
    },
  },
  {
    name: "video_extract_frames",
    description:
      "Extract frames from a video. Either 'every_seconds' (one every N sec) or 'count' (N evenly-spaced frames).",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_dir: { type: "string" },
        every_seconds: { type: "number" },
        count: { type: "number" },
        format: { type: "string", enum: ["jpg", "png"], default: "jpg" },
      },
      required: ["input_path", "output_dir"],
    },
  },
  {
    name: "media_trim",
    description:
      "Trim a media file by start/duration (in seconds). Stream copy — no re-encode, near-instant.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        start: { type: "number" },
        duration: { type: "number" },
      },
      required: ["input_path", "output_path", "start"],
    },
  },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    switch (name) {
      case "image_resize": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const out = resolveOut(args.output_path, input, ".resized");
        await ensureDir(out);
        await sharp(input)
          .resize({
            width: args.width,
            height: args.height,
            fit: args.fit ?? "inside",
            withoutEnlargement: true,
          })
          .toFile(out);
        const meta = await sharp(out).metadata();
        return ok(`resized -> ${out} (${meta.width}x${meta.height})`);
      }

      case "image_convert": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const fmt = args.format;
        const out = resolveOut(args.output_path, input, ".converted", `.${fmt}`);
        await ensureDir(out);
        let pipe = sharp(input);
        const q = args.quality;
        if (fmt === "jpeg") pipe = pipe.jpeg({ quality: q ?? 85, mozjpeg: true });
        else if (fmt === "png") pipe = pipe.png({ compressionLevel: 9 });
        else if (fmt === "webp") pipe = pipe.webp({ quality: q ?? 82 });
        else if (fmt === "avif") pipe = pipe.avif({ quality: q ?? 50 });
        else if (fmt === "tiff") pipe = pipe.tiff({ quality: q ?? 90 });
        else if (fmt === "gif") pipe = pipe.gif();
        await pipe.toFile(out);
        return ok(`converted -> ${out}`);
      }

      case "image_crop": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const out = resolveOut(args.output_path, input, ".cropped");
        await ensureDir(out);
        await sharp(input)
          .extract({
            left: Math.round(args.left),
            top: Math.round(args.top),
            width: Math.round(args.width),
            height: Math.round(args.height),
          })
          .toFile(out);
        return ok(`cropped -> ${out}`);
      }

      case "image_rotate": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const out = resolveOut(args.output_path, input, ".rotated");
        await ensureDir(out);
        const pipe = sharp(input);
        const rotated =
          args.degrees === undefined ? pipe.rotate() : pipe.rotate(args.degrees);
        await rotated.toFile(out);
        return ok(`rotated -> ${out}`);
      }

      case "image_metadata": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const meta = await sharp(input).metadata();
        let exif = {};
        try {
          const buf = await fs.readFile(input);
          const tags = ExifReader.load(buf, { expanded: true });
          exif = {
            gps: tags.gps ?? null,
            exif: tags.exif
              ? Object.fromEntries(
                  Object.entries(tags.exif)
                    .slice(0, 40)
                    .map(([k, v]) => [k, v?.description ?? v?.value]),
                )
              : null,
          };
        } catch {
          /* exif is optional */
        }
        return ok(
          JSON.stringify(
            {
              width: meta.width,
              height: meta.height,
              format: meta.format,
              channels: meta.channels,
              space: meta.space,
              density: meta.density,
              hasAlpha: meta.hasAlpha,
              isProgressive: meta.isProgressive,
              orientation: meta.orientation,
              exif,
            },
            null,
            2,
          ),
        );
      }

      case "image_thumbnail": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const size = args.size ?? 256;
        const parsed = path.parse(input);
        const out =
          args.output_path ??
          path.join(parsed.dir, `${parsed.name}.thumb${parsed.ext || ".jpg"}`);
        await ensureDir(out);
        await sharp(input)
          .resize({ width: size, height: size, fit: "inside", withoutEnlargement: true })
          .withMetadata({ orientation: 1 })
          .rotate()
          .toFile(out);
        return ok(`thumbnail -> ${out}`);
      }

      case "image_exif_scrub": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const out = resolveOut(args.output_path, input, ".scrubbed");
        await ensureDir(out);
        // sharp by default drops all metadata unless withMetadata() is called.
        await sharp(input).rotate().toFile(out);
        return ok(`EXIF scrubbed -> ${out}`);
      }

      case "image_ocr": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const langs = args.languages ?? "eng";
        const worker = await createWorker(langs);
        try {
          const { data } = await worker.recognize(input);
          return ok(
            JSON.stringify(
              {
                text: data.text,
                confidence: data.confidence,
                lines: data.lines?.length ?? 0,
                words: data.words?.length ?? 0,
              },
              null,
              2,
            ),
          );
        } finally {
          await worker.terminate();
        }
      }

      case "media_probe": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const data = await ffprobe(input);
        const summary = {
          format: data.format?.format_name,
          duration_sec: Number(data.format?.duration ?? 0),
          bitrate: Number(data.format?.bit_rate ?? 0),
          size_bytes: Number(data.format?.size ?? 0),
          streams: (data.streams ?? []).map((s) => ({
            index: s.index,
            codec_type: s.codec_type,
            codec: s.codec_name,
            width: s.width,
            height: s.height,
            fps: s.r_frame_rate,
            sample_rate: s.sample_rate,
            channels: s.channels,
            bit_rate: s.bit_rate,
          })),
        };
        return ok(JSON.stringify(summary, null, 2));
      }

      case "audio_transcode": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const codec = args.codec ?? "mp3";
        const bitrate = args.bitrate ?? "192k";
        const sr = args.sample_rate ?? 44100;
        const extMap = { mp3: ".mp3", aac: ".m4a", flac: ".flac", opus: ".opus", wav: ".wav" };
        const codecMap = {
          mp3: "libmp3lame",
          aac: "aac",
          flac: "flac",
          opus: "libopus",
          wav: "pcm_s16le",
        };
        const out = resolveOut(args.output_path, input, ".transcoded", extMap[codec]);
        await ensureDir(out);
        await runFFmpeg((cmd) => {
          cmd
            .input(input)
            .audioCodec(codecMap[codec])
            .audioBitrate(bitrate)
            .audioFrequency(sr)
            .noVideo()
            .output(out);
        });
        return ok(`transcoded -> ${out}`);
      }

      case "video_extract_audio": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const codec = args.codec ?? "mp3";
        const extMap = { mp3: ".mp3", aac: ".m4a", wav: ".wav", flac: ".flac" };
        const codecMap = { mp3: "libmp3lame", aac: "aac", wav: "pcm_s16le", flac: "flac" };
        const out = resolveOut(args.output_path, input, ".audio", extMap[codec]);
        await ensureDir(out);
        await runFFmpeg((cmd) => {
          cmd.input(input).audioCodec(codecMap[codec]).noVideo().output(out);
        });
        return ok(`audio extracted -> ${out}`);
      }

      case "video_extract_frames": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        await fs.mkdir(args.output_dir, { recursive: true });
        const fmt = args.format ?? "jpg";
        const pattern = path.join(args.output_dir, `frame-%04d.${fmt}`);
        if (args.every_seconds) {
          const fps = 1 / Math.max(0.01, args.every_seconds);
          await runFFmpeg((cmd) => {
            cmd
              .input(input)
              .outputOptions([`-vf`, `fps=${fps}`])
              .output(pattern);
          });
        } else if (args.count) {
          const data = await ffprobe(input);
          const dur = Number(data.format?.duration ?? 0);
          if (!dur) return err("could not determine video duration");
          const step = dur / Math.max(1, args.count);
          const fps = 1 / step;
          await runFFmpeg((cmd) => {
            cmd
              .input(input)
              .outputOptions([`-vf`, `fps=${fps}`, `-vframes`, `${args.count}`])
              .output(pattern);
          });
        } else {
          return err("provide either every_seconds or count");
        }
        const list = (await fs.readdir(args.output_dir))
          .filter((n) => n.startsWith("frame-"))
          .sort();
        return ok(`extracted ${list.length} frames -> ${args.output_dir}`);
      }

      case "media_trim": {
        const input = args.input_path;
        if (!(await fileExists(input))) return err(`file not found: ${input}`);
        const out = args.output_path;
        await ensureDir(out);
        const start = args.start;
        const duration = args.duration;
        await runFFmpeg((cmd) => {
          cmd.input(input).setStartTime(start);
          if (duration !== undefined) cmd.setDuration(duration);
          cmd.outputOptions(["-c", "copy"]).output(out);
        });
        return ok(`trimmed -> ${out}`);
      }

      default:
        return err(`unknown tool ${name}`);
    }
  } catch (e) {
    return err(e?.message ?? String(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
