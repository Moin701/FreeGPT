# free_gpt

Ask ChatGPT from Flutter with **no API key**.

`free_gpt` drives the **logged-out `chatgpt.com` web app** inside a hidden
`WebView` and gives you a tiny four-method API. Answers come back as clean
**Markdown** (headings, bullets, nested sub-bullets, tables, readable math),
**streamed** token by token.

> No OpenAI key, no login, no billing. It automates the public anonymous web
> interface, so it is best for prototypes, tools and side projects — not for
> high-volume or mission-critical use.

## Features

- **Four methods:** `getStarted`, `status`, `ask`, `refresh`.
- **Streaming:** `ask(..., onPartial:)` delivers the answer as it is generated.
- **Clean Markdown out:** structure is in the returned string, not just the UI.
- **Auto-initialize:** `ask` warms the browser up for you on first use.
- **Session reset:** `refresh` clears cookies/cache/storage for a fresh start.

## Install

```yaml
dependencies:
  free_gpt: ^0.1.0
  webview_flutter: ^4.14.1   # you host one hidden WebView (see below)
```

## Requirement: host one hidden WebView

The page's JavaScript only runs while its `WebView` is in the widget tree, so
you place **one invisible** `WebViewWidget` off-screen, once. Everything else is
plain function calls.

```dart
import 'package:flutter/material.dart';
import 'package:free_gpt/free_gpt.dart';
import 'package:webview_flutter/webview_flutter.dart';

final gpt = FreeGpt();

class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        YourAppUi(),
        // The hidden browser — off-screen but still laid out, so JS runs.
        Positioned(
          left: -2000,
          top: 0,
          width: 1280,
          height: 900,
          child: WebViewWidget(controller: gpt.controller),
        ),
      ],
    );
  }
}
```

## Use

```dart
// 1) Warm up (optional — ask() does this for you). Returns 'online'/'offline'.
final status = await gpt.getStarted();

// 2) Check it's still reachable, any time later.
final live = await gpt.status();          // 'online' | 'offline'

// 3) Ask. Auto-initializes if you skipped getStarted().
final answer = await gpt.ask(
  'Explain how a CPU cache works, with a comparison table.',
  onPartial: (soFar) {
    // Streamed, already-formatted Markdown. Update your UI here.
    setState(() => _answer = soFar);
  },
);

// 4) Reset to a brand-new anonymous session.
await gpt.refresh();

// When finished:
gpt.dispose();
```

`ask` returns (and `onPartial` streams) **Markdown**. Render it with any
Markdown widget — e.g. [`flutter_markdown`](https://pub.dev/packages/flutter_markdown),
as the `example/` app does.

## Notes & limits

- **Readable math.** Equations come back as readable Unicode symbols (e.g.
  `iℏ ∂t∂Ψ = ĤΨ`). Complex stacked fractions/matrices are flattened.
- **Anonymous limits.** The logged-out app is rate-limited and may occasionally
  present a bot-check; the call then throws `FreeGptException`
  (`accessRestricted`). This package never tries to solve or bypass it.
- **Long conversations slow down.** The page keeps every turn, so requests get
  slower over time — call `refresh()` to reset.
- **Platforms.** Developed and tested on Android. It relies on `webview_flutter`,
  so other platforms depend on that plugin's support.

## Example

A full demo app (prompt box, streaming answer, refresh) lives in [`example/`](example/).

## License

Apache-2.0.
