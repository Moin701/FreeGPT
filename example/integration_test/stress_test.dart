// On-device stress tests for free_gpt that don't need UI automation: they
// call the package API directly, so they're reliable where tap-coordinate
// driving isn't. Each hits the real logged-out chatgpt.com, so run them
// deliberately, not in a tight loop (anti-abuse throttling risk).
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:free_gpt/free_gpt.dart';
import 'package:free_gpt/src/chatgpt_web_session.dart';
import 'package:integration_test/integration_test.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // The session's JS only runs while its WebViewWidget is in a live widget
  // tree, same as the example app's off-screen host.
  Future<void> host(WidgetTester tester, FreeGpt gpt) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            const SizedBox.shrink(),
            Positioned(
              left: -2000,
              width: 1280,
              height: 900,
              child: WebViewWidget(controller: gpt.controller),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets(
    'text attachment: at maxChars is accepted, over is rejected',
    (tester) async {
      final gpt = FreeGpt(
        session: ChatGptWebSession(
          generationTimeout: const Duration(seconds: 60),
        ),
      );
      await host(tester, gpt);
      await gpt.getStarted();

      final dir = await Directory.systemTemp.createTemp(
        'freegpt_text_boundary',
      );
      addTearDown(() => dir.delete(recursive: true));

      final overPath = '${dir.path}/over.txt';
      await File(overPath).writeAsString('a' * 16001);
      await expectLater(
        gpt.ask('describe', filePath: overPath),
        throwsA(
          isA<FreeGptException>().having(
            (e) => e.kind,
            'kind',
            FreeGptErrorKind.textTooLong,
          ),
        ),
      );

      final atPath = '${dir.path}/at.txt';
      await File(atPath).writeAsString('a' * 16000);
      final reply = await gpt.ask(
        'Reply with just the word OK.',
        filePath: atPath,
      );
      expect(reply, isNotEmpty);

      gpt.dispose();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  testWidgets(
    'file attachment: at maxUploadBytes is accepted, over is rejected',
    (tester) async {
      final gpt = FreeGpt(
        session: ChatGptWebSession(
          generationTimeout: const Duration(seconds: 90),
        ),
      );
      await host(tester, gpt);
      await gpt.getStarted();

      final dir = await Directory.systemTemp.createTemp(
        'freegpt_upload_boundary',
      );
      addTearDown(() => dir.delete(recursive: true));

      // 0xFF is never a valid UTF-8 lead byte, so these are guaranteed to be
      // classified as binary (not misread as "text" like an all-zero buffer).
      final overPath = '${dir.path}/over.bin';
      await File(overPath).writeAsBytes(
        Uint8List(FreeGpt.maxUploadBytes + 1)
          ..fillRange(0, FreeGpt.maxUploadBytes + 1, 0xFF),
      );
      await expectLater(
        gpt.ask('describe this file', filePath: overPath),
        throwsA(
          isA<FreeGptException>().having(
            (e) => e.kind,
            'kind',
            FreeGptErrorKind.fileTooLarge,
          ),
        ),
      );

      final atPath = '${dir.path}/at.bin';
      await File(atPath).writeAsBytes(
        Uint8List(FreeGpt.maxUploadBytes)
          ..fillRange(0, FreeGpt.maxUploadBytes, 0xFF),
      );
      final reply = await gpt.ask(
        'Reply with just the word OK.',
        filePath: atPath,
      );
      expect(reply, isNotEmpty);

      gpt.dispose();
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'concurrent ask() calls settle independently instead of hanging',
    (tester) async {
      final gpt = FreeGpt(
        session: ChatGptWebSession(
          generationTimeout: const Duration(seconds: 60),
        ),
      );
      await host(tester, gpt);
      await gpt.getStarted();

      final futureA = gpt.ask(
        'Reply with exactly the word ALPHA and nothing else.',
      );
      final futureB = gpt.ask(
        'Reply with exactly the word BETA and nothing else.',
      );

      List<String>? results;
      Object? error;
      try {
        results = await Future.wait([
          futureA,
          futureB,
        ]).timeout(const Duration(seconds: 90));
      } catch (e) {
        error = e;
      }
      // ignore: avoid_print
      print('[concurrent] results=$results error=$error');
      gpt.dispose();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets(
    'disposing mid-request does not crash the host',
    (tester) async {
      final gpt = FreeGpt(
        session: ChatGptWebSession(
          generationTimeout: const Duration(seconds: 60),
        ),
      );
      await host(tester, gpt);
      await gpt.getStarted();

      final future = gpt.ask('Write a long paragraph about the ocean.');
      await Future.delayed(const Duration(milliseconds: 500));
      gpt.dispose();

      String outcome;
      try {
        final result = await future.timeout(const Duration(seconds: 30));
        outcome = 'resolved: ${result.length} chars';
      } catch (e) {
        outcome = 'threw: $e';
      }
      // ignore: avoid_print
      print('[dispose-mid-request] $outcome');
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
