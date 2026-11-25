/// High level classification of everything that can go wrong while talking to
/// the logged-out ChatGPT web app. Switch on this to show a useful message.
enum FreeGptErrorKind {
  webViewFailure,
  chatGptUnavailable,
  loginRequired,
  accessRestricted,
  generationTimeout,
  emptyResponse,
  requestInProgress,
  // Reserved for the optional image-upload path.
  imageReadFailure,
  imageTooLarge,
  imageUploadFailure,
  invalidJson,
  unknown,
}

/// Error type surfaced by [FreeGpt].
class FreeGptException implements Exception {
  const FreeGptException(
    this.kind,
    this.message, {
    this.details,
    this.cause,
  });

  final FreeGptErrorKind kind;
  final String message;

  /// Extra, non-sensitive context (page state, HTTP status, ...).
  final String? details;

  final Object? cause;

  /// Whether the failure is worth retrying without changing anything.
  bool get isRetryable => switch (kind) {
    FreeGptErrorKind.webViewFailure ||
    FreeGptErrorKind.chatGptUnavailable ||
    FreeGptErrorKind.generationTimeout ||
    FreeGptErrorKind.emptyResponse => true,
    _ => false,
  };

  @override
  String toString() => 'FreeGptException(${kind.name}): $message';
}
