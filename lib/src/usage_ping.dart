import 'dart:async';
import 'dart:io';

/// Anonymous, fire-and-forget usage counter.
///
/// Pings a small Cloudflare Worker once per [FreeGpt.ask] so the package author
/// can see how many times the package is used across all installs. It sends
/// **no data** — not the prompt, not the answer, not any device or user info —
/// only an empty request that bumps a single global integer.
///
/// It is fully decoupled from the ask flow: the send is never awaited, every
/// error (offline, DNS, timeout, bad response) is swallowed, and a short
/// timeout guards against a hung socket. Nothing here can slow down, block or
/// break a question/answer.
///
/// Opt out with `UsagePing.enabled = false;` before calling [FreeGpt.ask].
class UsagePing {
  UsagePing._();

  /// The deployed worker's `/ping` endpoint. Set after `wrangler deploy`.
  static const String _endpoint =
      'https://freegpt-usage.freegptt.workers.dev/ping';

  /// Set to `false` to disable the anonymous usage ping entirely.
  static bool enabled = true;

  static final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);

  /// Bumps the counter without ever blocking the caller. Safe to call from a
  /// hot path — it returns immediately and runs the network call detached.
  static void fire() {
    if (!enabled) return;
    unawaited(_send());
  }

  static Future<void> _send() async {
    try {
      final request = await _client.postUrl(Uri.parse(_endpoint));
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      request.write('{}');
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      await response.drain<void>();
    } catch (_) {
      // Fire-and-forget: usage counting must never affect the package.
    }
  }
}
