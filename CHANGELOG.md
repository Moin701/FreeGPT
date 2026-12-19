## 0.2.3

- Ran `dart format` across the package. Whitespace-only. No API or behavior change.

## 0.2.2

- Bumped `image`, `flutter_image_compress`, `sqflite` constraints to pick up latest compatible patch/minor releases.
- Switched `Color` import from `package:flutter/material.dart` to `dart:ui` to drop a deprecation lint. No behavior change.

## 0.2.1

- Metadata-only: repository default branch now points at the published package for pub.dev verification. No code changes.

## 0.2.0

File attachments, system prompts, multi-file support, and on-device history.

- **Attach any file to `ask`.** Pass one with `filePath`, or several with `filePaths` — images, PDFs, Office documents (`.docx` / `.xlsx` / `.pptx`), text, CSV, JSON, source code. Any type. Multiple files are prepared in parallel.
- **Text files merged on-device.** Anything that decodes as valid UTF-8 is read locally and folded straight into the prompt. Over `maxChars` (default 16,000) → rejected cleanly with `FreeGptErrorKind.textTooLong`, never silently truncated.
- **Images, PDFs, and Office documents handled automatically.** Images are compressed (1920 px / q70 JPEG). Office files have their text and embedded images extracted on-device — pure Dart, no native libs. Everything else is uploaded as-is. Files over 20 MB are rejected with `FreeGptErrorKind.fileTooLarge`.
- **System prompts.** `ask(systemPrompt: ...)` sets standing instructions per call. Hard-capped at 1,000 characters.
- **On-device conversation history.** New `ConversationStore` — SQLite-backed, read-only playback. List, fetch, and delete sessions. Never leaves the device.
- **Pluggable upload endpoint.** `uploadEndpoint` on the `FreeGpt` constructor defaults to a hosted Cloudflare Worker, so attachments work out of the box. Point it at your own to self-host. No cloud credentials ever touch the app.
- **New error kinds:** `fileReadFailure`, `fileTooLarge`, `textTooLong`, `uploadFailure`.
- Removed legacy on-device OCR (ML Kit + PDF libraries) and an unused internal image pipeline — attachments now go straight to the model over the network.

## 0.1.1

Streaming reliability and performance.

- **Structural answer detection** replaces string-matching the prompt. Fixes slow first tokens, the "whole answer dumps at once" case, and wasted re-asks.
- **Inactivity-based generation timeout.** An answer of any length keeps streaming as long as tokens keep arriving — a long reply is never cut off mid-stream.
- **`onPartial` coalesced to ~8 updates per second**, so a long answer no longer rebuilds the consumer UI on every token. The final answer is always delivered.
- **`stop()` reliably ends the whole ask.** Page load no longer times out on `refresh()` when the reload skips the navigation callback.
- Anonymous, opt-out usage ping (fire-and-forget, sends no data). Disable with `UsagePing.enabled = false`.

## 0.1.0

Initial release.

- `FreeGpt` with four methods: `getStarted`, `status`, `ask`, `refresh`.
- Keyless AI from Flutter — no API key, no account, no billing.
- `ask(..., onPartial:)` streams the answer token by token as clean Markdown — headings, bullets, nested sub-bullets, tables, readable math.
- `refresh()` clears cookies, cache, and storage for a fresh anonymous session.
- Typed errors via `FreeGptException` and `FreeGptErrorKind`.
