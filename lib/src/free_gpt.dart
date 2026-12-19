import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'package:flutter/foundation.dart' show compute;

import 'chatgpt_web_session.dart';
import 'free_gpt_exception.dart';
import 'image_grid.dart';
import 'office_extract.dart';
import 's3_uploader.dart';

/// Ask ChatGPT from Flutter with **no API key**.
///
/// [FreeGpt] drives the logged-out `chatgpt.com` web app inside a hidden
/// [WebView]. You host one invisible [WebViewWidget] (using [controller]) and
/// call four methods:
///
/// * [getStarted] – open the browser and warm it up; returns `'online'` /
///   `'offline'`.
/// * [status] – check it is still reachable at any time.
/// * [ask] – send a prompt (optionally with a file) and get the answer as clean
///   Markdown, streamed.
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
///   'Summarise this',
///   filePath: '/path/to/report.pdf',      // any file — see [ask]
///   onPartial: (soFar) => print(soFar),   // live, already-formatted Markdown
/// );
/// gpt.dispose();
/// ```
///
/// The WebView must be in the widget tree (even if off-screen) for the page's
/// JavaScript to run; see the `example/` app for a ready-made host.
class FreeGpt {
  /// Creates a session.
  ///
  /// [uploadEndpoint] is the base URL of the presign Worker used for the file
  /// path of [ask]; it defaults to the hosted endpoint, so attachments work out
  /// of the box. Point it at your own Worker to host uploads yourself. Pass
  /// [session] only for testing.
  FreeGpt({
    ChatGptWebSession? session,
    this.uploadEndpoint = defaultUploadEndpoint,
  }) : _session = session ?? ChatGptWebSession();

  /// The default hosted presign endpoint for file uploads.
  static const String defaultUploadEndpoint =
      'https://freegpt-usage.freegptt.workers.dev';

  /// Files larger than this are rejected before any upload (blocks e.g. videos).
  static const int maxUploadBytes = 20 * 1024 * 1024; // 20 MB

  /// Max embedded images pulled from one Office document — 3 grid sheets × 9.
  static const int maxOfficeImages = 27;

  /// Hard limit on [ask]'s `systemPrompt` length, in characters.
  static const int maxSystemPromptChars = 1000;

  final ChatGptWebSession _session;

  /// Base URL of the Worker that signs S3 upload links (see the constructor).
  final String uploadEndpoint;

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
  Future<String> status() async =>
      await _session.isOnline() ? 'online' : 'offline';

  /// Sends [prompt] to ChatGPT and returns the full answer as clean Markdown.
  /// [onPartial] streams that answer, already formatted, as it is generated.
  ///
  /// [systemPrompt] (optional) is prepended before the question as standing
  /// instructions. It has a **hard limit of [maxSystemPromptChars] (1000)
  /// characters**; a longer one throws [FreeGptErrorKind.textTooLong]. The
  /// message is assembled in order: system prompt → question → attachment URLs →
  /// extracted text.
  ///
  /// Pass [filePath] (one file) and/or [filePaths] (several) to attach files;
  /// they're prepared in parallel and merged into the prompt in order. Each is
  /// routed automatically:
  ///
  /// * **Text** (anything that decodes as UTF-8 — `.txt`, `.csv`, `.json`,
  ///   `.xml`, source code, …) is read on-device and merged into the prompt.
  ///   If it is longer than [maxChars] characters it is **rejected**
  ///   ([FreeGptErrorKind.textTooLong]) rather than silently truncated.
  /// * **Everything else** (PDF, images, Office documents, …) is uploaded to
  ///   storage and ChatGPT is given a short-lived URL to read it directly.
  ///   Images are compressed first. Files over [maxUploadBytes] are rejected
  ///   ([FreeGptErrorKind.fileTooLarge]).
  ///
  /// The browser **auto-initializes** on first use, so calling [getStarted]
  /// beforehand is optional.
  Future<String> ask(
    String prompt, {
    String? systemPrompt,
    String? filePath,
    List<String>? filePaths,
    int maxChars = 16000,
    void Function(String answer)? onPartial,
  }) async {
    if (systemPrompt != null && systemPrompt.length > maxSystemPromptChars) {
      throw FreeGptException(
        FreeGptErrorKind.textTooLong,
        'The system prompt exceeds the $maxSystemPromptChars-character limit '
        '(${systemPrompt.length}).',
      );
    }
    await _session.initialize();
    final paths = <String>[
      if (filePath != null && filePath.isNotEmpty) filePath,
      ...?filePaths,
    ].where((p) => p.trim().isNotEmpty).toList();

    // Prepare all attachments in parallel; Future.wait keeps their order.
    final prepared = await Future.wait(
      paths.map((p) => _prepareAttachment(p, maxChars)),
    );
    final urls = <String>[];
    final texts = <String>[];
    for (final a in prepared) {
      urls.addAll(a.urls);
      if (a.text.trim().isNotEmpty) texts.add(a.text.trim());
    }

    // Message order: system prompt → question → attachment URLs → extracted text.
    final parts = <String>[];
    if (systemPrompt != null && systemPrompt.trim().isNotEmpty) {
      parts.add(systemPrompt.trim());
    }
    if (prompt.trim().isNotEmpty) parts.add(prompt.trim());
    if (urls.isNotEmpty) {
      parts.add(
        'Attached files are at the URLs below. For any images, describe them in '
        'text only — do NOT re-display, embed, or reproduce the images in your '
        'reply.\n${urls.join('\n')}',
      );
    }
    if (texts.isNotEmpty) parts.add(texts.join('\n\n'));

    return _session.askText(parts.join('\n\n'), onPartial: onPartial);
  }

