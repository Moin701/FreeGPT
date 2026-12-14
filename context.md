# FreeGPT — project context & handoff

> **Audience:** the developer (and any future Claude Code session) maintaining
> this package. The full story: what it is, how it works, why it's built this
> way, every file, and what's done vs. pending. Read this first.
>
> **Last updated:** 2026-11-30 (reflects the unpublished `0.2.0` working tree —
> file attachments, system prompt, multi-file, on-device history, S3/Worker
> upload. Published on pub.dev: `0.1.1`.)

---

## 1. Vision

**FreeGPT** lets a Flutter app ask ChatGPT **without an API key, login, or
billing.** It automates the public, **logged-out `chatgpt.com` web app** inside
a hidden `WebView` and returns answers as clean, streamed **Markdown**.

Packaged for pub.dev as `free_gpt`: a developer `import`s it, creates one
object, hosts one invisible WebView, and calls a handful of methods. No UI is
imposed — just functionality.

- **Package:** https://pub.dev/packages/free_gpt (v0.1.1 published; 0.2.0 staged)
- **Repo:** https://github.com/Moin701/FreeGPT
  - `main` — the original Flutter app this grew out of.
  - `package` — **the package** (this branch). Maintain and publish from here.

Best for prototypes, tools, side projects — not high-volume or mission-critical
use (it rides an anonymous, rate-limited web endpoint).

---

## 2. Public API (what users call)

```dart
final gpt = FreeGpt();                        // optional: uploadEndpoint: '<your worker>'

// Host ONE invisible WebView off-screen in the widget tree (REQUIRED — see §4):
//   Positioned(left: -2000, width: 1280, height: 900,
//     child: WebViewWidget(controller: gpt.controller))

await gpt.getStarted();                        // 'online' / 'offline'
final s = await gpt.status();                  // 'online' / 'offline', any time

// Text + optional system prompt + any number of files of any type:
final answer = await gpt.ask(
  'Summarise these',
  systemPrompt: 'Answer in ≤200 words.',       // optional, HARD cap 1000 chars
  filePath: '/path/report.pdf',                // one file, or…
  filePaths: ['/a.png', '/b.docx', '/c.csv'],  // …several (merged in order)
  maxChars: 16000,                             // text-file size ceiling
  onPartial: (soFar) { /* streamed Markdown */ },
);

await gpt.stop();                              // cancel mid-stream → partial so far
await gpt.refresh();                           // clear cookies/cache/storage, fresh session
gpt.dispose();
```

Errors throw `FreeGptException` (switch on `FreeGptErrorKind`). `ask`
auto-initializes, so `getStarted` is optional.

**On-device history** (separate object, nothing uploaded):

```dart
final store = await ConversationStore.open();
final id   = await store.startSession(firstPrompt);     // once per chat
await store.addMessage(id, role: 'user', text: q);
await store.addMessage(id, role: 'assistant', text: a);
final list = await store.listSessions();                 // newest-first metadata
final convo = await store.getConversation(id);           // full chat; .toJson()
await store.deleteSession(id);
await store.close();
```

---

## 3. Repo layout

```
lib/
  free_gpt.dart                 # barrel: exports FreeGpt, exceptions, UsagePing, ConversationStore + models
  src/
    free_gpt.dart               # FreeGpt — the public wrapper + file-attachment pipeline
    chatgpt_web_session.dart    # THE ENGINE — all the WebView scraping/JS (1986 lines)
    free_gpt_exception.dart     # FreeGptException / FreeGptErrorKind
    usage_ping.dart             # anonymous fire-and-forget usage counter
    s3_uploader.dart            # presign → PUT → clean read URL
    office_extract.dart         # pure-Dart docx/xlsx/pptx text + image extraction
    image_grid.dart             # montage embedded images into ≤3 grid sheets
    conversation_store.dart     # SQLite on-device history
example/                        # demo app (chat UI, attachments, system prompt, history drawer)
  lib/main.dart, lib/home_screen.dart
usage_worker/                   # Cloudflare Worker: usage counter + S3 presign/proxy
  src/index.js, wrangler.toml, schema.sql, package.json
tool/office_check.dart          # dev-only assert check for office extraction + montage
pubspec.yaml, README.md, CHANGELOG.md, LICENSE (Apache-2.0)
context.md                      # this file (excluded from pub via .pubignore)
```

