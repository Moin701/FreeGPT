# FreeGPT — project context & handoff

> **Audience:** the developer (and any future Claude Code session) maintaining
> this package. This is the full story: what it is, how it works, why it is
> built the way it is, and what to watch out for. Read this first.

---

## 1. Vision

**FreeGPT** lets a Flutter app ask ChatGPT **without an API key, login, or
billing.** It automates the public, **logged-out `chatgpt.com` web app** inside
a hidden `WebView` and returns answers as clean, streamed **Markdown**.

It is packaged for pub.dev as `free_gpt`: a developer `import`s it, creates one
object, and calls four methods. No UI is imposed — just functionality.

- **Package:** https://pub.dev/packages/free_gpt (v0.1.0 published)
- **Repo:** https://github.com/Moin701/FreeGPT (private)
  - `main` — kept as the original Flutter app this grew out of.
  - `package` — **the package** (this branch). Maintain and publish from here.

Best for prototypes, tools, and side projects — not high-volume or
mission-critical use (it rides an anonymous, rate-limited web endpoint).

---

## 2. Public API (what users call)

```dart
final gpt = FreeGpt();

// Host ONE invisible WebView off-screen in the widget tree (required — see §4):
//   Positioned(left: -2000, width: 1280, height: 900,
//     child: WebViewWidget(controller: gpt.controller))

await gpt.getStarted();                      // opens browser, returns 'online'/'offline'
final s = await gpt.status();                // 'online'/'offline', any time
final answer = await gpt.ask('...', onPartial: (soFar) { /* streamed Markdown */ });
await gpt.refresh();                         // clear cookies/cache/storage, fresh session
gpt.dispose();
```

Four methods: **getStarted, status, ask, refresh**. `ask` auto-initializes, so
`getStarted` is optional. Errors are thrown as `FreeGptException`
(`FreeGptErrorKind`, e.g. `accessRestricted`, `generationTimeout`).

---

## 3. Repo layout (package branch)

```
lib/
  free_gpt.dart                 # barrel: exports FreeGpt + exceptions
  src/
    free_gpt.dart               # FreeGpt class (the 4 methods; thin wrapper)
    chatgpt_web_session.dart    # THE ENGINE — all the scraping/JS lives here
    free_gpt_exception.dart     # FreeGptException / FreeGptErrorKind
example/                        # demo app: prompt box + streaming + refresh
  lib/main.dart, lib/home_screen.dart
  android/, ios/                # the runnable app projects live here
pubspec.yaml                    # package manifest (deps: webview_flutter[_android])
README.md, CHANGELOG.md, LICENSE (Apache-2.0)
context.md                      # this file (excluded from pub via .pubignore)
```

The engine is self-contained (only depends on the exception file). `FreeGpt` is
a thin wrapper over `ChatGptWebSession`.

---

## 4. How it works (architecture)

Everything hard is in **`lib/src/chatgpt_web_session.dart`**. It loads
`https://chatgpt.com/` in an off-screen `webview_flutter` WebView with a desktop
user-agent and injects JavaScript to drive the page.

**The WebView must be hosted in the widget tree** (off-screen is fine) — the
page's JS only runs while the platform view is laid out. This is why the package
exposes `controller` and the consumer hosts one invisible `WebViewWidget`. A
truly headless build would require swapping `webview_flutter` for
`flutter_inappwebview`'s `HeadlessInAppWebView` — a big change that rewrites the
scraper, deliberately NOT done.

### The round trip (`askText` → `_streamAnswer`)

1. **Per-question code.** Each ask generates a random code (`RSP` + 9 chars).
   The prompt is sent with a hidden instruction: *"Begin your reply with the
   exact code X, then answer normally."* This tags the answer so it can be
   matched to its question and never shows a previous answer. The code is set on
   `window.__ttId` and `window.__ttPrompt`.

2. **Submit** (`_submitPrompt`). Type into the composer, **wait for the Send
   button to actually become enabled** (React disables it for a tick after the
   text is inserted), then click it **and** press Enter (belt-and-suspenders —
   the first programmatic click is otherwise swallowed). Confirm via a fast
   (~100ms) poll on `promptSeen`/`streaming`. Submit now lands in ~0.4–1s;
   before the Send-enable fix the first attempt always failed and cost ~5–6s.

