import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:webview_flutter/webview_flutter.dart';

import '../models/timetable_exception.dart';
import '../models/timetable_model.dart';
import '../prompts/timetable_extraction_prompt.dart';
import 'chatgpt_web_session.dart';

/// Reusable image -> timetable JSON service.
///
/// ```dart
/// final service = TimetableOcrService();
/// await service.initialize();            // opens chatgpt.com off-screen
/// final json = await service.extractTimetableFromImage(file);
/// service.dispose();
/// ```
///
/// The WebView is headless and never inserted into the widget tree. The service
/// serializes requests, bounds every wait with a timeout, and never returns a
/// partially parsed timetable: either the whole response validates, or a
/// [TimetableExtractionException] is thrown.
class TimetableOcrService {
  TimetableOcrService({ChatGptWebSession? session})
    : _session = session ?? ChatGptWebSession();

  /// Images larger than this are rejected before being encoded for the page.
  static const int maxImageBytes = 12 * 1024 * 1024;

  final ChatGptWebSession _session;

  bool _inFlight = false;
  bool _disposed = false;

  bool get isBusy => _inFlight;

  bool get isReady => _session.isReady;

  /// Controller for the off-screen `WebViewWidget` hosted by the screen.
  WebViewController get controller => _session.controller;

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  /// Opens the hidden browser, loads ChatGPT and keeps it warm and standing by
  /// for questions. Returns the live status — `'online'` or `'offline'`.
  ///
  /// Optional: [ask] auto-initializes, so you only call this when you want to
  /// warm the browser up ahead of time (and check it came up online).
  ///
  /// ```dart
  /// final s = await service.getStarted();   // 'online'
  /// ```
  Future<String> getStarted() async {
    await _session.initialize();
    return status();
  }

  /// Current connection status of the warm browser: `'online'` or `'offline'`.
  /// Call it any time (e.g. minutes after [getStarted]) to check ChatGPT is
  /// still reachable.
  Future<String> status() async =>
      await _session.isOnline() ? 'online' : 'offline';

  /// Sends [prompt] to ChatGPT and returns the full answer as clean Markdown
  /// (headings, bullets, nested sub-bullets, tables — the same structure
  /// ChatGPT shows). [onPartial] streams that answer, already formatted, as it
  /// is generated.
  ///
  /// The browser **auto-initializes** on first use, so calling [getStarted]
  /// beforehand is optional.
  ///
  /// ```dart
  /// final answer = await service.ask(
  ///   'Explain CPU cache',
  ///   onPartial: (soFar) => print(soFar),
  /// );
  /// ```
  Future<String> ask(
    String prompt, {
    void Function(String answer)? onPartial,
  }) async {
    await _session.initialize();
    return _session.askText(prompt, onPartial: onPartial);
  }

  /// Refreshes everything: clears cookies, cache and storage, then reloads a
  /// brand-new anonymous ChatGPT page.
  Future<void> refresh() => _session.resetSession();

  /// Internal alias kept for the image workflow below.
  Future<void> initialize() => _session.initialize();

  /// Runs the full workflow and returns the validated timetable as a JSON map
  /// that matches the extraction contract.
  Future<Map<String, dynamic>> extractTimetableFromImage(File imageFile) async {
    final timetable = await extractTimetable(imageFile);
    return timetable.toJson();
  }

  /// Same workflow, returning the typed model instead of a raw map.
  Future<TimetableData> extractTimetable(File imageFile) async {
    if (_disposed) {
      throw const TimetableExtractionException(
        TimetableErrorKind.unknown,
        'This extraction service has already been disposed.',
      );
    }
    if (_inFlight) {
      throw const TimetableExtractionException(
        TimetableErrorKind.requestInProgress,
        'A timetable extraction is already running.',
        details: 'Wait for the current request to finish.',
      );
    }

    _inFlight = true;
    try {
      final image = await _readImage(imageFile);
      await initialize();
      final raw = await _session.askWithImage(
        prompt: timetableExtractionPrompt,
        imageBytes: image.bytes,
        mimeType: image.mimeType,
        imagePath: imageFile.path,
      );
      return _parse(raw);
    } finally {
      _inFlight = false;
    }
  }

