import 'package:flutter/material.dart';
import 'package:free_gpt/free_gpt.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() => runApp(const MaterialApp(home: ChatPage()));

class _Msg {
  final String text;
  final bool mine;
  _Msg(this.text, this.mine);
}

class ChatPage extends StatefulWidget {
  const ChatPage({super.key});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _gpt = FreeGpt();
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _msgs = <_Msg>[];
  bool _busy = false;
  bool _stick = true;
  String _state = '…';

  @override
  void initState() {
    super.initState();
    _getStarted();
  }

  Future<void> _getStarted() async {
    final s = await _gpt.getStarted();
    setState(() => _state = s);
  }

  Future<void> _status() async {
    final s = await _gpt.status();
    setState(() => _state = s);
    _snack('status: $s   isReady=${_gpt.isReady}');
  }

  Future<void> _refresh() async {
    await _gpt.refresh();
    setState(() {
      _msgs.clear();
      _state = 'refreshed';
    });
    _snack('conversation reset');
  }

  Future<void> _send() async {
    final q = _input.text.trim();
    if (q.isEmpty || _busy) return;
    _input.clear();
    setState(() {
      _msgs.add(_Msg(q, true));
      _msgs.add(_Msg('…', false));
      _busy = true;
      _stick = true;
    });
    _scrollToBottom();
    final replyIdx = _msgs.length - 1;
    try {
      final reply = await _gpt.ask(
        q,
        onPartial: (soFar) {
          setState(() => _msgs[replyIdx] = _Msg(soFar, false));
          _scrollToBottom();
        },
      );
      setState(() => _msgs[replyIdx] = _Msg(reply, false));
    } catch (e) {
      setState(() => _msgs[replyIdx] = _Msg('Error: $e', false));
    } finally {
      setState(() => _busy = false);
    }
  }

  Future<void> _stop() async {
    final partial = await _gpt.stop();
    if (!mounted) return;
    setState(() => _busy = false);
    if (partial.isNotEmpty) {
      _snack('Stopped');
    }
  }

  // Follow the stream only while the user is parked at the bottom. A per-token
  // animateTo fought manual scrolling and made long answers feel stuck, so this
  // uses a single post-frame jumpTo and backs off the moment the user scrolls up.
  void _scrollToBottom() {
    if (!_stick) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_stick && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  void _snack(String m) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(m), duration: const Duration(seconds: 2)));

  @override
  void dispose() {
    _gpt.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('free_gpt chat · $_state'),
        actions: [
          IconButton(
            icon: const Icon(Icons.wifi),
            tooltip: 'status()',
            onPressed: _status,
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'refresh()',
            onPressed: _refresh,
          ),
        ],
      ),
      body: Stack(
        children: [
          Column(
            children: [
              Expanded(
                child: NotificationListener<ScrollNotification>(
                  onNotification: (n) {
                    if (n is ScrollUpdateNotification && n.dragDetails != null) {
                      final p = _scroll.position;
                      _stick = p.maxScrollExtent - p.pixels < 80;
                    }
                    return false;
                  },
                  child: ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.all(8),
                    itemCount: _msgs.length,
                    itemBuilder: (_, i) => _Bubble(_msgs[i]),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(8),
                child: Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      onSubmitted: (_) => _send(),
                      decoration: const InputDecoration(
                        hintText: 'Ask something…',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  if (_busy)
                    IconButton(
                      icon: const Icon(Icons.stop_circle, color: Colors.red),
                      tooltip: 'Stop generation',
                      onPressed: _stop,
                    )
                  else
                    IconButton(
                      icon: const Icon(Icons.send),
                      onPressed: _send,
                    ),
                ]),
              ),
            ],
          ),
          Positioned(
            left: -2000,
            width: 1280,
            height: 900,
            child: WebViewWidget(controller: _gpt.controller),
          ),
        ],
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  final _Msg m;
  const _Bubble(this.m);
  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: m.mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.all(12),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
        decoration: BoxDecoration(
          color: m.mine ? Colors.blue.shade100 : Colors.grey.shade200,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(m.text),
      ),
    );
  }
}
