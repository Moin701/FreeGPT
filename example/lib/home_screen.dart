import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'package:free_gpt/free_gpt.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.service});

  /// Injectable for tests or for sharing one service across screens.
  final FreeGpt? service;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final TextEditingController _promptController = TextEditingController();
  late FreeGpt _service;
  late bool _ownsService;

  bool _isProcessing = false;
  bool _isReady = false;
  String? _promptAnswer;
  FreeGptException? _error;

  @override
  void initState() {
    super.initState();
    _ownsService = widget.service == null;
    _service = widget.service ?? FreeGpt();
    _openChatGpt();
  }

  @override
  void dispose() {
    _promptController.dispose();
    if (_ownsService) _service.dispose();
    super.dispose();
  }

  /// Loads chatgpt.com in the hidden WebView.
  Future<void> _openChatGpt() async {
    try {
      final status = await _service.getStarted();
      if (!mounted) return;
      setState(() => _isReady = status == 'online');
    } on FreeGptException catch (error) {
      if (!mounted) return;
      setState(() => _error = error);
    } catch (error) {
      if (!mounted) return;
      setState(
        () => _error = FreeGptException(
          FreeGptErrorKind.webViewFailure,
          'The background WebView could not be started.',
          details: '$error',
          cause: error,
        ),
      );
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// Sends exactly what's in the prompt box to ChatGPT and shows the answer.
  Future<void> _sendPrompt() async {
    final prompt = _promptController.text.trim();
    if (prompt.isEmpty || _isProcessing) return;

    FocusScope.of(context).unfocus();
    setState(() {
      _isProcessing = true;
      _error = null;
      _promptAnswer = null;
    });
    try {
      final answer = await _service.ask(
        prompt,
        onPartial: (partial) {
          if (!mounted) return;
          setState(() => _promptAnswer = partial);
        },
      );
      if (!mounted) return;
      setState(() => _promptAnswer = answer);
    } on FreeGptException catch (error) {
      if (!mounted) return;
      setState(() => _error = error);
    } catch (error) {
      if (!mounted) return;
      setState(
        () => _error = FreeGptException(
          FreeGptErrorKind.unknown,
          'Sending the prompt failed.',
          details: '$error',
          cause: error,
        ),
      );
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  /// Stops the in-flight answer and keeps whatever partial text arrived.
  Future<void> _stopGeneration() async {
    final partial = await _service.stop();
    if (!mounted) return;
    setState(() {
      _isProcessing = false;
      if (partial.isNotEmpty) _promptAnswer = partial;
    });
    _showMessage('Generation stopped');
  }

  /// Clears cookies/cache/storage and reloads a brand-new anonymous page.
  Future<void> _refresh() async {
    if (_isProcessing) return;
    setState(() {
      _isProcessing = true;
      _isReady = false;
      _error = null;
      _promptAnswer = null;
    });
    try {
      await _service.refresh();
      final status = await _service.status();
      if (!mounted) return;
      setState(() => _isReady = status == 'online');
      _showMessage('Session refreshed — fresh ChatGPT page ($status)');
    } on FreeGptException catch (error) {
      if (!mounted) return;
      setState(() => _error = error);
    } catch (error) {
      if (!mounted) return;
      setState(
        () => _error = FreeGptException(
          FreeGptErrorKind.webViewFailure,
          'Could not refresh the session.',
          details: '$error',
          cause: error,
        ),
      );
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('ChatGPT (logged out)'),
        centerTitle: false,
        actions: [
          IconButton(
            tooltip: 'Refresh session (clear cache & cookies)',
            onPressed: _isProcessing ? null : _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Stack(
        clipBehavior: Clip.none,
        children: [
          SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
                  children: [
                    _statusCard(theme),
                    const SizedBox(height: 16),
                    _promptCard(theme),
                    if (_isProcessing) ...[
                      const SizedBox(height: 16),
                      const _ProcessingCard(),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 16),
                      _ErrorCard(
                        error: _error!,
                        onRetry: _isProcessing ? null : _refresh,
                      ),
                    ],
                    if (_promptAnswer != null) ...[
                      const SizedBox(height: 16),
                      _AnswerCard(answer: _promptAnswer!),
                    ],
                  ],
                ),
              ),
            ),
          ),
          _hiddenWebView(),
        ],
      ),
    );
  }

  /// Keeps the ChatGPT WebView alive but entirely off-screen (desktop-sized).
  Widget _hiddenWebView() {
    return Positioned(
      left: -2000,
      top: 0,
      width: 1280,
      height: 900,
      child: WebViewWidget(controller: _service.controller),
    );
  }

  Widget _statusCard(ThemeData theme) {
    final (icon, text) = _isProcessing
        ? (Icons.sync, 'Working… talking to ChatGPT.')
        : _isReady
        ? (Icons.check_circle_outline, 'ChatGPT ready (logged out)')
        : (Icons.hourglass_top, 'Opening ChatGPT in the background…');

    return Row(
      children: [
        Icon(icon, size: 18, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _promptCard(ThemeData theme) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Ask ChatGPT (text)', style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              'Type or paste a prompt (e.g. an image link to read). '
              'It is sent exactly as written.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _promptController,
              enabled: !_isProcessing,
              minLines: 4,
              maxLines: 10,
              textInputAction: TextInputAction.newline,
              decoration: const InputDecoration(
                hintText: 'Type your prompt here…',
                border: OutlineInputBorder(),
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: (_isReady && !_isProcessing)
                        ? _sendPrompt
                        : null,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    icon: _isProcessing
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.send_outlined),
                    label: Text(
                      _isProcessing ? 'Sending…' : 'Send prompt to ChatGPT',
                    ),
                  ),
                ),
                if (_isProcessing) ...[
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _stopGeneration,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      backgroundColor: Theme.of(context).colorScheme.error,
                      foregroundColor: Theme.of(context).colorScheme.onError,
                    ),
                    icon: const Icon(Icons.stop, size: 20),
                    label: const Text('Stop'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AnswerCard extends StatelessWidget {
  const _AnswerCard({required this.answer});

  final String answer;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'ChatGPT answer',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                TextButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: answer));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context)
                      ..hideCurrentSnackBar()
                      ..showSnackBar(
                        const SnackBar(content: Text('Answer copied')),
                      );
                  },
                  icon: const Icon(Icons.copy_all_outlined, size: 18),
                  label: const Text('Copy'),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Container(
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 460),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: SingleChildScrollView(
                child: MarkdownBody(
                  data: answer,
                  selectable: true,
                  styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
                    p: theme.textTheme.bodyMedium,
                    tableBorder: TableBorder.all(
                      color: theme.colorScheme.outlineVariant,
                    ),
                    tableCellsPadding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProcessingCard extends StatelessWidget {
  const _ProcessingCard();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const LinearProgressIndicator(),
            const SizedBox(height: 12),
            Text(
              'Sending the prompt and waiting for ChatGPT…',
              style: theme.textTheme.bodyMedium,
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorCard extends StatelessWidget {
  const _ErrorCard({required this.error, this.onRetry});

  final FreeGptException error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final details = error.details;
    return Card(
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.error_outline,
              color: theme.colorScheme.onErrorContainer,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    error.message,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: theme.colorScheme.onErrorContainer,
                    ),
                  ),
                  if (details != null && details.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    SelectableText(
                      details,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onErrorContainer,
                      ),
                    ),
                  ],
                  if (onRetry != null) ...[
                    const SizedBox(height: 8),
                    TextButton.icon(
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh, size: 18),
                      label: const Text('Refresh & try again'),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
