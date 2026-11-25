## 0.1.0

Initial release.

- `FreeGpt` with four methods: `getStarted`, `status`, `ask`, `refresh`.
- Drives the logged-out `chatgpt.com` web app in a hidden `WebView` — no API key.
- `ask(..., onPartial:)` streams the answer, token by token, as clean Markdown
  (headings, bullets, nested sub-bullets, tables, readable math).
- `refresh()` clears cookies/cache/storage for a fresh anonymous session.
- Typed errors via `FreeGptException` / `FreeGptErrorKind`.
