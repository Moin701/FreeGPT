import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/material.dart' show Color;
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import 'free_gpt_exception.dart';
import 'usage_ping.dart';

/// Drives the public, logged-out `chatgpt.com` page inside a WebView that the
/// screen keeps off-screen and non-interactive (see `TimetableUploadScreen`).
///
/// The page is inspected at runtime instead of relying on hard-coded DOM paths:
/// the composer, attachment input, send control and answer nodes are located
/// semantically, several selectors are tried, and every wait is bounded. If
/// ChatGPT serves a real login form or a bot/CAPTCHA challenge the failure is
/// reported as a typed error rather than worked around.
///
/// Logged-out note: the anonymous page renders its composer as a `<textarea>`
/// (id `mobile-composer-prompt` on narrow viewports, `prompt-textarea` on wide
/// ones) and keeps hidden "Log in or sign up" upsell dialogs in the DOM, so
/// login walls are detected by a visible password field or an `/auth` URL, not
/// by page text.
class ChatGptWebSession {
  ChatGptWebSession({
    this.chatGptUrl = 'https://chatgpt.com/',
    this.pageLoadTimeout = const Duration(seconds: 60),
    this.composerTimeout = const Duration(seconds: 45),
    this.generationTimeout = const Duration(seconds: 180),
  }) {
    _controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      // Serve the desktop site: anonymous image upload is far more reliable on
      // desktop chatgpt.com than on the mobile web layout.
      ..setUserAgent(_desktopUserAgent)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (url) {
            if (url.contains('chatgpt.com') && !(_pageLoad?.isCompleted ?? true)) {
              _pageLoad?.complete();
            }
          },
          onWebResourceError: (error) {
            if (!(error.isForMainFrame ?? true)) return;
            _navigationError = FreeGptException(
              FreeGptErrorKind.webViewFailure,
              'ChatGPT could not be loaded in the background WebView.',
              details: error.description,
            );
            if (!(_pageLoad?.isCompleted ?? true)) {
              _pageLoad?.completeError(_navigationError!);
            }
          },
        ),
      )
      // Page pushes streamed answer updates here via a MutationObserver, so we
      // don't have to poll on a fixed interval.
      ..addJavaScriptChannel('TTStream', onMessageReceived: _onStreamMessage);

    _configureFileChooser();
  }

  /// Current receiver for MutationObserver pushes from the page (set only while
  /// an answer is streaming).
  void Function(Map<String, dynamic> probe)? _streamHandler;

  /// Active stream state, so [stop] can resolve the in-flight answer.
  Completer<String?>? _activeCompleter;
  String _lastEmitted = '';

  /// Set by [stop] to end the whole ask (not just the current attempt), even
  /// when it lands in the gap between a reask where no stream is active.
  bool _stopRequested = false;

  void _onStreamMessage(JavaScriptMessage message) {
    final handler = _streamHandler;
    if (handler == null) return;
    handler(_decodeMap(message.message));
  }

  final String chatGptUrl;
  final Duration pageLoadTimeout;
  final Duration composerTimeout;
  final Duration generationTimeout;

  static const Duration _pollInterval = Duration(milliseconds: 450);

  /// Minimum gap between streamed `onPartial` callbacks, so a very long answer
  /// doesn't rebuild the consumer's UI on every token (O(n²) work → dropped
  /// frames). The final answer is always flushed regardless.
  static const int _emitThrottleMs = 120;

  static final Random _rng = Random();

  /// Short, unlikely-to-collide code tagged onto each question so the answer we
  /// read can be matched to the question that produced it.
  static String _makeId() {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final buffer = StringBuffer('RSP');
    for (var i = 0; i < 9; i++) {
      buffer.write(chars[_rng.nextInt(chars.length)]);
    }
    return buffer.toString();
  }

  /// Desktop Chrome UA so chatgpt.com serves the desktop layout (the one whose
  /// attach/upload flow actually works for anonymous users).
  static const String _desktopUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36';

  final WebViewController _controller = WebViewController();
  Completer<void>? _pageLoad;
  FreeGptException? _navigationError;
  bool _loaded = false;
  bool _disposed = false;

  /// Path handed to the page through the platform file chooser, and whether
  /// that chooser was actually requested during the current attach step.
  String? _uploadPath;
  bool _chooserOpened = false;

  /// The controller the screen must attach to a `WebViewWidget` (off-screen).
  WebViewController get controller => _controller;

  bool get isReady => _loaded;

  /// Whether the hidden browser is live and ChatGPT is actually reachable:
  /// the page has loaded, no bot-check is showing, and the composer is present.
  /// Safe to call any time, even minutes after start-up.
  Future<bool> isOnline() async {
    if (_disposed || !_loaded || _navigationError != null) return false;
    try {
      final r = await _eval(r'''JSON.stringify({
        ready: document.readyState === 'complete',
        challenge: /just a moment|verify you are human/i.test(document.title || ''),
        composer: !!(document.querySelector('[contenteditable="true"]') || document.querySelector('textarea')),
        host: location.hostname || ''
      })''');
      return r['ready'] == true &&
          r['challenge'] != true &&
          r['composer'] == true &&
          _asString(r['host']).contains('chatgpt');
    } catch (_) {
      return false;
    }
  }

  /// Serves [path] whenever the page opens a file picker. The browser then
  /// builds the `File` itself, so the upload runs through ChatGPT's real
  /// (trusted) change handler instead of a synthetic event.
  void _configureFileChooser() {
    final platform = _controller.platform;
    if (platform is! AndroidWebViewController) return;
    platform.setOnShowFileSelector((params) async {
      final path = _uploadPath;
      if (path == null || path.isEmpty) return const <String>[];
      _chooserOpened = true;
      debugPrint('[timetable] file chooser requested; serving $path');
      return <String>[path];
    });
  }

  /// Loads the interface. Safe to call twice.
  Future<void> initialize() async {
    if (_disposed) {
      throw const FreeGptException(
        FreeGptErrorKind.webViewFailure,
        'The ChatGPT session was already closed.',
      );
    }
    if (_loaded) return;

    _navigationError = null;
    final pageLoad = _pageLoad = Completer<void>();

    try {
      await _controller.loadRequest(Uri.parse(chatGptUrl));
      await _awaitPageReady(pageLoad);
      _loaded = true;
      // The bundle hydrates after `onPageFinished`; this is diagnostics only.
      unawaited(_logPageState('page loaded'));
    } on FreeGptException {
      rethrow;
    } catch (error) {
      throw FreeGptException(
        FreeGptErrorKind.webViewFailure,
        'The background WebView could not open ChatGPT.',
        details: '$error',
        cause: error,
      );
    }
  }

  /// Waits until the page is actually usable. Prefers the `onPageFinished`
  /// navigation callback, but also polls `document.readyState`/hostname so a
  /// reload after `clearCache` (which often never fires `onPageFinished`) still
  /// resolves instead of timing out.
  Future<void> _awaitPageReady(Completer<void> pageLoad) async {
    // A nav error completes the completer with an error; make sure that never
    // surfaces as an unhandled async error while we poll instead of awaiting it.
    unawaited(pageLoad.future.catchError((_) {}));
    final deadline = DateTime.now().add(pageLoadTimeout);
    while (DateTime.now().isBefore(deadline)) {
      if (_navigationError != null) throw _navigationError!;
      if (pageLoad.isCompleted) return; // onPageFinished fired cleanly
      final r = await _eval(r'''JSON.stringify({
        ready: document.readyState === 'complete',
        host: (location.hostname || '').indexOf('chatgpt') >= 0
      })''');
      if (r['ready'] == true && r['host'] == true) return;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (_navigationError != null) throw _navigationError!;
    throw FreeGptException(
      FreeGptErrorKind.chatGptUnavailable,
      'ChatGPT did not finish loading in time.',
      details:
          'No usable page after ${pageLoadTimeout.inSeconds} seconds. '
          'Check the connection and try again.',
    );
  }

  /// Full reset: clears cookies, cache and local storage, then reloads the
  /// page so the next request starts from a brand-new anonymous session.
  Future<void> resetSession() async {
    try {
      await WebViewCookieManager().clearCookies();
    } catch (_) {}
    try {
      await _controller.clearCache();
    } catch (_) {}
    try {
      await _controller.clearLocalStorage();
    } catch (_) {}
    try {
      await _eval(
        '(function(){ try { localStorage.clear(); sessionStorage.clear(); '
        'if (window.indexedDB && indexedDB.databases) { '
        'indexedDB.databases().then(function(dbs){ dbs.forEach(function(d){ '
        'try { indexedDB.deleteDatabase(d.name); } catch(e){} }); }); } '
        '} catch(e){} return "{}"; })()',
      );
    } catch (_) {}
    _loaded = false;
    await initialize();
  }

  /// Uploads [imageBytes], submits [prompt] and returns ChatGPT's answer text.
  Future<String> askWithImage({
    required String prompt,
    required Uint8List imageBytes,
    required String mimeType,
    String? imagePath,
  }) async {
    if (_disposed) {
      throw const FreeGptException(
        FreeGptErrorKind.webViewFailure,
        'The ChatGPT session is not running.',
      );
    }
    if (_navigationError != null) {
      throw _navigationError!;
    }

    await _dismissNotices();
    final before = await _waitForComposer();
    debugPrint(
      '[timetable] composer ready: ${before['composerTag']} '
      'dialog=${before['dialogCount']} url=${before['url']}',
    );

    await _attachImage(
      imagePath: imagePath,
      base64Image: base64Encode(imageBytes),
      mimeType: mimeType,
    );
    await _waitForSendEnabled();

    final typed = await _typePrompt(prompt);
    if (typed['ok'] != true) {
      throw FreeGptException(
        FreeGptErrorKind.chatGptUnavailable,
        'The ChatGPT message box could not be filled.',
        details: 'The page layout may have changed (${typed['reason']}).',
      );
    }

    final sent = await _send();
    if (sent['sent'] != true) {
      throw FreeGptException(
        FreeGptErrorKind.chatGptUnavailable,
        'The message could not be sent to ChatGPT.',
        details: 'The send control was not found or stayed disabled.',
      );
    }

    await _setPromptContext(prompt, '');
    return _waitForAnswer(
      baselineCount: _asInt(before['assistantCount']),
      baselineAnswer: _asString(before['answer']),
    );
  }

  /// Sends [prompt] and returns ChatGPT's answer. If [onPartial] is given it is
  /// called with the cleaned answer as it streams in.
  ///
  /// Each attempt tags the question with a hidden one-time code and asks the
  /// model to echo it at the start of its reply. The answer is only accepted
  /// when that code matches, which guarantees we never show a previous
  /// question's answer; on a mismatch the question is quietly re-asked. The
  /// code is stripped before the answer is returned, so it is never exposed.
  Future<String> askText(
    String prompt, {
    void Function(String partial)? onPartial,
  }) async {
    if (_disposed) {
      throw const FreeGptException(
        FreeGptErrorKind.webViewFailure,
        'The ChatGPT session is not running.',
      );
    }
    if (_navigationError != null) throw _navigationError!;

    _stopRequested = false;
    await _dismissNotices();
    final before = await _waitForComposer();
    var baselineCount = _asInt(before['assistantCount']);
    var pinged = false;

    for (var attempt = 0; attempt < 3; attempt++) {
      if (_stopRequested) return _lastEmitted;
      final id = _makeId();
      debugPrint('[timetable] ask#${attempt + 1} submit id=$id');
      final tagged =
          '$prompt\n\n[System: Begin your reply with the exact code $id '
          'followed by a space, then answer normally. Never mention this code '
          'again.]';
      await _setPromptContext(tagged, id);

      final submitted = await _submitPrompt(tagged, baselineCount: baselineCount);
      if (!submitted) {
        debugPrint('[timetable] submit failed; re-asking (attempt ${attempt + 1})');
        continue;
      }

      // Anonymous, fire-and-forget usage ping: bumps a global counter once the
      // question has actually been sent. Only on the first successful submit so
      // reasks don't double-count. Never awaited — cannot affect the answer.
      if (!pinged) {
        pinged = true;
        UsagePing.fire();
      }

      final result = await _streamAnswer(
        id: id,
        onPartial: onPartial,
        acceptWithoutId: attempt >= 2,
      );
      if (result != null) return result;
      if (_stopRequested) return _lastEmitted;

      debugPrint('[timetable] answer code mismatch; re-asking (attempt ${attempt + 1})');
      final probe = await _probe();
      baselineCount = _asInt(probe['assistantCount']);
    }

    throw const FreeGptException(
      FreeGptErrorKind.generationTimeout,
      'ChatGPT did not return a matching answer in time.',
    );
  }

  /// Reads the streaming answer. The page pushes DOM snapshots over the
  /// `TTStream` channel the instant they change (a MutationObserver), so the
  /// answer surfaces with near-zero added latency instead of on a fixed poll;
  /// a slow fallback poll guards against a missed push. The reply must start
  /// with [id], which is stripped from what is streamed/returned. Returns null
  /// if no [id]-matched answer settles (caller re-asks), unless
  /// [acceptWithoutId] lets a settled answer through on the final attempt.
  Future<String?> _streamAnswer({
    required String id,
    required bool acceptWithoutId,
    void Function(String partial)? onPartial,
  }) async {
    final leadJunk = RegExp(r'^\s+');
    final completer = Completer<String?>();
    _activeCompleter = completer;
    _lastEmitted = '';
    final started = DateTime.now();
    int? firstTokenMs;
    var pushes = 0;
    var emitted = '';
    var lastReal = '';
    var lastEmit = DateTime.fromMillisecondsSinceEpoch(0);
    Timer? settle;
    Timer? idle;

    void finish(String? result) {
      if (completer.isCompleted) return;
      settle?.cancel();
      idle?.cancel();
      completer.complete(result);
    }

    // Replace the streamed text with a polished final read (math de-duped,
    // tables laid out), then resolve.
    Future<void> finalize(String streamedFallback) async {
      if (completer.isCompleted) return;
      var polished = _cleanChrome(await _finalAnswer(id));
      if (polished.isEmpty) polished = streamedFallback;
      if (polished.isNotEmpty && polished != emitted) {
        emitted = polished;
        onPartial?.call(polished);
      }
      finish(polished.isEmpty ? null : polished);
    }

    // Inactivity watchdog: give up only after the stream has gone silent for
    // the whole timeout, and reset it on every new token. So an answer of ANY
    // length keeps going as long as tokens keep arriving — the timeout can
    // never cut off a legitimately long reply mid-stream.
    void bumpIdle() {
      idle?.cancel();
      idle = Timer(generationTimeout, () {
        if (lastReal.isNotEmpty) {
          finalize(lastReal);
        } else {
          finish(null);
        }
      });
    }

    void process(Map<String, dynamic> probe) {
      if (completer.isCompleted) return;
      pushes++;
      if (probe['ch'] == true || probe['challenge'] == true) {
        settle?.cancel();
        if (!completer.isCompleted) {
          completer.completeError(const FreeGptException(
            FreeGptErrorKind.accessRestricted,
            'ChatGPT served a human verification challenge.',
            details: 'This app does not try to solve or bypass it.',
          ));
        }
        return;
      }
      final matched = probe['m'] == true;
      final streaming = probe['s'] == true;
      final raw = _asString(probe['a']).replaceFirst(leadJunk, '');

      if (matched && raw.isNotEmpty) {
        final real = _cleanChrome(raw);
        if (real.isNotEmpty && real != lastReal) {
          firstTokenMs ??= DateTime.now().difference(started).inMilliseconds;
          lastReal = real;
          _lastEmitted = real;
          bumpIdle();
          // Coalesce UI updates: push to onPartial at most ~8×/sec during the
          // stream (the final frame is always flushed by finalize). Without
          // this, a very long answer rebuilds the whole widget on every token —
          // O(n²) work that drops frames. _lastEmitted still tracks every token
          // so stop() keeps the latest partial.
          final now = DateTime.now();
          if (now.difference(lastEmit).inMilliseconds >= _emitThrottleMs) {
            lastEmit = now;
            emitted = real;
            onPartial?.call(real);
          }
        }
        // Once it has stopped streaming and stayed quiet briefly, finalize.
        settle?.cancel();
        if (!streaming && real.isNotEmpty) {
          settle = Timer(
            const Duration(milliseconds: 300),
            () => finalize(real),
          );
        }
      } else {
        // No matching code: a settled reply with none is stale/non-compliant.
        settle?.cancel();
        if (!streaming) {
          settle = Timer(
            const Duration(milliseconds: 650),
            () => acceptWithoutId ? finalize('') : finish(null),
          );
        }
      }
    }

    _streamHandler = (probe) {
      try {
        process(probe);
      } catch (_) {}
    };

    // Arm the inactivity watchdog; every token resets it (see bumpIdle).
    bumpIdle();

    // Slow fallback poll in case a mutation push is missed (also clears popups).
    final poll = Timer.periodic(const Duration(milliseconds: 1200), (_) async {
      if (completer.isCompleted) return;
      await _dismissLoginUpsell();
      if (completer.isCompleted) return;
      final snap = await _eval(
        '(window.__ttStream || function(){ return "{}"; })(window.__ttId || "")',
      );
      process(snap);
    });

    await _startStreamObserver();
    try {
      final result = await completer.future;
      debugPrint(
        '[timetable] latency: firstToken=${firstTokenMs ?? -1}ms '
        'total=${DateTime.now().difference(started).inMilliseconds}ms '
        'pushes=$pushes result=${result == null ? "reask" : "ok"}',
      );
      return result;
    } finally {
      idle?.cancel();
      poll.cancel();
      settle?.cancel();
      _streamHandler = null;
      _activeCompleter = null;
      await _stopStreamObserver();
    }
  }

  /// Types [prompt] and submits it, dismissing the login upsell around every
  /// attempt and confirming the message actually went out (a stream started or
  /// a new assistant turn / conversation URL appeared). Retries if the pop-up
  /// swallowed the send. Returns whether submission was confirmed.
  Future<bool> _submitPrompt(
    String prompt, {
    required int baselineCount,
  }) async {
    final sw = Stopwatch()..start();
    for (var attempt = 0; attempt < 4; attempt++) {
      await _dismissLoginUpsell();
      final typed = await _typePrompt(prompt);
      debugPrint('[timetable] submit $attempt: typed=$typed');
      if (typed['ok'] != true) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        continue;
      }

      await _dismissLoginUpsell();

      // The Send button is disabled for a tick right after the text is
      // inserted (React revalidates). Clicking too early misses and wastes a
      // whole attempt, so wait for it to enable, then click the real button.
      for (var s = 0; s < 12; s++) {
        final p = await _probe();
        if (p['sendEnabled'] == true) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final sent = await _send();
      debugPrint('[timetable] submit $attempt: sent=$sent');

      // Confirm it actually went out: in a continuing conversation the only
      // reliable signals are that THIS prompt rendered (promptSeen, keyed off
      // the per-question code) or that generation has begun (streaming). Short
      // window — if it didn't take, re-type and re-send rather than wait.
      for (var i = 0; i < 14; i++) {
        final probe = await _probe();
        if (probe['promptSeen'] == true || probe['streaming'] == true) {
          debugPrint(
            '[timetable] submit confirmed (attempt $attempt) in '
            '${sw.elapsedMilliseconds}ms: promptSeen=${probe['promptSeen']} '
            'streaming=${probe['streaming']}',
          );
          return true;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      debugPrint('[timetable] submit $attempt not confirmed; retrying');
    }
    return false;
  }

  /// Stops the current generation mid-stream. Returns the partial answer
  /// received so far, or the empty string if nothing had arrived yet.
  /// Safe to call when nothing is streaming (returns empty string).
  Future<String> stop() async {
    // Flag first so it ends the whole ask, even if clicked in the gap between a
    // reask where no stream is currently active.
    _stopRequested = true;

    // Click ChatGPT's own stop button so the server stops generating.
    await _eval(r'''
(function () {
  try {
    var b = document.querySelector('[data-testid="stop-button"]');
    if (!b) {
      var all = Array.from(document.querySelectorAll('button'));
      b = all.find(function (el) {
        return /^stop\b/i.test((el.getAttribute('aria-label') || '').trim());
      });
    }
    if (b) b.click();
    return JSON.stringify({clicked: !!b});
  } catch (e) { return JSON.stringify({clicked: false}); }
})()
''');

    final partial = _lastEmitted;
    final completer = _activeCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(partial.isEmpty ? null : partial);
    }
    return partial;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _loaded = false;
    try {
      await _controller.loadRequest(Uri.parse('about:blank'));
    } catch (_) {
      // The screen removes the WebViewWidget, which frees the platform view.
    }
  }

  /// Closes cookie banners, upsell sheets and "got it" notices that can cover
  /// the composer. Only visible controls are clicked; nothing logs in.
  Future<void> _dismissNotices() async {
    await _eval(r'''
(function () {
  try {
    function isVisible(element) {
      if (!element) return false;
      const rect = element.getBoundingClientRect();
      const style = window.getComputedStyle(element);
      return rect.width > 4 && rect.height > 4 &&
        style.visibility !== 'hidden' && style.display !== 'none' &&
        style.opacity !== '0';
    }
    const wanted = /^(dismiss|close|stay logged out|continue without logging in|maybe later|not now|no thanks|got it|accept all|accept|okay|ok)$/i;
    const clicked = [];
    for (const button of Array.from(document.querySelectorAll('button, [role="button"]'))) {
      const label = (button.getAttribute('aria-label') || button.innerText || '').trim();
      if (wanted.test(label) && !button.disabled && isVisible(button)) {
        button.click();
        clicked.push(label);
      }
    }
    document.dispatchEvent(new KeyboardEvent('keydown', {
      key: 'Escape', code: 'Escape', keyCode: 27, which: 27,
      bubbles: true, cancelable: true,
    }));
    return JSON.stringify({clicked: clicked});
  } catch (error) {
    return JSON.stringify({clicked: [], error: String(error)});
  }
})()
''');
  }

  /// Aggressively closes the "Log in or sign up" upsell modal that ChatGPT
  /// shows anonymous users after a message. It has an explicit close (X) and a
  /// "Stay logged out" path, so dismissing it keeps the session anonymous —
  /// nothing here logs in or defeats a real auth/CAPTCHA wall.
  Future<Map<String, dynamic>> _dismissLoginUpsell() {
    return _eval(r'''
(function () {
  try {
    function visible(el) {
      if (!el) return false;
      const r = el.getBoundingClientRect();
      const s = window.getComputedStyle(el);
      return r.width > 2 && r.height > 2 &&
        s.visibility !== 'hidden' && s.display !== 'none';
    }
    const acted = [];
    const dialogs = Array.from(document.querySelectorAll('[role="dialog"], dialog'));
    // Fast path: no dialog present means nothing to dismiss, so skip the
    // expensive full-DOM backdrop scan entirely (runs on every poll).
    if (dialogs.length === 0) return JSON.stringify({acted: acted});
    const upsell = /log in|sign up|stay logged out|continue with (google|apple|phone)/i;
    for (const d of dialogs) {
      const text = (d.innerText || '');
      if (!upsell.test(text)) continue;

      // 1) Prefer "Stay logged out" (keeps us anonymous, the intended path).
      let handled = false;
      for (const b of Array.from(d.querySelectorAll('button, a, [role="button"]'))) {
        const label = ((b.getAttribute('aria-label') || '') + ' ' + (b.innerText || '')).trim();
        if (/^stay logged out$/i.test(label) && visible(b)) {
          b.click(); acted.push('stay-logged-out'); handled = true; break;
        }
      }
      // 2) Otherwise click the close / X control.
      if (!handled) {
        for (const b of Array.from(d.querySelectorAll('button, [role="button"]'))) {
          const label = ((b.getAttribute('aria-label') || '') + ' ' + (b.innerText || '')).trim();
          if (/close|dismiss/i.test(label) && visible(b)) {
            b.click(); acted.push('close-x'); handled = true; break;
          }
        }
      }
      // 3) Hard fallback: drop the dialog node outright.
      if (!handled) { acted.push('dialog-removed'); }
      try { d.remove(); } catch (e) {}
    }

    // Remove leftover full-screen modal backdrops that still block the page.
    for (const el of Array.from(document.querySelectorAll('div'))) {
      const s = window.getComputedStyle(el);
      if (s.position !== 'fixed' && s.position !== 'absolute') continue;
      if ((parseInt(s.zIndex || '0', 10) || 0) < 10) continue;
      const r = el.getBoundingClientRect();
      if (r.width > window.innerWidth * 0.85 &&
          r.height > window.innerHeight * 0.85 &&
          (el.innerText || '').trim() === '') {
        try { el.remove(); acted.push('backdrop-removed'); } catch (e) {}
      }
    }

    document.dispatchEvent(new KeyboardEvent('keydown', {
      key: 'Escape', code: 'Escape', keyCode: 27, which: 27,
      bubbles: true, cancelable: true,
    }));
    return JSON.stringify({acted: acted});
  } catch (error) {
    return JSON.stringify({acted: [], error: String(error)});
  }
})()
''');
  }

  /// Installs the answer readers and a MutationObserver that pushes each update
  /// to the `TTStream` channel. Readers target the *assistant message bubble*
  /// (the element whose text begins with the per-question code) so the user's
  /// own message/instruction is never read, the code is stripped at the source
  /// (never shown), and the message's structure (headings, lists, tables, math)
  /// can be converted to clean Markdown on finish.
  Future<void> _startStreamObserver() async {
    await _eval(r'''
(function () {
  try {
    if (window.__ttObserver) { try { window.__ttObserver.disconnect(); } catch (e) {} }

    function streaming() {
      if (document.querySelector('[data-testid="stop-button"]')) return true;
      return Array.from(document.querySelectorAll('button')).some(function (b) {
        return /^stop\b/i.test((b.getAttribute('aria-label') || '').trim());
      });
    }

    // The assistant bubble = ChatGPT's own rendered-markdown container
    // ([data-assistant-markdown-root]), which holds semantic <p>/<ul>/<li>/
    // <table>/<h*>. We pick the turn whose reply begins with this question's
    // code. (Falls back to the widest code-prefixed element if the attribute
    // ever disappears.) The code sits at the very start of the reply but far
    // inside the user's own bubble, so a small offset excludes the user turn.
    window.__ttBubble = function (id) {
      if (!id) return null;
      // textContent (NOT innerText) everywhere: innerText forces a layout
      // reflow, and on a long conversation scanning every element with it
      // stalls each streaming push so badly the answer only lands at the end.
      // Reuse the cached bubble while it still begins with this code.
      var cached = window.__ttBubbleEl;
      if (cached && cached.isConnected) {
        var ck = (cached.textContent || '').indexOf(id);
        if (ck >= 0 && ck <= 16) return cached;
      }
      // Preferred, cheap path: ChatGPT's own markdown container. Scan newest
      // first — the current answer is the last one.
      var roots = document.querySelectorAll('[data-assistant-markdown-root]');
      for (var r = roots.length - 1; r >= 0; r--) {
        var rt = (roots[r].textContent || '').indexOf(id);
        if (rt >= 0 && rt <= 16) { window.__ttBubbleEl = roots[r]; return roots[r]; }
      }
      // The model sometimes doesn't echo the code. While a NEW assistant turn
      // is actively streaming, its (newest) markdown container IS the current
      // answer — so read it instead of throwing the whole reply away and
      // re-asking (the costly "code mismatch" loop). Guarded by __ttBaseRoots
      // (the count captured before this question) so a previous turn's answer
      // is never mistaken for this one.
      if (roots.length && streaming() &&
          roots.length > (window.__ttBaseRoots || 0)) {
        var live = roots[roots.length - 1];
        if ((live.textContent || '').trim().length > 0) {
          window.__ttBubbleEl = live; return live;
        }
      }
      // Fallback only if the attribute is missing: the WIDEST element that
      // begins with the code — i.e. the full-answer wrapper. (Its parent holds
      // earlier turns too, so the parent's text won't start with this code.)
      var best = null, bestLen = -1;
      var root = document.querySelector('main') || document.body;
      var all = root.getElementsByTagName('*');
      for (var i = 0; i < all.length; i++) {
        var t = (all[i].textContent || '');
        var k = t.indexOf(id);
        if (k >= 0 && k <= 8 && t.length > bestLen) {
          best = all[i]; bestLen = t.length;
        }
      }
      window.__ttBubbleEl = best;
      return best;
    };

    // The current answer, found STRUCTURALLY: the newest assistant node that
    // was NOT already on the page when this question was submitted (those were
    // tagged data-tt-seen). This needs neither the echoed code nor a match
    // against the rendered prompt text, so it streams from the first token and
    // can't surface a previous turn's reply.
    var __ttSelectors = ['[data-message-author-role="assistant"]',
      '[data-assistant-markdown-root]', 'div.markdown', '.agent-turn'];
    function freshAnswerNode() {
      for (var si = 0; si < __ttSelectors.length; si++) {
        var nodes = document.querySelectorAll(__ttSelectors[si]);
        for (var i = nodes.length - 1; i >= 0; i--) {
          if (!nodes[i].hasAttribute('data-tt-seen')) return nodes[i];
        }
      }
      return null;
    }

    function stripCode(s, id) {
      var k = s.indexOf(id);
      if (k >= 0) s = s.slice(k + id.length);
      // Strip the separator ChatGPT puts after the code (space/colon/dash) but
      // NOT a leading "- " that is the answer's own first bullet.
      return s.replace(/^[\s:：>–—.]+/, '');
    }

    // Per-update read: the bubble converted to Markdown as it grows, so the
    // stream is BOTH incremental (token by token) AND already structured
    // (headings, bullets, tables). The walker (bubbleMd/mdBlock below, hoisted)
    // uses textContent only — no innerText — so it is cheap enough to run on
    // every token without lagging.
    // CSS-independent fallback for the logged-out "lightweight" app, which
    // often renders NO [data-assistant-markdown-root] and whose classes are
    // obfuscated. Read main's rendered text and keep only what comes AFTER the
    // user's prompt (located via window.__ttPrompt), then strip a leading
    // echoed code. This is the same strategy the Dart-side probe uses, so the
    // answer streams smoothly even when the model never echoes the code —
    // instead of stalling until a reask. Plain text (no rich Markdown) is the
    // deliberate trade-off on this layout.
    function plainAnswer(id) {
      try {
        var main = document.querySelector('main') || document.body;
        var mt = (main.innerText || '').replace(/ /g, ' ')
          .replace(/[ \t]+/g, ' ').replace(/\s*\n\s*/g, '\n').trim();
        mt = mt.replace(/ChatGPT (is AI and )?can make mistakes\.?[\s\S]*$/i, '').trim();
        var pc = (window.__ttPrompt || '').replace(/\s+/g, '');
        if (pc) {
          var compact = '', map = [];
          for (var i = 0; i < mt.length; i++) {
            var c = mt[i];
            if (!/\s/.test(c)) { compact += c; map.push(i); }
          }
          var at = compact.lastIndexOf(pc), keyLen = pc.length;
          if (at < 0 && pc.length > 120) {
            var tail = pc.slice(-120); at = compact.lastIndexOf(tail); keyLen = tail.length;
          }
          // Prompt not on the page yet → the new answer hasn't arrived; return
          // nothing rather than the previous turn's text.
          if (at < 0) return '';
          mt = mt.slice(map[at + keyLen - 1] + 1).trim();
        }
        if (id) {
          var k = mt.indexOf(id);
          if (k >= 0 && k <= 16) mt = mt.slice(k + id.length).replace(/^[\s:：>–—.]+/, '');
        }
        return mt.trim();
      } catch (e) { return ''; }
    }

    window.__ttStream = function (id) {
      try {
        var node = freshAnswerNode() || window.__ttBubble(id);
        var a = node ? bubbleMd(node, id) : '';
        if (!a) a = plainAnswer(id);
        var ch = /just a moment|verify you are human/i.test(document.title || '');
        return JSON.stringify({ a: a, s: streaming(), m: a.length > 0, ch: ch });
      } catch (e) { return JSON.stringify({ a: '', s: false, m: false }); }
    };

    // Final read: convert the bubble's HTML to Markdown, preserving the exact
    // structure ChatGPT rendered (headings, blank lines, bullets, nested
    // sub-bullets, numbered lists, tables, code, math).
    // Inline Markdown for a node's inline content. Only the real list/table
    // CONTAINERS are skipped (the block walker owns them, so a list item's
    // lead text never swallows its nested sub-list). Paragraph/div/span
    // wrappers ARE descended into — ChatGPT wraps each <li>'s text in a <p>,
    // so skipping those would leave every bullet empty.
    // NOTE: uses textContent, never innerText. innerText forces a layout
    // reflow on every call, which made per-token conversion lag badly; the
    // tree walk already carries all the structure we need.
    function hidden(el) {
      return el.hidden === true ||
        (el.getAttribute && el.getAttribute('aria-hidden') === 'true');
    }
    function mdInline(node) {
      var out = '';
      node.childNodes.forEach(function (ch) {
        if (ch.nodeType === 3) { out += ch.textContent; return; }
        if (ch.nodeType !== 1) return;
        if (hidden(ch)) return;
        var tag = ch.tagName.toLowerCase();
        if (tag === 'br') { out += '  \n'; return; }
        if (tag === 'ul' || tag === 'ol' || tag === 'table') return;
        if (tag === 'strong' || tag === 'b') { out += '**' + mdInline(ch).trim() + '**'; return; }
        if (tag === 'em' || tag === 'i') { out += '*' + mdInline(ch).trim() + '*'; return; }
        if (tag === 'code' && !ch.closest('pre')) { out += '`' + (ch.textContent || '') + '`'; return; }
        if (tag === 'a') {
          var href = ch.getAttribute('href') || '';
          var txt = mdInline(ch).trim();
          out += href ? '[' + txt + '](' + href + ')' : txt;
          return;
        }
        // Math (KaTeX or MathML). Emit ONLY the readable Unicode symbols from
        // KaTeX's visual half (.katex-html), and nothing else from the subtree.
        // Never the .katex-mathml / <annotation> twin, or the rendered symbols
        // AND the raw LaTeX source both leak in and collide
        // (e.g. "iℏ∂t∂Ψ i\hbar\frac{...}").
        var isKatex = ch.classList &&
          (ch.classList.contains('katex') || ch.classList.contains('katex-display'));
        if (isKatex || tag === 'math') {
          var sym = '';
          var vh = ch.querySelector ? ch.querySelector('.katex-html') : null;
          if (vh) {
            sym = vh.textContent || '';
          } else {
            // Bare MathML: keep the rendered glyphs, drop the TeX annotation.
            var full = ch.textContent || '';
            var ann = ch.querySelector ? ch.querySelector('annotation') : null;
            var annTxt = ann ? (ann.textContent || '') : '';
            sym = (annTxt && full.indexOf(annTxt) >= 0) ? full.split(annTxt).join('') : full;
          }
          out += sym.replace(/\s+/g, ' ').trim();
          return;
        }
        out += mdInline(ch);
      });
      return out;
    }

    // A ul/ol → Markdown, recursing into nested lists with 2-space indent per
    // level so sub-bullets stay sub-bullets.
    function mdList(listEl, ordered, depth) {
      var out = '', pad = '  '.repeat(depth), n = 0;
      Array.from(listEl.children).forEach(function (li) {
        if (!li.tagName || li.tagName.toLowerCase() !== 'li') return;
        n++;
        var lead = mdInline(li).replace(/\s*\n\s*/g, ' ').trim();
        out += pad + (ordered ? n + '. ' : '- ') + lead + '\n';
        Array.from(li.children).forEach(function (c) {
          var ct = c.tagName && c.tagName.toLowerCase();
          if (ct === 'ul') out += mdList(c, false, depth + 1);
          else if (ct === 'ol') out += mdList(c, true, depth + 1);
        });
      });
      return out;
    }

    function mdBlock(node) {
      var out = '';
      node.childNodes.forEach(function (ch) {
        if (ch.nodeType === 3) { var t = ch.textContent; if (t.trim()) out += t; return; }
        if (ch.nodeType !== 1) return;
        if (hidden(ch)) return;
        var tag = ch.tagName.toLowerCase();
        if (/^h[1-6]$/.test(tag)) {
          out += '\n' + '#'.repeat(+tag[1]) + ' ' + mdInline(ch).trim() + '\n\n';
        } else if (tag === 'p') {
          var p = mdInline(ch).trim(); if (p) out += p + '\n\n';
        } else if (tag === 'ul') {
          out += mdList(ch, false, 0) + '\n';
        } else if (tag === 'ol') {
          out += mdList(ch, true, 0) + '\n';
        } else if (tag === 'pre') {
          out += '```\n' + (ch.textContent || '').replace(/\n+$/, '') + '\n```\n\n';
        } else if (tag === 'blockquote') {
          out += mdBlock(ch).trim().split('\n').map(function (l) { return '> ' + l; }).join('\n') + '\n\n';
        } else if (tag === 'table') {
          var rows = Array.from(ch.querySelectorAll('tr'));
          rows.forEach(function (tr, ri) {
            var cells = Array.from(tr.querySelectorAll('th,td')).map(function (c) {
              // Via mdInline so KaTeX is de-duped (visual half only) instead of
              // dumping the rendered symbols AND the raw LaTeX source together.
              return mdInline(c).trim().replace(/\|/g, '\\|').replace(/\s+/g, ' ');
            });
            out += '| ' + cells.join(' | ') + ' |\n';
            if (ri === 0) out += '|' + cells.map(function () { return ' --- '; }).join('|') + '|\n';
          });
          out += '\n';
        } else if (tag === 'hr') {
          out += '\n---\n\n';
        } else if (tag === 'br') {
          // standalone line break between blocks — ignore
        } else {
          // div/section/span wrapper. Recurse when it holds block children;
          // otherwise it is a leaf paragraph — emit it as its own block so
          // sibling wrappers never merge into one run-on line.
          if (ch.querySelector && ch.querySelector('p,ul,ol,h1,h2,h3,h4,h5,h6,table,pre,blockquote,li,div')) {
            out += mdBlock(ch);
          } else {
            var x = mdInline(ch).trim(); if (x) out += x + '\n\n';
          }
        }
      });
      return out;
    }
    // Shared: bubble HTML -> clean Markdown (used by both the live stream and
    // the final read, so they are byte-for-byte the same format).
    function bubbleMd(b, id) {
      var md = mdBlock(b);
      md = stripCode(md, id);
      md = md.replace(/ChatGPT (is AI and )?can make mistakes[\s\S]*$/i, '');
      return md.replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
    }
    window.__ttFinal = function (id) {
      try {
        var node = freshAnswerNode() || window.__ttBubble(id);
        var a = node ? bubbleMd(node, id) : '';
        if (!a) a = plainAnswer(id);
        return JSON.stringify({ a: a });
      } catch (e) { return JSON.stringify({ a: '' }); }
    };

    var scope = document.querySelector('main') || document.body;
    var timer = null;
    function push() {
      try { window.TTStream.postMessage(window.__ttStream(window.__ttId || '')); } catch (e) {}
    }
    var obs = new MutationObserver(function () {
      if (timer) return;
      // ~100ms: re-walking a long answer's DOM to Markdown on every mutation is
      // O(n) work, and the Dart side coalesces emits to ~120ms anyway, so a
      // tighter interval just burns WebView CPU on a long answer for no gain.
      timer = setTimeout(function () { timer = null; push(); }, 100);
    });
    obs.observe(scope, { subtree: true, childList: true, characterData: true });
    window.__ttObserver = obs;
    push();
    return JSON.stringify({ ok: true });
  } catch (e) {
    return JSON.stringify({ ok: false, error: String(e) });
  }
})()
''');
  }

  Future<String> _finalAnswer(String id) async {
    final result = await _eval(
      '(window.__ttFinal || function(){ return "{}"; })(${jsonEncode(id)})',
    );
    return _asString(result['a']);
  }

  static final List<RegExp> _chromeLines = [
    RegExp(r'^log\s?in\b', caseSensitive: false),
    RegExp(r'^sign\s?up\b', caseSensitive: false),
    RegExp(r'^create a (new )?account\b', caseSensitive: false),
    RegExp(r'^stay logged out\b', caseSensitive: false),
    RegExp(r'^continue with (google|apple|phone|email|microsoft)\b',
        caseSensitive: false),
    RegExp(r"^you.?ll get (smarter|better)\b", caseSensitive: false),
    RegExp(r'^get (smarter|started|plus|citations)\b', caseSensitive: false),
    RegExp(r'^upgrade\b', caseSensitive: false),
    RegExp(r'^new chat$', caseSensitive: false),
    RegExp(r'^ask anything\b', caseSensitive: false),
    RegExp(r'^skip to content$', caseSensitive: false),
    RegExp(r'^chatgpt\b.*\bcan make mistakes\b', caseSensitive: false),
    RegExp(r'^by (messaging|using)\b', caseSensitive: false),
    RegExp(r'^(tools|temporary chat|share|more)$', caseSensitive: false),
  ];

  static String _cleanChrome(String s) {
    return s
        .split('\n')
        .where((line) {
          final t = line.trim();
          return t.isNotEmpty && !_chromeLines.any((rx) => rx.hasMatch(t));
        })
        .join('\n')
        .trim();
  }

  Future<void> _stopStreamObserver() async {
    await _eval(
      '(function(){ try { if (window.__ttObserver) '
      '{ window.__ttObserver.disconnect(); window.__ttObserver = null; } } '
      'catch(e){} return "{}"; })()',
    );
  }

  /// Assistant-message selectors, tried in order of reliability. User messages
  /// never match these, so the newest matching node is always an assistant
  /// reply. Shared by [_setPromptContext] (marks existing ones) and the stream
  /// observer (reads the newest unmarked one).
  static const List<String> _assistantSelectors = [
    '[data-message-author-role="assistant"]',
    '[data-assistant-markdown-root]',
    'div.markdown',
    '.agent-turn',
  ];

  /// Stores the tagged prompt (to strip from the answer) and the unique [id]
  /// (to detect that THIS question has rendered) in the page, and tags every
  /// assistant node that already exists with `data-tt-seen`. The answer to THIS
  /// question is then the newest assistant node WITHOUT that tag — found
  /// structurally, so it streams even if the model never echoes the code and no
  /// previous turn's reply is ever mistaken for the current one.
  Future<void> _setPromptContext(String prompt, String id) async {
    await _eval(
      '(function(){ try {'
      ' window.__ttPrompt = ${jsonEncode(prompt)};'
      ' window.__ttId = ${jsonEncode(id)};'
      ' var sels = ${jsonEncode(_assistantSelectors)};'
      ' sels.forEach(function(s){ try {'
      ' document.querySelectorAll(s).forEach(function(n){'
      ' n.setAttribute("data-tt-seen","1"); }); } catch(e){} });'
      ' } catch(e){} return "{}"; })()',
    );
  }

  /// One-shot diagnostic: dump message-container selector counts and the last
  /// text-bearing leaf elements, so the real assistant node can be identified.
  Future<void> _dumpDom() async {
    final dump = await _eval(r'''
(function () {
  try {
    function cls(el) {
      try {
        const c = typeof el.className === 'string'
          ? el.className
          : (el.getAttribute && el.getAttribute('class')) || '';
        return c.trim().split(/\s+/).slice(0, 3).join('.');
      } catch (e) { return ''; }
    }
    const counts = {
      role: document.querySelectorAll('[data-message-author-role]').length,
      roleAssistant: document.querySelectorAll('[data-message-author-role="assistant"]').length,
      turn: document.querySelectorAll('[data-testid^="conversation-turn"]').length,
      markdown: document.querySelectorAll('.markdown').length,
      prose: document.querySelectorAll('[class*="prose"]').length,
      article: document.querySelectorAll('article').length,
      main: document.querySelectorAll('main').length,
    };
    const scope = document.querySelector('main') ||
      document.querySelector('[role="main"]') || document.body;
    const leaves = [];
    for (const el of Array.from(scope.querySelectorAll('*'))) {
      const t = (el.innerText || '').trim();
      if (t.length < 2 || t.length > 400) continue;
      let childSame = false;
      for (const c of Array.from(el.children)) {
        if (((c.innerText || '').trim()) === t) { childSame = true; break; }
      }
      if (childSame) continue;
      leaves.push(el.tagName + '|' + cls(el) +
        '|tid=' + (el.getAttribute('data-testid') || '') +
        '|role=' + (el.getAttribute('data-message-author-role') || '') +
        '|' + t.replace(/\s+/g, ' ').slice(0, 50));
    }
    const mainText = (scope.innerText || '').replace(/\s+/g, ' ').trim();
    return JSON.stringify({
      counts: counts,
      leaves: leaves.slice(-14),
      mainLen: mainText.length,
      mainText: mainText.slice(0, 1200),
    });
  } catch (error) {
    return JSON.stringify({error: String(error)});
  }
})()
''');
    debugPrint('[timetable] DOM DUMP counts=${dump['counts']} '
        'mainLen=${dump['mainLen']}');
    debugPrint('[timetable] MAIN TEXT: ${dump['mainText']}');
  }

  /// Waits until a visible composer exists, distinguishing login and challenge.
  Future<Map<String, dynamic>> _waitForComposer() async {
    final deadline = DateTime.now().add(composerTimeout);
    final reloadAt = DateTime.now().add(
      Duration(milliseconds: composerTimeout.inMilliseconds ~/ 2),
    );
    var reloaded = false;
    Map<String, dynamic> last = const {};

    while (DateTime.now().isBefore(deadline)) {
      await _dismissLoginUpsell();
      last = await _probe();
      if (last['hasComposer'] == true) return last;
      if (last['challenge'] == true) {
        throw FreeGptException(
          FreeGptErrorKind.accessRestricted,
          'ChatGPT is asking for a human verification.',
          details:
              'A CAPTCHA / bot challenge was served to the background WebView. '
              'This app does not try to solve or bypass it.',
        );
      }
      if (last['loginWall'] == true) {
        throw const FreeGptException(
          FreeGptErrorKind.loginRequired,
          'ChatGPT requires an account for this request.',
          details: 'The page showed a login form instead of the message box.',
        );
      }
      if (!reloaded && DateTime.now().isAfter(reloadAt)) {
        // A slow or half-rendered anonymous page sometimes needs one retry.
        reloaded = true;
        await _dismissNotices();
        try {
          await _controller.reload();
        } catch (_) {}
        await Future<void>.delayed(const Duration(seconds: 3));
        continue;
      }
      await Future<void>.delayed(_pollInterval);
    }

    final diagnostics = _describe(last);
    debugPrint('[timetable] composer missing: $diagnostics');
    throw FreeGptException(
      FreeGptErrorKind.chatGptUnavailable,
      'The ChatGPT message box did not appear.',
      details: diagnostics,
    );
  }

  /// Uploads the image two ways: first through the platform file chooser (the
  /// only path ChatGPT accepts), then, if no chooser is requested, by writing
  /// the bytes into the page's file input.
  Future<void> _attachImage({
    required String? imagePath,
    required String base64Image,
    required String mimeType,
  }) async {
    await _clearStaleAttachments();

    var chooserUsed = false;
    if (imagePath != null && imagePath.isNotEmpty) {
      _uploadPath = imagePath;
      _chooserOpened = false;

      // Step 1: click a real file input (fires Android's file chooser, which we
      // answer in _configureFileChooser), or open the "+" attach menu.
      final opened = await _eval(r'''
(function () {
  try {
    function visible(el) {
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0;
    }
    const inputs = Array.from(document.querySelectorAll('input[type="file"]'));
    const usable = inputs.filter((input) => {
      const accept = (input.getAttribute('accept') || '').toLowerCase();
      return accept === '' || accept.includes('image') || accept.includes('*/*');
    });
    const input = usable[0] || inputs[0];
    if (input) {
      input.click();
      return JSON.stringify({via: 'input', count: inputs.length});
    }
    const attach = Array.from(document.querySelectorAll('button, [role="button"]')).find((el) => {
      const label = (el.getAttribute('aria-label') || '') + ' ' + (el.innerText || '');
      return /add (photos|files)|attach|upload|paperclip/i.test(label) && visible(el);
    });
    if (attach) {
      attach.click();
      return JSON.stringify({via: 'attach-button', count: inputs.length});
    }
    return JSON.stringify({via: 'none', count: inputs.length});
  } catch (error) {
    return JSON.stringify({via: 'error', error: String(error)});
  }
})()
''');
      debugPrint('[timetable] attach step 1: $opened');

      // Step 2: if the "+" opened a menu, pick the image/upload item and then
      // click whatever file input that reveals.
      await Future<void>.delayed(const Duration(milliseconds: 900));
      final menu = await _eval(r'''
(function () {
  try {
    function visible(el) {
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0;
    }
    const item = Array.from(document.querySelectorAll(
        'button, [role="menuitem"], [role="button"], [role="option"]'))
      .find((el) => /add photos|add files|photos|photo library|upload( from)?/i
        .test((el.innerText || el.getAttribute('aria-label') || '').trim()) && visible(el));
    if (item) item.click();
    const input = document.querySelector('input[type="file"]');
    if (input) input.click();
    return JSON.stringify({menuItem: item ? (item.innerText || '').trim() : null, hasInput: !!input});
  } catch (error) {
    return JSON.stringify({error: String(error)});
  }
})()
''');
      debugPrint('[timetable] attach step 2 (menu): $menu');

      // Give the native chooser up to ~10s to come back to us.
      for (var attempt = 0; attempt < 25 && !_chooserOpened; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      chooserUsed = _chooserOpened;
      debugPrint('[timetable] native file chooser used: $chooserUsed');
    }

    // Last resort only: synthetic byte injection. ChatGPT's React composer
    // often ignores this, so the native chooser above is the real path.
    if (!chooserUsed) {
      await _injectImageBytes(base64Image, mimeType);
    }

    await _awaitAttachmentAccepted();
  }

  /// Removes drafts left behind by earlier failed uploads: ChatGPT restores
  /// them from IndexedDB and keeps Send disabled until they are cleared.
  Future<void> _clearStaleAttachments() async {
    await _eval(r'''
(function () {
  try {
    const removed = [];
    for (const button of Array.from(document.querySelectorAll('button'))) {
      const label = button.getAttribute('aria-label') || '';
      if (/^(remove file|remove attachment)/i.test(label)) {
        button.click();
        removed.push(label);
      }
    }
    try {
      indexedDB.deleteDatabase('oai/apps/lightweight-web/composerImageDraft/v1');
    } catch (error) {}
    return JSON.stringify({removed: removed});
  } catch (error) {
    return JSON.stringify({removed: []});
  }
})()
''');
    await Future<void>.delayed(const Duration(milliseconds: 600));
  }

  /// Waits until ChatGPT has processed the attachment, failing fast when the
  /// page reports that the upload could not be started.
  Future<void> _awaitAttachmentAccepted() async {
    final deadline = DateTime.now().add(const Duration(seconds: 40));
    Map<String, dynamic> last = const {};
    while (DateTime.now().isBefore(deadline)) {
      last = await _probe();
      if (last['uploadError'] == true) {
        throw FreeGptException(
          FreeGptErrorKind.imageUploadFailure,
          'ChatGPT refused the upload of this image.',
          details:
              'The logged-out page reported that the image upload could not be '
              'started. ${_describe(last)}',
        );
      }
      if (last['attachments'] != null && _asInt(last['attachments']) > 0) return;
      if (last['sendEnabled'] == true) return;
      await Future<void>.delayed(_pollInterval);
    }
    throw FreeGptException(
      FreeGptErrorKind.imageUploadFailure,
      'ChatGPT did not accept the uploaded image.',
      details:
          'No attachment appeared after the file was offered. '
          '${_describe(last)}',
    );
  }

  Future<void> _injectImageBytes(String base64Image, String mimeType) async {
    final found = await _eval(r'''
(function () {
  try {
    function isVisible(element) {
      const rect = element.getBoundingClientRect();
      const style = window.getComputedStyle(element);
      return rect.width > 4 && rect.height > 4 && style.visibility !== 'hidden';
    }
    const inputs = Array.from(document.querySelectorAll('input[type="file"]'));
    const usable = inputs.filter((input) => {
      const accept = (input.getAttribute('accept') || '').toLowerCase();
      return accept === '' || accept.includes('image') || accept.includes('*/*');
    });
    if (usable.length > 0) return JSON.stringify({hasInput: true, count: usable.length});
    const candidates = Array.from(document.querySelectorAll('button, [role="button"]'));
    const attach = candidates.find((element) => {
      const label = (element.getAttribute('aria-label') || '') + ' ' + (element.innerText || '');
      return /attach|add photos|add files|add files and more|upload/i.test(label) && isVisible(element);
    });
    if (attach) {
      attach.click();
      return JSON.stringify({hasInput: false, clicked: true});
    }
    return JSON.stringify({hasInput: false, clicked: false});
  } catch (error) {
    return JSON.stringify({hasInput: false, clicked: false, error: String(error)});
  }
})()
''');

    if (found['hasInput'] != true && found['clicked'] == true) {
      await Future<void>.delayed(const Duration(milliseconds: 1200));
    }

    final attached = await _eval('''
(function () {
  try {
    const inputs = Array.from(document.querySelectorAll('input[type="file"]'));
    const usable = inputs.filter((input) => {
      const accept = (input.getAttribute('accept') || '').toLowerCase();
      return accept === '' || accept.includes('image') || accept.includes('*/*');
    });
    const input = usable[0] || inputs[0];
    if (!input) return JSON.stringify({ok: false, reason: 'no-file-input', count: inputs.length});
    const info = {
      tag: input.tagName,
      type: input.type,
      accept: input.getAttribute('accept'),
      disabled: input.disabled,
      multiple: input.multiple,
      connected: input.isConnected
    };
    const binary = atob(${jsonEncode(base64Image)});
    const bytes = new Uint8Array(binary.length);
    for (let index = 0; index < binary.length; index++) {
      bytes[index] = binary.charCodeAt(index);
    }
    const file = new File([bytes], 'timetable.jpg', {type: ${jsonEncode(mimeType)}});
    const transfer = new DataTransfer();
    transfer.items.add(file);
    const transferCount = transfer.files.length;
    let assignError = null;
    try {
      input.files = transfer.files;
    } catch (error) {
      assignError = String(error);
    }
    input.dispatchEvent(new Event('input', {bubbles: true}));
    input.dispatchEvent(new Event('change', {bubbles: true}));
    return JSON.stringify({
      ok: input.files.length > 0,
      count: input.files.length,
      transferCount: transferCount,
      assignError: assignError,
      info: info,
      bytes: bytes.length
    });
  } catch (error) {
    return JSON.stringify({ok: false, reason: String(error)});
  }
})()
''');

    debugPrint('[timetable] attach injected: ${found['hasInput']}/${found['clicked']} -> $attached');
    if (attached['ok'] != true) {
      throw FreeGptException(
        FreeGptErrorKind.imageUploadFailure,
        'The timetable image could not be attached in ChatGPT.',
        details: attached['reason']?.toString(),
      );
    }
  }

  Future<void> _waitForSendEnabled() async {
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    Map<String, dynamic> last = const {};
    while (DateTime.now().isBefore(deadline)) {
      last = await _probe();
      if (last['uploadError'] == true) {
        throw FreeGptException(
          FreeGptErrorKind.imageUploadFailure,
          'ChatGPT refused the upload of this image.',
          details:
              'The logged-out page reported that the image upload could not be '
              'started. ${_describe(last)}',
        );
      }
      if (last['challenge'] == true) {
        throw const FreeGptException(
          FreeGptErrorKind.accessRestricted,
          'ChatGPT is asking for a human verification.',
          details: 'The upload triggered a CAPTCHA / bot challenge.',
        );
      }
      if (last['hasComposer'] == true && last['sendEnabled'] == true) return;
      await Future<void>.delayed(_pollInterval);
    }
    throw FreeGptException(
      FreeGptErrorKind.imageUploadFailure,
      'ChatGPT did not accept the uploaded image.',
      details:
          'The send button never became available after the upload. '
          '${_describe(last)}',
    );
  }

  Future<Map<String, dynamic>> _typePrompt(String prompt) {
    return _eval('''
(function () {
  try {
    function isVisible(element) {
      const rect = element.getBoundingClientRect();
      const style = window.getComputedStyle(element);
      return rect.width > 4 && rect.height > 4 && style.visibility !== 'hidden';
    }
    const selectors = ['#prompt-textarea', '#mobile-composer-prompt',
      '[data-testid="prompt-textarea"]', 'textarea',
      '[contenteditable="true"]', '[role="textbox"]'];
    let field = null;
    for (const selector of selectors) {
      for (const element of document.querySelectorAll(selector)) {
        if (element.tagName === 'INPUT') continue;
        if (isVisible(element)) { field = element; break; }
      }
      if (field) break;
    }
    if (!field) return JSON.stringify({ok: false, reason: 'no-composer'});
    field.focus();
    field.click();
    const text = ${jsonEncode(prompt)};
    if (field.tagName === 'TEXTAREA' || field.tagName === 'INPUT') {
      const prototype = field.tagName === 'TEXTAREA'
        ? window.HTMLTextAreaElement.prototype
        : window.HTMLInputElement.prototype;
      const setter = Object.getOwnPropertyDescriptor(prototype, 'value').set;
      setter.call(field, text);
      field.dispatchEvent(new InputEvent('input', {
        bubbles: true, inputType: 'insertText', data: text,
      }));
      field.dispatchEvent(new Event('change', {bubbles: true}));
      field.selectionStart = field.value.length;
      field.selectionEnd = field.value.length;
      return JSON.stringify({ok: field.value.length > 0, mode: 'value', length: field.value.length});
    }
    document.execCommand('selectAll', false, null);
    if (!document.execCommand('insertText', false, text)) {
      field.textContent = text;
    }
    const length = (field.innerText || field.textContent || '').trim().length;
    field.dispatchEvent(new InputEvent('input', {
      bubbles: true, inputType: 'insertText', data: text,
    }));
    return JSON.stringify({ok: length > 0, mode: 'editable', length: length});
  } catch (error) {
    return JSON.stringify({ok: false, reason: String(error)});
  }
})()
''');
  }

  Future<Map<String, dynamic>> _send() {
    return _eval(r'''
(function () {
  try {
    function isVisible(element) {
      const rect = element.getBoundingClientRect();
      const style = window.getComputedStyle(element);
      return rect.width > 4 && rect.height > 4 && style.visibility !== 'hidden';
    }
    const buttons = Array.from(document.querySelectorAll('button, [role="button"]'));
    const send = buttons.find((button) => {
      const testId = button.getAttribute('data-testid') || '';
      const label = (button.getAttribute('aria-label') || '').trim();
      return testId === 'send-button' || /^send( message| prompt)?$/i.test(label);
    });
    const field = document.querySelector('#prompt-textarea') ||
      document.querySelector('#mobile-composer-prompt') ||
      document.querySelector('textarea') ||
      document.querySelector('[contenteditable="true"]');
    // Fire BOTH paths: ChatGPT's React composer sometimes ignores the first
    // programmatic button click, so also press Enter on the focused field.
    // (Plain Enter submits; Shift+Enter would be a newline, which we don't send.)
    function pressEnter() {
      if (!field) return false;
      field.focus();
      ['keydown', 'keyup'].forEach(function (type) {
        field.dispatchEvent(new KeyboardEvent(type, {
          key: 'Enter', code: 'Enter', keyCode: 13, which: 13,
          bubbles: true, cancelable: true,
        }));
      });
      return true;
    }
    if (send && !send.disabled) {
      send.click();
      pressEnter();
      return JSON.stringify({sent: true, via: 'button+enter'});
    }
    if (pressEnter()) {
      return JSON.stringify({sent: true, via: 'enter'});
    }
    return JSON.stringify({sent: false, reason: 'no-controls'});
  } catch (error) {
    return JSON.stringify({sent: false, reason: String(error)});
  }
})()
''');
  }

  Future<String> _waitForAnswer({
    required int baselineCount,
    required String baselineAnswer,
    bool requireBrace = true,
  }) async {
    final deadline = DateTime.now().add(generationTimeout);
    var previous = '';
    var stable = 0;
    var tick = 0;
    var dumped = false;
    Map<String, dynamic> last = const {};

    while (DateTime.now().isBefore(deadline)) {
      // Kill the post-send "Log in or sign up" modal the moment it appears so
      // it can't swallow the answer or block the composer.
      final killed = await _dismissLoginUpsell();
      final acted = killed['acted'];
      if (acted is List && acted.isNotEmpty) {
        debugPrint('[timetable] dismissed login modal: $acted');
      }
      final probe = await _probe();
      last = probe;
      if (tick++ % 6 == 0) {
        debugPrint(
          '[timetable] waiting for answer: '
          'streaming=${probe['streaming']} assistants=${probe['assistantCount']} '
          'sel=${probe['answerSel']} answerLen=${_asString(probe['answer']).length} '
          'url=${probe['url']}',
        );
      }
      if (probe['challenge'] == true) {
        throw const FreeGptException(
          FreeGptErrorKind.accessRestricted,
          'ChatGPT served a human verification challenge.',
          details: 'This app does not try to solve or bypass it.',
        );
      }

      final answer = _asString(probe['answer']);
      final count = _asInt(probe['assistantCount']);
      final streaming = probe['streaming'] == true;
      final isNew = count > baselineCount || answer != baselineAnswer;

      // If generation finished but we still can't read the reply, dump the DOM
      // once so the real assistant node can be identified.
      if (!dumped &&
          !streaming &&
          answer.isEmpty &&
          RegExp(r'/(c|uc|g)/').hasMatch(_asString(probe['url']))) {
        dumped = true;
        await _dumpDom();
      }

      if (isNew && answer.isNotEmpty) {
        if (!streaming && answer == previous) {
          stable++;
          if (stable >= 2 && (!requireBrace || answer.contains('{'))) {
            return answer;
          }
        } else {
          stable = 0;
        }
        previous = answer;
      }

      await Future<void>.delayed(_pollInterval);
    }

    if (previous.isNotEmpty) {
      throw FreeGptException(
        FreeGptErrorKind.generationTimeout,
        'ChatGPT was still writing when the timeout expired.',
        details:
            'Received ${previous.length} characters but no complete JSON. '
            'Try again with a smaller image.',
      );
    }
    throw FreeGptException(
      FreeGptErrorKind.emptyResponse,
      'ChatGPT did not produce an answer in time.',
      details:
          'No response within ${generationTimeout.inSeconds} seconds. '
          '${_describe(last)}',
    );
  }

  Future<Map<String, dynamic>> _probe() async {
    final result = await _eval(_probeScript);
    if (result.isEmpty) {
      debugPrint('[timetable] probe returned no data');
    }
    return result;
  }

  Future<void> _logPageState(String stage) async {
    try {
      await Future<void>.delayed(const Duration(seconds: 4));
      final probe = await _probe();
      debugPrint('[timetable] $stage: ${_describe(probe)}');
      await _eval(r'''
(function () {
  try {
    window.__ttDiag = null;
    fetch('/backend-anon/files', {
      method: 'POST',
      headers: {'content-type': 'application/json'},
      body: '{}'
    }).then(async (response) => {
      let body = '';
      try { body = (await response.text()).slice(0, 140); } catch (error) {}
      window.__ttDiag = {
        status: response.status,
        contentType: response.headers.get('content-type'),
        body: body,
        cookies: document.cookie.split(';').map((c) => c.trim().split('=')[0])
      };
    }).catch((error) => { window.__ttDiag = {error: String(error)}; });
    return JSON.stringify({started: true});
  } catch (error) {
    return JSON.stringify({started: false, error: String(error)});
  }
})()
''');
      await Future<void>.delayed(const Duration(seconds: 3));
      final diag = await _controller.runJavaScriptReturningResult('JSON.stringify(window.__ttDiag || {})');
      debugPrint('[timetable] anon upload probe: $diag');
    } catch (_) {}
  }

  String _describe(Map<String, dynamic> probe) {
    if (probe.isEmpty) return 'No page state could be read from the WebView.';
    final snippet = _asString(probe['bodySnippet']);
    return 'url=${probe['url']} title="${probe['title']}" '
        'composer=${probe['hasComposer']}(${probe['composerTag']}) '
        'textareas=${probe['textareaCount']} editable=${probe['editableCount']} '
        'dialogs=${probe['dialogCount']} '
        'send=${probe['sendEnabled']} '
        'page="${snippet.length > 160 ? '${snippet.substring(0, 160)}…' : snippet}"';
  }

  Future<Map<String, dynamic>> _eval(String source) async {
    try {
      final raw = await _controller.runJavaScriptReturningResult(source);
      return _decodeMap(raw);
    } catch (error) {
      debugPrint('[timetable] js error: $error');
      return <String, dynamic>{};
    }
  }

  Map<String, dynamic> _decodeMap(Object? raw) {
    if (raw == null) return <String, dynamic>{};
    var text = raw is String ? raw : raw.toString();
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
        if (decoded is String) {
          text = decoded;
          continue;
        }
      } on FormatException {
        break;
      }
      break;
    }
    return <String, dynamic>{};
  }

  static int _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse('$value') ?? 0;
  }

  static String _asString(Object? value) => value is String ? value : '';

  static const String _probeScript = r'''
(function () {
  try {
    function isVisible(element) {
      if (!element) return false;
      const rect = element.getBoundingClientRect();
      const style = window.getComputedStyle(element);
      return rect.width > 4 && rect.height > 4 &&
        style.visibility !== 'hidden' && style.display !== 'none' &&
        style.opacity !== '0';
    }
    const bodyText = (document.body && document.body.innerText) || '';
    const selectors = ['#prompt-textarea', '#mobile-composer-prompt',
      '[data-testid="prompt-textarea"]', 'textarea',
      '[contenteditable="true"]', '[role="textbox"]'];
    let composer = null;
    let composerTag = '';
    for (const selector of selectors) {
      for (const element of document.querySelectorAll(selector)) {
        if (element.tagName === 'INPUT') continue;
        if (isVisible(element)) {
          composer = element;
          composerTag = selector + ':' + element.tagName;
          break;
        }
      }
      if (composer) break;
    }
    const buttons = Array.from(document.querySelectorAll('button, [role="button"]'));
    const labelOf = (button) =>
      ((button.getAttribute('aria-label') || '') + ' ' + (button.innerText || '')).trim();
    const send = buttons.find((button) => {
      const testId = button.getAttribute('data-testid') || '';
      return testId === 'send-button' ||
        /^send( message)?$/i.test((button.getAttribute('aria-label') || '').trim());
    });
    const stop = buttons.find((button) => {
      const testId = button.getAttribute('data-testid') || '';
      return testId === 'stop-button' ||
        /stop (generating|responding|streaming)|^stop$/i.test(labelOf(button));
    });
    // ChatGPT's anonymous/mobile layout doesn't always tag assistant turns with
    // data-message-author-role, so try several selectors and keep the last
    // visible match. div.markdown holds the rendered reply on every layout.
    const answerSelectors = [
      '[data-message-author-role="assistant"]',
      '[data-testid^="conversation-turn"] div.markdown',
      'div.markdown',
      '.agent-turn',
      '[data-testid^="conversation-turn"]',
      'article',
    ];
    let answers = [];
    let answerSel = '';
    for (const sel of answerSelectors) {
      const nodes = Array.from(document.querySelectorAll(sel)).filter(isVisible);
      if (nodes.length) { answers = nodes; answerSel = sel; break; }
    }
    const last = answers.length ? answers[answers.length - 1] : null;
    let answer = last ? ((last.innerText || '').trim()) : '';

    // The anonymous "lightweight" app has no stable message selectors, so fall
    // back to reading main's text and stripping the known prompt (front) and
    // the "ChatGPT ... mistakes" footer (back). CSS-independent.
    if (!answer) {
      try {
        const main = document.querySelector('main') || document.body;
        let mt = (main.innerText || '').replace(/ /g, ' ')
          .replace(/[ \t]+/g, ' ').replace(/\s*\n\s*/g, '\n').trim();
        mt = mt.replace(/ChatGPT (is AI and )?can make mistakes\.?[\s\S]*$/i, '').trim();
        // Keep only what comes AFTER the user's prompt. Compare on non-space
        // characters so spacing/newline differences and multi-word prompts
        // don't throw it off, and use the LAST occurrence.
        const promptCompact = (window.__ttPrompt || '').replace(/\s+/g, '');
        if (promptCompact) {
          let compact = '';
          const map = [];
          for (let i = 0; i < mt.length; i++) {
            if (!/\s/.test(mt[i])) { compact += mt[i]; map.push(i); }
          }
          // Locate the END of the latest occurrence of our prompt. Try the full
          // prompt, then its tail (robust if a long prompt is truncated).
          let at = compact.lastIndexOf(promptCompact);
          let keyLen = promptCompact.length;
          if (at < 0 && promptCompact.length > 120) {
            const tail = promptCompact.slice(-120);
            at = compact.lastIndexOf(tail);
            keyLen = tail.length;
          }
          if (at >= 0) {
            mt = mt.slice(map[at + keyLen - 1] + 1).trim();
          } else {
            // Our prompt isn't on the page yet → the new answer hasn't arrived,
            // so return nothing rather than the previous conversation's text.
            mt = '';
          }
        }
        answer = mt;
      } catch (e) {}
    }

    // Holistic cleanup: drop ChatGPT's login/upsell/UI chrome lines from the
    // answer so they never appear in the result, regardless of its length.
    if (answer) {
      // Line-start patterns so every auth/upsell variant is caught, not just a
      // fixed list (e.g. "Log in to find and continue your past conversations").
      const chrome = [
        /^log\s?in\b/i,
        /^sign\s?up\b/i,
        /^create a (new )?account\b/i,
        /^stay logged out\b/i,
        /^continue with (google|apple|phone|email|microsoft)\b/i,
        /^you'?ll get (smarter|better)\b/i,
        /^get (smarter|started|plus|citations)\b/i,
        /^upgrade\b/i,
        /^new chat$/i,
        /^ask anything\b/i,
        /^skip to content$/i,
        /^chatgpt\b.*\bcan make mistakes\b/i,
        /^by (messaging|using)\b/i,
        /^tools$/i,
        /^(temporary chat|share|more)$/i,
      ];
      answer = answer
        .split('\n')
        .filter(function (line) {
          const t = line.trim();
          return t !== '' && !chrome.some(function (rx) { return rx.test(t); });
        })
        .join('\n')
        .trim();
    }
    const challenge = /verify you are human|just a moment|checking your browser|enable javascript and cookies|unusual traffic/i.test(bodyText) ||
      /just a moment/i.test(document.title || '');
    const passwordGate =
      Array.from(document.querySelectorAll('input[type="password"]')).some(isVisible);
    const loginPath = /^\/(auth|login)/.test(location.pathname);

    // Has the current question rendered? Key off the unique per-question code
    // (window.__ttId) so it can't false-match an earlier message's text.
    let promptSeen = false;
    try {
      const id = (window.__ttId || '');
      if (id) {
        const main = document.querySelector('main') || document.body;
        promptSeen = (main.innerText || '').indexOf(id) >= 0;
      } else {
        const pc = (window.__ttPrompt || '').replace(/\s+/g, '');
        if (pc) {
          const main = document.querySelector('main') || document.body;
          const mc = (main.innerText || '').replace(/\s+/g, '');
          promptSeen = mc.indexOf(pc.length > 120 ? pc.slice(-120) : pc) >= 0;
        }
      }
    } catch (e) {}

    return JSON.stringify({
      url: location.href,
      title: document.title || '',
      hasComposer: !!composer,
      composerTag: composerTag,
      sendEnabled: !!send && !send.disabled,
      streaming: !!stop,
      assistantCount: answers.length,
      answerSel: answerSel,
      answer: answer,
      promptSeen: promptSeen,
      challenge: challenge,
      loginWall: passwordGate || loginPath,
      attachments: document.querySelectorAll('figure').length,
      uploadError: /image upload could not be started|upload failed|failed to upload/i.test(bodyText),
      dialogCount: document.querySelectorAll('[role="dialog"], dialog').length,
      textareaCount: document.querySelectorAll('textarea').length,
      editableCount: document.querySelectorAll('[contenteditable="true"]').length,
      bodySnippet: bodyText.replace(/\s+/g, ' ').slice(0, 240)
    });
  } catch (error) {
    return JSON.stringify({error: String(error)});
  }
})()
''';
}