3. **Streaming** (`_startStreamObserver` + `TTStream` channel). A
   `MutationObserver` (throttled ~50ms) pushes DOM snapshots over a JS channel;
   Dart turns them into `onPartial` callbacks. First token ~1.5–3s (mostly
   ChatGPT's own latency).

4. **Finding the answer bubble** (`window.__ttBubble`). Prefer ChatGPT's own
   container `[data-assistant-markdown-root]`; fall back to the widest element
   whose text begins with the code. **Uses `textContent`, never `innerText`** —
   `innerText` forces a layout reflow, which on a long conversation stalls every
   streaming push and makes the whole answer "dump at once" at the end.

5. **HTML → Markdown** (`mdBlock`/`mdInline`/`mdList`, shared by stream + final
   via `bubbleMd`). Produces headings (`#`), paragraphs with blank lines,
   bullets and **nested sub-bullets** (2-space indent), numbered lists, GFM
   pipe **tables**, code fences, blockquotes. Also `textContent`-only so it is
   cheap enough to run per-token (the stream and the final are byte-identical,
   so there's no flat-then-reformat flash).
   - **Math:** emit only KaTeX's **visual half** (`.katex-html`) as **readable
     Unicode symbols** (e.g. `iℏ ∂t∂Ψ = ĤΨ`). Never the `.katex-mathml` /
     `<annotation>` twin, or the rendered symbols and the raw LaTeX source
     collide. (See §6 — this was changed from `$…$` LaTeX per product choice.)
   - **Chrome stripping:** login/upsell lines ("Log in", "Stay logged out",
     "ChatGPT can make mistakes", etc.) are dropped line-by-line.

6. **Login upsell** is auto-dismissed if it appears (clicks its X / "Stay logged
   out"). CAPTCHA / bot-check is **never** solved — it throws `accessRestricted`.

7. **refresh()** (`resetSession`) clears cookies, cache, localStorage,
   sessionStorage, indexedDB and reloads a fresh anonymous page.

---

## 5. The journey (experiments & decisions — so they aren't re-litigated)

- **No API, by design.** The user explicitly rejected the OpenAI API route.
- **Image upload is impossible** on logged-out Android WebView (JS-triggered file
  chooser needs a user gesture; `input.files` assignment is ignored). Workaround
  the user adopted: upload the image to Cloudinary and paste the **link** as
  text. The image code paths still exist in the engine but are dead/unused by the
  package; left in to avoid touching the working scraper.
- **The anonymous app has obfuscated class names** (`xqcmdr3`, …) — no stable
  selectors like `data-message-author-role`. Hence the code-tagging + widest-
  element / `[data-assistant-markdown-root]` approach.
- **Streaming evolved:** polling → push-based MutationObserver. Then streaming
  Markdown per-token made it slow/"dump at once" because the Markdown walker and
  the bubble finder used `innerText` (layout reflow). Fix: switch everything to
  `textContent`. Now it streams formatted AND fast.
- **Submit was the big latency sink** (~6s), not ChatGPT: the first Send click
  was swallowed. Fixed with wait-for-enabled + click + Enter → ~0.4–1s.
- **Per-question code mechanism is load-bearing** — do not remove it. Verified it
  matches each answer to its own question across different topics.
- **Math format:** offered LaTeX `$…$` vs readable Unicode; user chose **readable
  Unicode symbols** (works in any renderer, no math dependency). Trade-off:
  stacked fractions/matrices flatten. ⚠️ The final readable-symbol build was NOT
  visually confirmed on-device (phone disconnected) — worth a quick device check;
  if wrong, ship 0.1.1.

---

## 6. Known limitations / gotchas

- **Publishing must run from a folder WITHOUT a trailing space.** This repo was
  developed in `/home/ironvolk/TP ` (trailing space), which breaks
  `dart pub publish` ("must be relative and normalized"). Clone/maintain in a
  clean-named folder (e.g. `~/freegpt`). `git` itself is unaffected.
- **Hosting requirement:** consumer must place one invisible `WebViewWidget`
  (see §4).
- **Long conversations slow down** (the page keeps every turn) — call `refresh()`.
- **Math fractions flatten** (readable-Unicode choice).
- **Rate limits / bot-check** on the anonymous endpoint → `accessRestricted`.
- **Android-first.** Other platforms depend on `webview_flutter` support.
- **ToS gray area.** Automating a logged-out site is the maintainer's
  responsibility.

---

## 7. Maintaining & publishing

Build/run the demo (needs a device):
```bash
cd example && flutter run -d <device-id>
```
Analyze:
```bash
flutter analyze lib        # package
cd example && flutter analyze lib
```
Publish a new version (from a clean-named folder, e.g. ~/freegpt):
```bash
# bump version in pubspec.yaml + add a CHANGELOG.md entry, commit, push
git checkout package && git pull
flutter pub get
dart pub publish           # browser login to pub.dev, then confirm (permanent!)
```

---

## 8. Suggested next steps / backlog

- Verify the readable-math build on-device; fix + 0.1.1 if needed.
- Consider a truly headless variant via `flutter_inappwebview`
  (`HeadlessInAppWebView`) so consumers don't host a WebView.
- Optionally strip the dead image-upload code from the engine.
- Optional: a `Stream<String>` API in addition to the `onPartial` callback.
- Confirm `free_gpt` naming/ownership and add topics/screenshots on pub.dev.
