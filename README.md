# free_gpt

**Ask AI from Flutter — no API key, no account, no bill.**

You need AI somewhere in your app: a summary, a classification, a natural-language answer, a bit of reasoning on something a user typed. The OpenAI-API route means signing up, holding a key, paying per request, and watching the credit meter the moment real users show up.

`free_gpt` skips all of that. One import, and you're asking AI:

```dart
final answer = await FreeGpt().ask(
  'Summarise this PDF in 5 bullets.',
  filePath: '/path/report.pdf',
);
```

Answers stream back as clean **Markdown** — headings, bullets, tables, readable math.

> **What this is.** A drop-in way to add AI features to any Flutter app, from the smallest tool to a shipped product. Keyless, accountless, free at the point of use.
>
> **What this isn't.** A replacement for the OpenAI API — the underlying endpoint is anonymous and rate-limited. And responses are **text-only**: `free_gpt` does not generate files, images, audio, or video. For anything beyond text, pair it with another tool.

---

## Why free_gpt

- **Attach anything, up to 20 MB per file.** Images, PDFs, Office documents (`.docx` / `.xlsx` / `.pptx`), text, CSV, JSON, source code. Routed and prepared automatically.
- **No output-length cap.** Answers stream as long as the model keeps generating. The 180-second timeout is inactivity-based, not length-based — replies past 11,000 characters have streamed through cleanly in testing.
- **Zero setup.** No API key, no account, no billing. Nothing to run out of the day your app takes off.
- **Streamed Markdown.** `onPartial` delivers the answer token by token, already formatted.
- **System prompts.** Standing instructions per call, up to 1,000 characters.
- **On-device history.** SQLite-backed, read-only playback. Never leaves the device.
- **Tiny surface.** Four methods: `getStarted`, `status`, `ask`, `refresh`.

### Capacity at a glance

| Limit | Value | What it caps |
| --- | ---: | --- |
| Output length | **Unlimited** | Streams until the model stops (or goes idle for 180 s). |
| Attached file size | **20 MB** | Per file, any type. |
| Attached text file | **16,000 chars** | Per text / code / CSV / JSON file. Configurable via `maxChars`. Rejected cleanly over the limit — never silently truncated. |
| System prompt | **1,000 chars** | Standing-instruction length. |

---

## Install

```yaml
dependencies:
  free_gpt: ^0.2.0
  webview_flutter: ^4.14.1
```

One-time setup is a single invisible widget mounted anywhere in your tree. See [`example/`](example/) for the 10-line integration.

---

## Use

```dart
final gpt = FreeGpt();

final answer = await gpt.ask(
  'Explain how a CPU cache works, with a comparison table.',
  systemPrompt: 'Answer in under 150 words.',
  filePaths: ['/path/report.pdf', '/path/data.csv'],
  onPartial: (soFar) => setState(() => _answer = soFar),
);
```

The whole API in one call: prompt, optional system prompt, any number of files, a streaming callback. Render the returned Markdown with any Markdown widget — [`flutter_markdown`](https://pub.dev/packages/flutter_markdown) is a good default. `ask` auto-initialises on first use.

A full working app — prompt box, streaming, attachments, system prompt, history drawer — lives in [`example/`](example/).

### File routing

Each attached file is handled automatically:

| Type | What happens |
| --- | --- |
| **Text** — anything that decodes as valid UTF-8 (`.txt`, `.csv`, `.json`, `.xml`, source code, …) | Read on-device and merged into the prompt. Over `maxChars` → `textTooLong`. |
| **Images** | Compressed to 1920 px / q70 JPEG, uploaded, read via a short-lived URL. |
| **Office documents** (`.docx` / `.xlsx` / `.pptx`) | Text and embedded images extracted on-device (pure Dart, no native libs). Images combined into numbered grid sheets. |
| **Everything else** (PDF, …) | Uploaded as-is. |

Uploads go through a presign endpoint — `uploadEndpoint` on the `FreeGpt` constructor — defaulting to a hosted Cloudflare Worker so attachments work out of the box. Point it at your own to self-host; no cloud credentials ever touch the app.

### Stop and refresh

```dart
await gpt.stop();      // cancel mid-stream; resolves with the partial so far
await gpt.refresh();   // fresh anonymous session
```

Call `refresh()` when conversations start to slow down — the session keeps every turn, so long chats get heavier over time.

---

## On-device history

Stored only on the device (SQLite via `sqflite`) and never uploaded anywhere. Read-only — list, fetch, delete. Not resume.

```dart
final store = await ConversationStore.open();
final id = await store.startSession(firstPrompt);
await store.addMessage(id, role: 'user',      text: question);
await store.addMessage(id, role: 'assistant', text: answer);
```

Full API, plus a ready-made "past conversations" drawer, in [`example/`](example/).

---

## Errors

Everything throws `FreeGptException` with a typed `FreeGptErrorKind`:

| Kind | When |
| --- | --- |
| `webViewFailure` | The background WebView failed to load ChatGPT. |
| `chatGptUnavailable` | The upstream didn't load. |
| `accessRestricted` | A bot-check or rate limit hit. **Never bypassed.** |
| `generationTimeout` | No tokens for the inactivity window. |
| `emptyResponse` | The model returned nothing. |
| `requestInProgress` | A previous `ask` is still streaming. |
| `fileReadFailure`, `fileTooLarge`, `textTooLong` | File issues. |
| `uploadFailure`, `invalidJson` | Attachment pipeline issues. |
| `loginRequired`, `unknown` | Everything else. |

`isRetryable` is set where it makes sense.

---

## Notes & limits

- **Anonymous and rate-limited.** The underlying endpoint occasionally presents a bot-check. When it does, `ask` throws `accessRestricted`. `free_gpt` never tries to solve or bypass it.
- **Long conversations slow down.** The session keeps every turn — call `refresh()` to reset.
- **Platforms.** Developed and tested on Android. Other platforms depend on `webview_flutter` support.
- **Readable math.** Equations come back as Unicode (e.g. `iℏ ∂t∂Ψ = ĤΨ`). Complex stacked fractions and matrices are flattened.
- **Text output only.** `free_gpt` returns text (as Markdown). It does not generate files, images, audio, or video.
- **ToS.** Using an anonymous public endpoint is your responsibility.

---

## License

Apache-2.0.
