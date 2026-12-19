// Backgrounding/resume stress test, orchestrated from the outside: an adb
// shell script watches stdout for the STRESS_BACKGROUND_NOW marker, sends
// HOME to background this app for a chosen duration, then relaunches it,
// all while this in-flight ask() is still awaited.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:free_gpt/free_gpt.dart';
import 'package:free_gpt/src/chatgpt_web_session.dart';
import 'package:integration_test/integration_test.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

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

  Future<void> run(WidgetTester tester, String marker) async {
    final gpt = FreeGpt(
      session: ChatGptWebSession(
        generationTimeout: const Duration(seconds: 90),
      ),
    );
    await host(tester, gpt);
    await gpt.getStarted();

    final future = gpt.ask(
      'Write a very detailed 2000 word essay covering the full history of '
      'ocean exploration, from ancient seafaring through modern deep-sea '
      'submersibles, with specific named examples in each era.',
    );
    await Future.delayed(const Duration(seconds: 8));
    // ignore: avoid_print
    print(marker);

    final sw = Stopwatch()..start();
    String outcome;
    try {
      final result = await future.timeout(const Duration(seconds: 150));
      outcome =
          'resolved: ${result.length} chars in ${sw.elapsedMilliseconds}ms';
    } catch (e) {
      outcome = 'threw: $e after ${sw.elapsedMilliseconds}ms';
    }
    // ignore: avoid_print
    print('[background-resume] $outcome');
    gpt.dispose();
  }

  testWidgets(
    'short background (~15s) mid-generation',
    (tester) async {
      await run(tester, 'STRESS_BACKGROUND_NOW_SHORT');
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  testWidgets(
    'long background (~90s + trim-memory) mid-generation',
    (tester) async {
      await run(tester, 'STRESS_BACKGROUND_NOW_LONG');
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