  /// Releases the WebView and its resources.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _session.dispose();
  }

  Future<_ImagePayload> _readImage(File file) async {
    try {
      if (!await file.exists()) {
        throw const TimetableExtractionException(
          TimetableErrorKind.imageReadFailure,
          'The selected image no longer exists.',
          details: 'Pick the timetable image again.',
        );
      }
      final length = await file.length();
      if (length == 0) {
        throw const TimetableExtractionException(
          TimetableErrorKind.imageReadFailure,
          'The selected image is empty.',
        );
      }
      if (length > maxImageBytes) {
        throw TimetableExtractionException(
          TimetableErrorKind.imageTooLarge,
          'The selected image is too large.',
          details:
              'Images must be smaller than '
              '${(maxImageBytes / (1024 * 1024)).toStringAsFixed(0)} MB.',
        );
      }
      final bytes = await file.readAsBytes();
      return _ImagePayload(bytes: bytes, mimeType: _mimeTypeFor(file.path));
    } on TimetableExtractionException {
      rethrow;
    } on FileSystemException catch (error) {
      throw TimetableExtractionException(
        TimetableErrorKind.imageReadFailure,
        'The selected image could not be read.',
        details: error.message,
        cause: error,
      );
    }
  }

  TimetableData _parse(String raw) {
    final candidate = _jsonCandidate(raw);
    Object? decoded;
    try {
      decoded = jsonDecode(candidate);
    } on FormatException catch (error) {
      throw TimetableExtractionException(
        TimetableErrorKind.invalidJson,
        'ChatGPT did not return valid JSON.',
        details: error.message,
        cause: error,
      );
    }

    if (decoded is! Map) {
      throw const TimetableExtractionException(
        TimetableErrorKind.invalidJson,
        'ChatGPT did not return a JSON object.',
      );
    }

    TimetableData timetable;
    try {
      timetable = TimetableData.fromJson(Map<String, dynamic>.from(decoded));
    } on FormatException catch (error) {
      throw TimetableExtractionException(
        TimetableErrorKind.invalidJson,
        'The extracted timetable has an unexpected structure.',
        details: error.message,
        cause: error,
      );
    }

    if (timetable.entries.isEmpty) {
      throw const TimetableExtractionException(
        TimetableErrorKind.emptyTimetable,
        'No timetable entries were found in this image.',
        details:
            'Try again with a sharper, better lit photo that shows the whole '
            'timetable.',
      );
    }

    return timetable;
  }

  /// Tolerates Markdown fences around the JSON but fails loudly when there is
  /// no JSON object at all.
  String _jsonCandidate(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const TimetableExtractionException(
        TimetableErrorKind.emptyResponse,
        'ChatGPT returned an empty response.',
      );
    }

    var candidate = trimmed;
    final fenced = RegExp(
      r'```(?:json)?\s*([\s\S]*?)```',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (fenced != null) {
      candidate = fenced.group(1)!.trim();
    }

    final start = candidate.indexOf('{');
    final end = candidate.lastIndexOf('}');
    if (start == -1 || end <= start) {
      throw TimetableExtractionException(
        TimetableErrorKind.invalidJson,
        'The ChatGPT response did not contain a JSON object.',
        details: candidate.length <= 300
            ? candidate
            : '${candidate.substring(0, 300)}…',
      );
    }
    return candidate.substring(start, end + 1);
  }

  String _mimeTypeFor(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.heic')) return 'image/heic';
    if (lower.endsWith('.gif')) return 'image/gif';
    return 'image/jpeg';
  }
}

class _ImagePayload {
  const _ImagePayload({required this.bytes, required this.mimeType});

  final Uint8List bytes;
  final String mimeType;
}