---

## 4. Architecture — the engine (`lib/src/chatgpt_web_session.dart`)

The hard part. Loads `https://chatgpt.com/` in an off-screen `webview_flutter`
WebView with a **desktop Chrome UA** and drives the page by injected JS.

**The WebView MUST be hosted in the widget tree** (off-screen is fine) — the
page's JS only runs while the platform view is laid out. Hence the package
exposes `controller` and the consumer hosts one invisible `WebViewWidget`. A
truly headless build would mean swapping to `flutter_inappwebview`'s
`HeadlessInAppWebView` — a big rewrite, deliberately NOT done.

### Round trip (`askText` → `_streamAnswer`)

1. **Per-question code.** Each ask generates a random code (`RSP` + 9 chars).
   The prompt carries a hidden instruction: *"Begin your reply with the exact
   code X, then answer normally."* This tags the answer to its question so a
   previous answer is never shown. Stored on `window.__ttId` / `window.__ttPrompt`.

2. **Submit** (`_submitPrompt` → `_typePrompt` + `_send`). Type into the
   composer, **wait for Send to actually enable** (React disables it for a tick),
   then click **and** press Enter (the first programmatic click gets swallowed).
   Confirm via a ~100 ms poll on `promptSeen`/`streaming`. Lands in ~0.4–1 s.

