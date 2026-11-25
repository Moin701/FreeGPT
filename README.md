# Timetable Extractor

Pick or photograph a timetable, press **Process Timetable**, and get validated
timetable JSON back.

The extraction runs against the logged-out `chatgpt.com` web interface inside a
WebView that is kept **off-screen and non-interactive**. No API key is used.

## How the workflow runs

1. `TimetableOcrService.initialize()` loads `https://chatgpt.com/` in the
   off-screen WebView while the user picks an image.
2. The page is inspected at runtime — no hard-coded DOM paths:
   - composer: `[contenteditable="true"]`, falling back to `textarea`
   - attachment input: `input[type="file"]`, or an attach button found by its
     accessible label/text
   - send control: `data-testid="send-button"` or an accessible "Send" label
   - answer: `[data-message-author-role="assistant"]`, falling back to the last
     `article`
3. The image is placed into the page's own file input as a `File` built from the
   bytes, then a `change` event is dispatched.
4. The prompt is typed into the composer with `execCommand('insertText')`,
   falling back to `innerText` + an `input` event.
5. Send is clicked, or Enter is dispatched if the button stays disabled.
6. The answer is polled every 800 ms; it is accepted once it stops changing
   (`!streaming` plus two stable samples) and contains JSON.
7. The JSON is parsed, validated entry by entry, and rendered with a copy button.

Login walls, CAPTCHA/bot challenges and page changes are reported as errors.
Nothing tries to solve, spoof or bypass them.

## Structure

```
lib/
  main.dart
  features/timetable/
    models/
      timetable_model.dart             # validation, null-preserving model
      timetable_exception.dart         # typed errors for the UI
    prompts/
      timetable_extraction_prompt.dart # extraction contract, kept separate
    services/
      chatgpt_web_session.dart         # WebView lifecycle + DOM automation
      timetable_ocr_service.dart       # reusable image -> JSON orchestration
    screens/timetable_upload_screen.dart
    widgets/timetable_json_view.dart
```

Service API:

```dart
final service = TimetableOcrService();
await service.initialize();
final Map<String, dynamic> json =
    await service.extractTimetableFromImage(File(path));
service.dispose();
```

The service serializes requests (a second call while one is running throws
`requestInProgress`), caps images at 12 MB, bounds page load (60 s) and
generation (180 s), and never returns a partially parsed timetable.

## Error kinds

`imageReadFailure`, `imageTooLarge`, `imageUploadFailure`, `webViewFailure`,
`chatGptUnavailable`, `loginRequired`, `accessRestricted`,
`generationTimeout`, `emptyResponse`, `invalidJson`, `emptyTimetable`,
`requestInProgress`, `unknown`.

## Run

```sh
flutter run -d <device-id>
```

Build:

```sh
flutter build apk --debug
```

## Known constraints of the ChatGPT web route

OpenAI documents that signed-out mobile web can attach a photo, but anonymous
sessions are rate limited, can be asked to log in after a message or two, and
`chatgpt.com` runs Cloudflare bot management plus a per-message sentinel token.
An unattended WebView may therefore receive a verification challenge. When that
happens the app shows `accessRestricted` / `loginRequired` and stops; it does
not attempt to defeat the check. If the site changes its DOM, the runtime
inspection falls back between the selectors above rather than assuming a fixed
layout.
