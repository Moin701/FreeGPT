import 'package:webview_flutter/webview_flutter.dart';

import 'chatgpt_web_session.dart';

/// Ask ChatGPT from Flutter with **no API key**.
///
/// [FreeGpt] drives the logged-out `chatgpt.com` web app inside a hidden
/// [WebView]. You host one invisible [WebViewWidget] (using [controller]) and
/// call four methods:
///
/// * [getStarted] – open the browser and warm it up; returns `'online'` /
///   `'offline'`.
/// * [status] – check it is still reachable at any time.
/// * [ask] – send a prompt and get the answer as clean Markdown, streamed.
/// * [refresh] – clear everything and start a fresh anonymous session.
///
/// ```dart
/// final gpt = FreeGpt();
///
/// // Somewhere in your widget tree, host the hidden browser once (off-screen):
/// //   Stack(children: [ yourApp, Positioned(
/// //     left: -2000, width: 1280, height: 900,
/// //     child: WebViewWidget(controller: gpt.controller)) ])
///
/// await gpt.getStarted();                 // 'online'
/// final answer = await gpt.ask(
///   'Explain CPU cache',
///   onPartial: (soFar) => print(soFar),   // live, already-formatted Markdown
/// );
/// gpt.dispose();
/// ```
///
/// The WebView must be in the widget tree (even if off-screen) for the page's
/// JavaScript to run; see the `example/` app for a ready-made host.
class FreeGpt {
  /// Creates a session. Pass [session] only for testing.
  FreeGpt({ChatGptWebSession? session})
    : _session = session ?? ChatGptWebSession();

  final ChatGptWebSession _session;

  /// Controller for the off-screen [WebViewWidget] you host in your tree.
  WebViewController get controller => _session.controller;

  /// Whether the browser has finished loading the page at least once.
  bool get isReady => _session.isReady;

  /// Opens the hidden browser, loads ChatGPT and keeps it warm and ready.
  /// Returns the live status — `'online'` or `'offline'`.
  ///
  /// Optional: [ask] auto-initializes, so call this only to warm the browser
  /// up ahead of time (and confirm it came up online).
  Future<String> getStarted() async {
    await _session.initialize();
    return status();
  }

  /// Current connection status of the warm browser: `'online'` or `'offline'`.
  /// Safe to call any time (e.g. minutes after [getStarted]) to check ChatGPT
  /// is still reachable.
  Future<String> status() async =>
      await _session.isOnline() ? 'online' : 'offline';

  /// Sends [prompt] to ChatGPT and returns the full answer as clean Markdown
  /// (headings, bullets, nested sub-bullets, tables, readable math — the same
  /// structure ChatGPT shows). [onPartial] streams that answer, already
  /// formatted, token by token as it is generated.
  ///
  /// The browser **auto-initializes** on first use, so calling [getStarted]
  /// beforehand is optional.
  Future<String> ask(
    String prompt, {
    void Function(String answer)? onPartial,
  }) async {
    await _session.initialize();
    return _session.askText(prompt, onPartial: onPartial);
  }

  /// Stops the answer that is currently being generated. Returns the partial
  /// Markdown received so far (empty string if nothing had arrived yet).
  /// Safe to call any time — if nothing is streaming it simply returns `''`.
  Future<String> stop() => _session.stop();

  /// Refreshes everything: clears cookies, cache and storage, then reloads a
  /// brand-new anonymous ChatGPT page. Use it to reset a long conversation
  /// (which keeps growing the page and slowly slows requests down).
  Future<void> refresh() => _session.resetSession();

  /// Releases the WebView and its resources. Call when you are done.
  void dispose() => _session.dispose();
}