3. **Streaming** (`_startStreamObserver` + `TTStream` JS channel). A throttled
   (~100 ms) `MutationObserver` pushes DOM snapshots to Dart; Dart coalesces
   `onPartial` to ≥120 ms apart (so a long answer doesn't rebuild the UI every
   token — O(n²)). First token ~1.5–3 s (mostly ChatGPT's own latency).

4. **Finding the answer** — two strategies, both using **`textContent`, never
   `innerText`** (innerText forces a layout reflow that stalls streaming):
   - *Structural* (`freshAnswerNode`): newest assistant node NOT tagged
     `data-tt-seen` (tagged at submit time via `_setPromptContext`). Streams from
     the first token even if the model never echoes the code.
   - *Code-matched* (`window.__ttBubble`): prefer `[data-assistant-markdown-root]`
     whose text begins with the code; fall back to the widest code-prefixed element.
   - *Plain fallback* (`plainAnswer`): for the lightweight logged-out layout that
     renders no markdown root — slice `main`'s text after the prompt.

5. **HTML → Markdown** (`mdBlock`/`mdInline`/`mdList`, shared by stream + final
   via `bubbleMd`): headings, paragraphs, bullets + nested sub-bullets (2-space
   indent), numbered lists, GFM pipe tables, code fences, blockquotes. Stream and
   final are byte-identical (no reformat flash).
   - **Math:** emit only KaTeX's visual half (`.katex-html`) as readable Unicode
     (e.g. `iℏ ∂t∂Ψ = ĤΨ`). Never the `.katex-mathml`/`<annotation>` twin, or the
     glyphs and raw LaTeX collide. (Product choice: readable Unicode over `$…$`.)
   - **Chrome stripping** (`_cleanChrome` + `_chromeLines`): login/upsell lines
     dropped line-by-line.

6. **Login upsell** auto-dismissed (`_dismissLoginUpsell`, `_dismissNotices`) —
   clicks "Stay logged out"/X, removes backdrops. **CAPTCHA/bot-check is NEVER
   solved** → throws `accessRestricted`.

7. **Inactivity timeout** (`generationTimeout`, default **180 s**). A watchdog
   resets on every new token (`bumpIdle`), so an answer of ANY length keeps
   streaming as long as tokens arrive — the timeout only fires on true silence.
   `finalize(reason)` does one polished final read; reasons: `idle-timeout`,
   `settle-stopped`, `settle-nomatch`.

8. **`refresh()`** (`resetSession`) clears cookies, cache, localStorage,
   sessionStorage, indexedDB, reloads a fresh anonymous page.

9. **`stop()`** clicks ChatGPT's own stop button and resolves the in-flight
   answer with the partial so far. `_stopRequested` also ends the whole ask if
   stop lands in the gap between re-asks.

**Dead/legacy in the engine:** `askWithImage` + `_attachImage` /
`_injectImageBytes` / `_awaitAttachmentAccepted` / `_clearStaleAttachments` /
`_waitForSendEnabled` / `_waitForAnswer` — the old in-WebView image-upload path.
`@Deprecated`, no callers (file attachments now go upload→URL). Left in to avoid
touching the working scraper; strip before a clean publish. `_dumpDom` /
`_logPageState` are diagnostics. All debug lines are prefixed `[timetable]`
(incl. `TAIL="…"` tails in `finalize`/`stop`) — strip before publish.

---

## 5. File-by-file

### `lib/free_gpt.dart` (barrel)
Exports: `FreeGpt`; `FreeGptException` + `FreeGptErrorKind`; `UsagePing`;
`ConversationStore`, `SessionMeta`, `StoredMessage`, `Conversation`.

### `lib/src/free_gpt.dart` (the wrapper + attachment pipeline)
`FreeGpt` is a thin wrapper over `ChatGptWebSession` plus all file routing.

- **Constants:** `defaultUploadEndpoint =
  'https://freegpt-usage.freegptt.workers.dev'`; `maxUploadBytes = 20 MB`;
  `maxOfficeImages = 27` (3 sheets × 9); `maxSystemPromptChars = 1000`.
- **`ask(prompt, {systemPrompt, filePath, filePaths, maxChars=16000, onPartial})`:**
  1. Enforce `systemPrompt` ≤ 1000 chars → else `textTooLong`.
  2. Collect non-empty paths (filePath + filePaths).
  3. `Future.wait(_prepareAttachment)` — **all attachments prepared in parallel**,
     order preserved.
  4. Assemble message **in order: systemPrompt → prompt → URL block → extracted
     text**. The URL block carries the directive *"For any images, describe them
     in text only — do NOT re-display/embed/reproduce"* (see §9, the mweb stall).
- **`_prepareAttachment(path, maxChars)` → `({List<String> urls, String text})`:**
  size check (>20 MB → `fileTooLarge`), read bytes, **strict UTF-8 sniff**
  (`_tryDecodeUtf8`): text → reject if > maxChars (`textTooLong`) else return
  inline text. Binary → office ext → `_prepareOffice`; image ext →
  `_uploadImageBytes`; else (PDF, …) upload as-is.
- **`_prepareOffice`:** `OfficeExtract.extract` → montage images via
  `compute(buildMontageSheets, raw)` (off UI thread) → upload sheets in parallel
  → cap text at maxChars → add "grid sheet of numbered images" note. Empty doc →
  `emptyResponse`.
- **`_uploadImageBytes`:** `_compressBytes` (FlutterImageCompress →
  1920px/q70/JPEG; falls back to raw on failure) then `S3Uploader.upload`.
- Helpers: `_extOf`, `_isImageExt` (jpg/jpeg/png/webp/heic/heif/gif/bmp),
  `_isOfficeExt` (docx/xlsx/pptx), `_mimeFor`.
- Passthrough: `getStarted`, `status`, `stop`, `refresh`, `dispose`, `controller`,
  `isReady`.

### `lib/src/chatgpt_web_session.dart`
The engine (§4). Public: `initialize`, `isOnline`, `askText`, `stop`,
`resetSession`, `dispose`, `controller`, `isReady`. Tunables on the ctor:
`chatGptUrl`, `pageLoadTimeout` (60 s), `composerTimeout` (45 s),
`generationTimeout` (180 s).

### `lib/src/free_gpt_exception.dart`
`FreeGptErrorKind`: webViewFailure, chatGptUnavailable, loginRequired,
accessRestricted, generationTimeout, emptyResponse, requestInProgress,
**fileReadFailure, fileTooLarge, textTooLong, uploadFailure, invalidJson**,
unknown. `FreeGptException(kind, message, {details, cause})` with `isRetryable`.

### `lib/src/usage_ping.dart`
`UsagePing.fire()` — fire-and-forget POST to the Worker `/ping` once per
successful first submit. Sends **no data** (empty `{}`), never awaited, all
errors swallowed, 5 s timeout. Opt out: `UsagePing.enabled = false`.

### `lib/src/s3_uploader.dart`
`S3Uploader.upload({bytes, ext, contentType, endpoint})`: GET
`$endpoint/presign?ext=&ct=` → `{putUrl, fileUrl}` → PUT bytes straight to S3
(bypasses Worker) → return `fileUrl` (the clean `/f/<uuid>.ext` read URL). Uses
`dart:io HttpClient` (no new dep). Errors → `uploadFailure`.

### `lib/src/office_extract.dart`
Pure-Dart OOXML extraction (`archive` + `xml`, no native libs). `extract(bytes,
ext)` → `OfficeContent(text, images)`. Text: docx = `<w:p>` lines joining `<w:t>`;
pptx = `<a:t>` per slide in numeric order; xlsx = sharedStrings + inline/numeric
cell values. `findAllElements(..., namespace: '*')` to dodge namespace prefixes.
Images: raster files under any `*/media/` folder (png/jpg/jpeg/gif/bmp/webp);
vector (emf/wmf/svg) skipped.

### `lib/src/image_grid.dart`
Top-level `buildMontageSheets(List<Uint8List>) → List<Uint8List>` (runs in a
`compute` isolate). 3 cols, 9/sheet, ≤3 sheets (27 images), 768 px cells,
10 px pad, white bg, each cell numbered red (`arial24`), JPEG q82. Sizes itself
to the count (short last sheet uses fewer cols/rows). Uses `package:image`.

### `lib/src/conversation_store.dart`
SQLite (`sqflite`) on-device history at `getDatabasesPath()/free_gpt_history.db`.
Tables: `sessions(id TEXT PK, title, created_at, updated_at)`,
`messages(id PK AUTOINCREMENT, session_id, role, text, at)` + indexes
`idx_msg_session(session_id, at)`, `idx_sessions_updated(updated_at)`. API:
`open`, `startSession(firstPrompt)` (id = hex-time + 8 rand hex; title = first
non-empty line ≤48 chars), `addMessage`, `listSessions` (newest-first,
metadata-only with COUNT subquery — fast/low-memory), `getConversation`
(full + `toJson()`), `deleteSession`, `close`. Read-only history; no resume.

### `usage_worker/src/index.js` (Cloudflare Worker)
D1-backed. Routes:
- `POST /ping` → bump global `ask` counter.
- `GET /count` → `{count}`.
- `GET /presign?ext=&ct=` → `{putUrl, fileUrl, ct, key}`. `putUrl` = 5-min
  presigned PUT to the **private** bucket; `fileUrl` = clean `/f/<uuid>.ext` on
  this domain. Sanitizes ext/ct.
- `GET /f/<uuid.ext>` → validates the UUID regex (no path traversal), signs an
  internal S3 GET via `aws4fetch`, streams bytes back with the right MIME + CORS.
  **Why the proxy:** ChatGPT's fetcher balks at long presigned S3 URLs
  (`?X-Amz-Signature=…`) but reads a clean short URL (user-tested). Bucket stays
  private. `MIME` map keys the content-type off the extension.
- Secrets (set via `wrangler secret put`): `AWS_ACCESS_KEY_ID`,
  `AWS_SECRET_ACCESS_KEY`, `AWS_REGION` (ap-southeast-1), `S3_BUCKET`
  (freegpt-uploads-01). D1 binding `freegpt_usage`
  (id 95093144-4d3f-434d-8b90-3a65a9fa9ed4). Deployed to the user's **own** AWS
  account (799118588443, IAM user `CodingAgent`).

### `example/lib/main.dart` (demo, 462 lines)
`ChatPage` chat UI: message list + streaming, status, refresh. Methods:
`_editSystemPrompt` (dialog, maxLength 1000), `_pickFile`
(`FilePicker.platform.pickFiles`, appends), `_removeAttachment`, `_send`
(creates session on first message, records user+assistant, calls `_gpt.ask` with
systemPrompt + filePaths + onPartial), `_stop`, `_openConversation` (→ read-only
`ConversationViewPage` with "View JSON"), `_buildDrawer` (3-line hamburger: New
chat + session list + delete), `_refresh` (resets `_sessionId`). Deps:
`flutter_markdown`, `file_picker`.

### `tool/office_check.dart`
Dev-only. Asserts docx/pptx/xlsx text+image extraction and montage counts
(2→1, 10→2, 40→3 sheets). Run: `dart run --enable-asserts tool/office_check.dart
<fixtures-dir>`. Last run: PASSED.

---

## 6. The file-attachment pipeline (how a file reaches ChatGPT)

```
file → size>20MB? → fileTooLarge
     → UTF-8 decodable?
         YES → text: >maxChars? → textTooLong ; else inline into prompt
         NO (binary):
           docx/xlsx/pptx → extract text + raster images
                            → montage images → ≤3 grid JPEGs → upload (parallel)
                            → text capped + "grid of numbered images" note
           image          → compress (1920/q70/JPEG) → upload
           else (PDF, …)  → upload as-is
upload = presign → PUT to private S3 → clean /f/<uuid>.ext read URL (2-hour life)
```

Final message order: **systemPrompt → prompt → URL block (+ no-redisplay
directive) → extracted text**. Multiple files: all prepared in parallel,
URLs/texts merged in path order.

**Key constraint (user-tested, in memory):** logged-out ChatGPT reads a file
from a SHORT CLEAN public URL ending in the extension (`/f/uuid.pdf`) — NOT a
long presigned S3 URL. It reads images, PDF, XML, plain text from a URL, but
**cannot** read binary Office (.docx/.xlsx/.pptx) from a URL — hence local
extraction for those.

---

## 7. Backend (S3 + Worker), capacity

- **Storage:** private S3 bucket `freegpt-uploads-01` (ap-southeast-1), **1-day
  lifecycle** delete. User is on AWS new-account credit tier ($100 credit).
- **Binding meter is egress** (100 GB/mo free); storage never binds with the
  1-day expiry. 20 MB/file cap blocks movies.
- **Runtime:** Cloudflare Worker (free tier, 100k req/day) — chosen over AWS
  Lambda/Docker for zero-ops `wrangler deploy`. Worker is JS only (no
  Java/Spring); that's independent of the user learning backend elsewhere.

---

## 8. Planned, NOT yet built — multi-provider gateway

Designed in detail, no code yet. Add 2 models beside the ChatGPT WebView:
**Qwen3-27B** and **GPT-OSS-120B**, served via **Cerebras + Groq**, 22 API keys
(11 + 11), behind a Worker `/chat` gateway so the app just picks a model.

Locked design:
- **Route:** payload has `image_url` → **force Cerebras-Qwen** (only vision combo;
  no cross-provider fallback for images, only key-rotation). Else per-model
  provider order (qwen → [Cerebras, Groq]; gpt-oss-120b → [Cerebras, Groq],
  order tunable).
- **Keys:** Worker secrets `CEREBRAS_KEYS`/`GROQ_KEYS` (JSON arrays), random pick,
  429/5xx failover across keys then providers.
- **Streaming = probe-then-commit:** check upstream status (catches ~99% of 429s
  pre-stream → transparent failover), buffer first token, then pipe. Mid-stream
  death (rare) → app one-shot retry in a thin `ModelClient`.
- **Capacity:** Qwen effectively unlimited; GPT-OSS-120B ~17.6K answers/day
  (token-bound).

---

## 9. The journey (decisions — so they aren't re-litigated)

- **No API, by design.** OpenAI API route explicitly rejected.
- **Logged-out ChatGPT CAN read a URL** — user-tested (Cloudinary). The format
  matters: clean short URL works, long presigned S3 URL fails. → Worker proxy.
- **Office over URL fails** → pure-Dart local extraction + image montage.
- **mweb DIL render stall:** logged-out mweb's `conversation-source-dil-*.js`
  throws "DIL container measurement failed … Timed out 10000ms" when rendering
  many fetched images. Montage (27→3) did NOT fix it; an A/B test proved
  **text-only completes, images stall**. Fix = the "describe in text only, do NOT
  re-display" directive in the URL block. Then finished in ~25 s.
- **Submit latency** (~6 s → ~0.5 s): first Send click was swallowed; fixed with
  wait-for-enabled + click + Enter.
- **Streaming `innerText` → `textContent`** everywhere (innerText reflow stalled
  long answers into "dump at once").
- **Per-question code is load-bearing** — do not remove.
- **Math:** readable Unicode (user choice over LaTeX); stacked fractions flatten.
- **AWS account migrated** off the friend's account to the user's own; friend's
  bucket/IAM/local creds cleaned up (user ran the destructive commands manually).

---

## 10. Known limitations / gotchas

- **Publishing must run from a folder WITHOUT a trailing space** (`/home/.../TP `
  breaks `dart pub publish`). Maintain in `~/freegpt`. `git` is unaffected.
- **Hosting requirement:** consumer must place one invisible `WebViewWidget`.
- **Long conversations slow down** (page keeps every turn) → `refresh()`.
- **Rate limits / bot-check** → `accessRestricted` (never bypassed).
- **Android-first.** Other platforms depend on `webview_flutter` support.
- **sqflite is a native plugin** → the history feature needs a full
  `flutter run` (hot restart won't load it). **History not yet device-tested.**
- **ToS gray area** — the maintainer's responsibility.

---

## 11. Maintaining & publishing

```bash
flutter analyze lib && (cd example && flutter analyze lib)
cd example && flutter run -d <device-id>        # needs a device
# worker:
cd usage_worker && npx wrangler deploy
# publish (from a clean-named folder): bump pubspec version + CHANGELOG, commit, push
git checkout package && git pull && flutter pub get
dart pub publish                                 # browser login; permanent!
```

---

## 12. Backlog / next steps

- **Build the multi-provider `/chat` gateway** (§8) + thin `ModelClient`.
- **Device-test the conversation-history feature** (full rebuild).
- **Before publish:** strip `[timetable]` debug logging (incl. TAIL lines);
  strip the dead `askWithImage`/image-injection path.
  ~~README section for attachments, `systemPrompt`, `uploadEndpoint`,
  `ConversationStore`; bump install snippet to 0.2.0~~ — **done** (2026-12-14).
- **Package rename** (user asked — pub.dev names are permanent; would mean a new
  package + discontinue `free_gpt`). Decide before more installs accrue.
- Optional: detach `AdministratorAccess` from `CodingAgent` IAM user; headless
  variant via `flutter_inappwebview`; a `Stream<String>` API alongside `onPartial`.
