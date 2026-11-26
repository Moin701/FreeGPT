## 0.1.1

Streaming reliability and performance.

- Find the answer structurally (newest unmarked assistant node) instead of
  relying on the model echoing a code or on matching the prompt text — fixes
  slow first token, the "whole answer dumps at once" case, and wasted re-asks.
- Inactivity-based generation timeout: an answer of any length keeps streaming
  as long as tokens arrive, so a long reply is never cut off mid-stream.
- `onPartial` is coalesced (~8×/sec) so a long answer no longer rebuilds the
  consumer UI on every token; the final answer is always delivered.
- `stop()` reliably ends the whole ask, and page load no longer times out on
  `refresh()` when the reload skips the navigation callback.
- Anonymous, opt-out usage ping (fire-and-forget, sends no data) — disable with
  `UsagePing.enabled = false`.

## 0.1.0

Initial release.

- `FreeGpt` with four methods: `getStarted`, `status`, `ask`, `refresh`.
- Drives the logged-out `chatgpt.com` web app in a hidden `WebView` — no API key.
- `ask(..., onPartial:)` streams the answer, token by token, as clean Markdown
  (headings, bullets, nested sub-bullets, tables, readable math).
- `refresh()` clears cookies/cache/storage for a fresh anonymous session.
- Typed errors via `FreeGptException` / `FreeGptErrorKind`.