  /// Turns an attached file into the URLs and/or text to send. See [ask].
  Future<({List<String> urls, String text})> _prepareAttachment(
    String path,
    int maxChars,
  ) async {
    final file = File(path);
    final int size;
    try {
      size = await file.length();
    } catch (e) {
      throw FreeGptException(
        FreeGptErrorKind.fileReadFailure,
        'The file could not be read.',
        cause: e,
      );
    }
    if (size > maxUploadBytes) {
      throw const FreeGptException(
        FreeGptErrorKind.fileTooLarge,
        'The file is larger than the 20 MB limit.',
      );
    }

    Uint8List bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (e) {
      throw FreeGptException(
        FreeGptErrorKind.fileReadFailure,
        'The file could not be read.',
        cause: e,
      );
    }

    // Text? Decode strictly — real binaries have invalid UTF-8 and fall through.
    final asText = _tryDecodeUtf8(bytes);
    if (asText != null) {
      if (asText.length > maxChars) {
        throw FreeGptException(
          FreeGptErrorKind.textTooLong,
          'The text file is too long: ${asText.length} characters '
          '(limit $maxChars).',
        );
      }
      return (urls: const <String>[], text: asText);
    }

    // Binary. Office docs: extract text + embedded images locally, because
    // ChatGPT can't read .docx/.xlsx/.pptx from a URL. Images: compress then
    // upload. Everything else (PDF, …): upload as-is.
    final ext = _extOf(path);
    if (_isOfficeExt(ext)) {
      return _prepareOffice(bytes, ext, maxChars);
    }
    if (_isImageExt(ext)) {
      final url = await _uploadImageBytes(bytes, ext);
      return (urls: <String>[url], text: '');
    }
    final url = await S3Uploader.upload(
      bytes: bytes,
      ext: ext,
      contentType: _mimeFor(ext),
      endpoint: uploadEndpoint,
    );
    return (urls: <String>[url], text: '');
  }

