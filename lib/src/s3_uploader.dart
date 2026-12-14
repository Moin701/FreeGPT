import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'free_gpt_exception.dart';

/// Uploads a file to S3 through the Worker's `/presign` endpoint and returns a
/// short-lived (2-hour) URL that ChatGPT can fetch and read.
///
/// The Worker holds the AWS keys and hands back a one-time signed upload link
/// plus the read link — no AWS credentials ever live in the app. Uses
/// `dart:io` [HttpClient] directly (same as the usage ping), so there is no
/// extra networking dependency.
class S3Uploader {
  S3Uploader._();

  static final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);

  /// Uploads [bytes] (a file of type [contentType], extension [ext]) via the
  /// presign [endpoint] and returns the 2-hour read URL to hand ChatGPT.
  /// Throws [FreeGptException] with [FreeGptErrorKind.uploadFailure] on any
  /// network/HTTP error.
  static Future<String> upload({
    required Uint8List bytes,
    required String ext,
    required String contentType,
    required String endpoint,
  }) async {
    try {
      // 1) Ask the Worker for signed links.
      final presignUri = Uri.parse(
        '$endpoint/presign?ext=${Uri.encodeQueryComponent(ext)}'
        '&ct=${Uri.encodeQueryComponent(contentType)}',
      );
      final preReq = await _client.getUrl(presignUri);
      final preResp =
          await preReq.close().timeout(const Duration(seconds: 15));
      final preBody = await preResp.transform(utf8.decoder).join();
      if (preResp.statusCode != 200) {
        throw FreeGptException(
          FreeGptErrorKind.uploadFailure,
          'Could not get an upload link.',
          details: 'presign ${preResp.statusCode}',
        );
      }
      final data = jsonDecode(preBody) as Map<String, dynamic>;
      final putUrl = data['putUrl'] as String;
      final fileUrl = data['fileUrl'] as String;

      // 2) PUT the bytes straight to S3 (does not touch the Worker).
      final putReq = await _client.putUrl(Uri.parse(putUrl));
      putReq.headers.set(HttpHeaders.contentTypeHeader, contentType);
      putReq.headers.contentLength = bytes.length;
      putReq.add(bytes);
      final putResp =
          await putReq.close().timeout(const Duration(seconds: 60));
      await putResp.drain<void>();
      if (putResp.statusCode < 200 || putResp.statusCode >= 300) {
        throw FreeGptException(
          FreeGptErrorKind.uploadFailure,
          'The file could not be uploaded.',
          details: 'PUT ${putResp.statusCode}',
        );
      }

      // 3) The 2-hour link ChatGPT will read.
      return fileUrl;
    } on FreeGptException {
      rethrow;
    } catch (e) {
      throw FreeGptException(
        FreeGptErrorKind.uploadFailure,
        'The file could not be uploaded.',
        cause: e,
      );
    }
  }
}
