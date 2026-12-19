import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:free_gpt/free_gpt.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: ChatPage()));
}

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

  // Attachments (any file type, any number). We only stash paths on pick; the
  // package routes them all on send.
  final List<({String path, String name})> _attachments = [];

  // Standing instructions prepended to every question (hard-capped at 1000).
  String _systemPrompt = '';

  // On-device conversation history. A session id is created on the first
  // message of each chat.
  ConversationStore? _store;
  String? _sessionId;

  @override
  void initState() {
    super.initState();
    _getStarted();
    ConversationStore.open().then((s) {
      if (mounted) setState(() => _store = s);
    });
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
      _sessionId = null; // next message starts a fresh session
      _state = 'refreshed';
    });
    _snack('new conversation');
  }

  Future<void> _editSystemPrompt() async {
    final ctrl = TextEditingController(text: _systemPrompt);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('System prompt'),
        content: TextField(
          controller: ctrl,
          maxLength: 1000,
          maxLines: 6,
          minLines: 3,
          decoration: const InputDecoration(
            hintText: 'Standing instructions sent before every question…',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (result != null) setState(() => _systemPrompt = result.trim());
  }

  // Attach any file → just remember it. Tap again to add more.
  Future<void> _pickFile() async {
    if (_busy) return;
    final file = await FilePicker.pickFile();
    final path = file?.path;
    if (path == null) return;
    setState(() => _attachments.add((path: path, name: file!.name)));
  }

  void _removeAttachment(int i) => setState(() => _attachments.removeAt(i));

  Future<void> _send() async {
    if (_busy) return;
    final q = _input.text.trim();
    final paths = _attachments.map((a) => a.path).toList();
    if (q.isEmpty && paths.isEmpty) return;

    final tag = _attachments.isEmpty
        ? ''
        : _attachments.length == 1
        ? '📎 ${_attachments.single.name}'
        : '📎 ${_attachments.length} files';
    final shown = [q, tag].where((s) => s.isNotEmpty).join('\n');
    _input.clear();
    setState(() {
      _msgs.add(_Msg(shown, true));
      _msgs.add(_Msg('💭 Thinking…', false));
      _busy = true;
      _stick = true;
      _attachments.clear();
    });
    _scrollToBottom();
    final replyIdx = _msgs.length - 1;

    // History: create the session on the first message, then record this turn.
    final store = _store;
    if (store != null) {
      _sessionId ??= await store.startSession(shown);
      await store.addMessage(_sessionId!, role: 'user', text: shown);
    }

    try {
      final reply = await _gpt.ask(
        q,
        systemPrompt: _systemPrompt.isEmpty ? null : _systemPrompt,
        filePaths: paths,
        onPartial: (soFar) {
          setState(() => _msgs[replyIdx] = _Msg(soFar, false));
          _scrollToBottom();
        },
      );
      setState(() => _msgs[replyIdx] = _Msg(reply, false));
      if (store != null && _sessionId != null) {
        await store.addMessage(_sessionId!, role: 'assistant', text: reply);
      }
    } on FreeGptException catch (e) {
      final msg = '⚠️ ${e.message}';
      setState(() => _msgs[replyIdx] = _Msg(msg, false));
      if (store != null && _sessionId != null) {
        await store.addMessage(_sessionId!, role: 'assistant', text: msg);
      }
    } catch (e) {
      setState(() => _msgs[replyIdx] = _Msg('⚠️ Error: $e', false));
    } finally {
      setState(() => _busy = false);
    }
  }

  Future<void> _openConversation(String id) async {
    final convo = await _store?.getConversation(id);
    if (!mounted || convo == null) return;
    Navigator.pop(context); // close the drawer
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ConversationViewPage(convo)),
    );
  }

  // The 3-line sidebar: "New chat" + every past conversation (title + count).
  Widget _buildDrawer() {
    return Drawer(
      child: SafeArea(
        child: Column(
          children: [
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('New chat'),
              onTap: () {
                Navigator.pop(context);
                _refresh();
              },
            ),
            const Divider(height: 1),
            Expanded(
              child: _store == null
                  ? const Center(child: CircularProgressIndicator())
                  : FutureBuilder<List<SessionMeta>>(
                      future: _store!.listSessions(),
                      builder: (ctx, snap) {
                        final sessions = snap.data ?? const <SessionMeta>[];
                        if (snap.connectionState == ConnectionState.done &&
                            sessions.isEmpty) {
                          return const Center(
                            child: Text('No past conversations'),
                          );
                        }
                        return ListView.builder(
                          itemCount: sessions.length,
                          itemBuilder: (_, i) {
                            final s = sessions[i];
                            return ListTile(
                              title: Text(
                                s.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text('${s.messageCount} messages'),
                              onTap: () => _openConversation(s.id),
                              trailing: IconButton(
                                icon: const Icon(
                                  Icons.delete_outline,
                                  size: 20,
                                ),
                                tooltip: 'Delete',
                                onPressed: () async {
                                  await _store!.deleteSession(s.id);
                                  setState(() {});
                                },
                              ),
                            );
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _stop() async {
    final partial = await _gpt.stop();
    if (!mounted) return;
    setState(() => _busy = false);
    if (partial.isNotEmpty) _snack('Stopped');
  }

  // Follow the stream only while the user is parked at the bottom.
  void _scrollToBottom() {
    if (!_stick) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_stick && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(m), duration: const Duration(seconds: 2)),
  );

  Widget _attachmentBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
      child: Wrap(
        spacing: 6,
        runSpacing: 2,
        children: [
          for (var i = 0; i < _attachments.length; i++)
            Chip(
              avatar: const Icon(Icons.attach_file, size: 16),
              label: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 160),
                child: Text(
                  _attachments[i].name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              onDeleted: () => _removeAttachment(i),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _gpt.dispose();
    _input.dispose();
    _scroll.dispose();
    _store?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final canAttach = !_busy;
    return Scaffold(
      drawer: _buildDrawer(),
      onDrawerChanged: (open) {
        if (open) setState(() {}); // refresh the session list on open
      },
      appBar: AppBar(
        title: Text('free_gpt chat · $_state'),
        actions: [
          IconButton(
            icon: Icon(
              _systemPrompt.isEmpty
                  ? Icons.psychology_outlined
                  : Icons.psychology,
            ),
            tooltip: 'System prompt',
            onPressed: _editSystemPrompt,
          ),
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
                    if (n is ScrollUpdateNotification &&
                        n.dragDetails != null) {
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
              if (_attachments.isNotEmpty) _attachmentBar(),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 8, 8),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.attach_file),
                      tooltip: 'Attach a file',
                      onPressed: canAttach ? _pickFile : null,
                    ),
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
                  ],
                ),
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

/// Read-only view of a saved conversation — history, not resumable.
class ConversationViewPage extends StatelessWidget {
  const ConversationViewPage(this.convo, {super.key});
  final Conversation convo;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          convo.meta.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.code),
            tooltip: 'View JSON',
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => AlertDialog(
                title: const Text('Conversation JSON'),
                content: SingleChildScrollView(
                  child: SelectableText(
                    const JsonEncoder.withIndent('  ').convert(convo.toJson()),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Close'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(8),
        children: [
          for (final m in convo.messages)
            _Bubble(_Msg(m.text, m.role == 'user')),
          const Padding(
            padding: EdgeInsets.all(16),
            child: Center(
              child: Text(
                'Saved conversation (read-only).',
                style: TextStyle(color: Colors.grey),
              ),
            ),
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
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.75,
        ),
        decoration: BoxDecoration(
          color: m.mine ? Colors.blue.shade100 : Colors.grey.shade200,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(m.text),
      ),
    );
  }
}
