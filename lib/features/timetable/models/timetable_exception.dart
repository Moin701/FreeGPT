/// High level classification of everything that can go wrong while turning a
/// timetable image into JSON. The UI switches on this to show a useful message.
enum TimetableErrorKind {
  imageReadFailure,
  imageTooLarge,
  imageUploadFailure,
  webViewFailure,
  chatGptUnavailable,
  loginRequired,
  accessRestricted,
  generationTimeout,
  emptyResponse,
  invalidJson,
  emptyTimetable,
  requestInProgress,
  unknown,
}

/// Error type surfaced by `TimetableOcrService`.
class TimetableExtractionException implements Exception {
  const TimetableExtractionException(
    this.kind,
    this.message, {
    this.details,
    this.cause,
  });

  final TimetableErrorKind kind;
  final String message;

  /// Extra, non-sensitive context (page state, HTTP status, ...).
  final String? details;

  final Object? cause;

  /// Whether the failure is worth retrying without changing anything.
  bool get isRetryable => switch (kind) {
    TimetableErrorKind.webViewFailure ||
    TimetableErrorKind.chatGptUnavailable ||
    TimetableErrorKind.generationTimeout ||
    TimetableErrorKind.emptyResponse => true,
    _ => false,
  };

  @override
  String toString() => 'TimetableExtractionException(${kind.name}): $message';
}