  /// Office doc → its extracted text (capped at [maxChars]) and its embedded
  /// images, montaged into ≤3 grid sheets and uploaded **in parallel**. Returns
  /// the sheet URLs and the text; [ask] orders them into the final message.
  Future<({List<String> urls, String text})> _prepareOffice(
    Uint8List bytes,
    String ext,
    int maxChars,
  ) async {
    final OfficeContent content;
    try {
      content = OfficeExtract.extract(bytes, ext);
    } catch (e) {
      throw FreeGptException(
        FreeGptErrorKind.fileReadFailure,
        'The document could not be read.',
        cause: e,
      );
    }
    // Combine the embedded images into up to 3 grid sheets (off the UI thread
    // via compute), then upload the sheets in parallel. ChatGPT's logged-out
    // app stalls rendering many separate images, so a few grids keep it reliable.
    final raw = content.images
        .take(maxOfficeImages)
        .map((i) => i.bytes)
        .toList();
    final sheets = raw.isEmpty
        ? const <Uint8List>[]
        : await compute(buildMontageSheets, raw);
    final urls = await Future.wait(
      sheets.map(
        (s) => S3Uploader.upload(
          bytes: s,
          ext: 'jpg',
          contentType: 'image/jpeg',
          endpoint: uploadEndpoint,
        ),
      ),
    );

    var text = content.text;
    if (text.length > maxChars) text = text.substring(0, maxChars);

    // Tell the model the image URLs are grid sheets of numbered sub-images.
    if (urls.isNotEmpty) {
      final note = urls.length == 1
          ? 'The attached image is a grid sheet of up to 9 numbered images.'
          : 'The ${urls.length} attached images are grid sheets, each holding '
                'up to 9 numbered images.';
      text = [text, note].where((s) => s.trim().isNotEmpty).join('\n\n');
    }

    if (urls.isEmpty && text.trim().isEmpty) {
      throw const FreeGptException(
        FreeGptErrorKind.emptyResponse,
        'No text or images were found in the document.',
      );
    }
    return (urls: urls, text: text);
  }

  /// Uploads image [raw] (compressing to JPEG first; quality loss is fine) and
  /// returns its URL. Falls back to the original bytes if compression is
  /// unavailable.
  Future<String> _uploadImageBytes(Uint8List raw, String ext) async {
    var bytes = raw;
    var e = ext;
    var ct = _mimeFor(ext);
    final compressed = await _compressBytes(raw);
    if (compressed != null) {
      bytes = compressed;
      e = 'jpg';
      ct = 'image/jpeg';
    }
    if (bytes.length > maxUploadBytes) {
      throw const FreeGptException(
        FreeGptErrorKind.fileTooLarge,
        'An image is larger than the 20 MB limit even after compression.',
      );
    }
    return S3Uploader.upload(
      bytes: bytes,
      ext: e,
      contentType: ct,
      endpoint: uploadEndpoint,
    );
  }

  /// Strict UTF-8 decode; returns null if the bytes are not valid UTF-8 text.
  static String? _tryDecodeUtf8(Uint8List bytes) {
    try {
      return const Utf8Decoder(allowMalformed: false).convert(bytes);
    } catch (_) {
      return null;
    }
  }

  static String _extOf(String path) {
    final name = path.split(Platform.pathSeparator).last;
    final dot = name.lastIndexOf('.');
    return dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  }

  static bool _isImageExt(String ext) => const {
    'jpg',
    'jpeg',
    'png',
    'webp',
    'heic',
    'heif',
    'gif',
    'bmp',
  }.contains(ext);

  static bool _isOfficeExt(String ext) =>
      const {'docx', 'xlsx', 'pptx'}.contains(ext);

  static String _mimeFor(String ext) =>
      const {
        'pdf': 'application/pdf',
        'png': 'image/png',
        'jpg': 'image/jpeg',
        'jpeg': 'image/jpeg',
        'webp': 'image/webp',
        'gif': 'image/gif',
        'doc': 'application/msword',
        'docx':
            'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'xls': 'application/vnd.ms-excel',
        'xlsx':
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        'ppt': 'application/vnd.ms-powerpoint',
        'pptx':
            'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      }[ext] ??
      'application/octet-stream';

  /// Downscales + re-encodes image [bytes] to cut upload size. Returns null if
  /// compression is unavailable (caller falls back to the original bytes).
  static Future<Uint8List?> _compressBytes(Uint8List bytes) async {
    try {
      final out = await FlutterImageCompress.compressWithList(
        bytes,
        minWidth: 1920,
        minHeight: 1920,
        quality: 70,
        format: CompressFormat.jpeg,
      );
      return out.isEmpty ? null : out;
    } catch (_) {
      return null;
    }
  }

  /// Stops the answer currently being generated. Returns the partial Markdown
  /// received so far (empty string if nothing had arrived yet).
  Future<String> stop() => _session.stop();

  /// Refreshes everything: clears cookies, cache and storage, then reloads a
  /// brand-new anonymous ChatGPT page.
  Future<void> refresh() => _session.resetSession();

  /// Releases the WebView and its resources. Call when you are done.
  void dispose() => _session.dispose();
}
