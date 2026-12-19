import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// Lightweight metadata for a stored conversation — enough to render the
/// sidebar list without loading any message bodies.
class SessionMeta {
  const SessionMeta({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.messageCount,
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;
  final int messageCount;

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'messageCount': messageCount,
  };
}

/// One stored message in a conversation.
class StoredMessage {
  const StoredMessage({
    required this.role,
    required this.text,
    required this.at,
  });

  /// `'user'` or `'assistant'`.
  final String role;
  final String text;
  final DateTime at;

  Map<String, dynamic> toJson() => {
    'role': role,
    'text': text,
    'at': at.toIso8601String(),
  };
}

/// A full stored conversation (metadata + messages), ready to view or export.
class Conversation {
  const Conversation({required this.meta, required this.messages});

  final SessionMeta meta;
  final List<StoredMessage> messages;

  Map<String, dynamic> toJson() => {
    'session': meta.toJson(),
    'messages': messages.map((m) => m.toJson()).toList(),
  };
}

/// On-device conversation history — stored **only on the user's device**
/// (SQLite), never uploaded. Listing and fetching are index-backed so they stay
/// fast and low-memory; messages are appended one row at a time.
///
/// Each conversation is a *session* with a unique id, created on its first
/// message and titled from that first prompt. History is read-only: you can
/// list, fetch and delete, but not resume a past session.
class ConversationStore {
  ConversationStore._(this._db);

  final Database _db;

  /// Opens (creating on first run) the on-device history database.
  static Future<ConversationStore> open() async {
    final dir = await getDatabasesPath();
    final db = await openDatabase(
      p.join(dir, 'free_gpt_history.db'),
      version: 1,
      onCreate: (db, _) async {
        await db.execute(
          'CREATE TABLE sessions('
          'id TEXT PRIMARY KEY, title TEXT NOT NULL, '
          'created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE messages('
          'id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, '
          'role TEXT NOT NULL, text TEXT NOT NULL, at INTEGER NOT NULL)',
        );
        // Indexes: fast per-session fetch, and fast newest-first listing.
        await db.execute(
          'CREATE INDEX idx_msg_session ON messages(session_id, at)',
        );
        await db.execute(
          'CREATE INDEX idx_sessions_updated ON sessions(updated_at)',
        );
      },
    );
    return ConversationStore._(db);
  }

  /// Starts a new session, titled from [firstPrompt], and returns its unique id.
  /// Call this once, on the first message of a conversation.
  Future<String> startSession(String firstPrompt) async {
    final id = _newId();
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.insert('sessions', {
      'id': id,
      'title': _titleFrom(firstPrompt),
      'created_at': now,
      'updated_at': now,
    });
    return id;
  }

  /// Appends a [role] (`'user'`/`'assistant'`) message to [sessionId].
  Future<void> addMessage(
    String sessionId, {
    required String role,
    required String text,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.insert('messages', {
      'session_id': sessionId,
      'role': role,
      'text': text,
      'at': now,
    });
    await _db.update(
      'sessions',
      {'updated_at': now},
      where: 'id = ?',
      whereArgs: [sessionId],
    );
  }

  /// Every session, newest first — metadata only, so it returns immediately.
  Future<List<SessionMeta>> listSessions() async {
    final rows = await _db.rawQuery(
      'SELECT s.id, s.title, s.created_at, s.updated_at, '
      '(SELECT COUNT(*) FROM messages m WHERE m.session_id = s.id) AS cnt '
      'FROM sessions s ORDER BY s.updated_at DESC',
    );
    return rows.map(_meta).toList();
  }

  /// The full conversation for [sessionId] (metadata + ordered messages), or
  /// null if no such session exists. `Conversation.toJson()` gives the whole
  /// chat as JSON.
  Future<Conversation?> getConversation(String sessionId) async {
    final s = await _db.query(
      'sessions',
      where: 'id = ?',
      whereArgs: [sessionId],
      limit: 1,
    );
    if (s.isEmpty) return null;
    final msgs = await _db.query(
      'messages',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'at ASC',
    );
    return Conversation(
      meta: _meta({...s.first, 'cnt': msgs.length}),
      messages: msgs
          .map(
            (m) => StoredMessage(
              role: m['role'] as String,
              text: m['text'] as String,
              at: DateTime.fromMillisecondsSinceEpoch(m['at'] as int),
            ),
          )
          .toList(),
    );
  }

  /// Deletes a session and all its messages.
  Future<void> deleteSession(String sessionId) async {
    await _db.delete(
      'messages',
      where: 'session_id = ?',
      whereArgs: [sessionId],
    );
    await _db.delete('sessions', where: 'id = ?', whereArgs: [sessionId]);
  }

  /// Closes the database.
  Future<void> close() => _db.close();

  static SessionMeta _meta(Map<String, Object?> r) => SessionMeta(
    id: r['id'] as String,
    title: r['title'] as String,
    createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
    updatedAt: DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
    messageCount: (r['cnt'] as int?) ?? 0,
  );

  /// Unique id: time-ordered prefix + random suffix (sortable, collision-safe).
  static String _newId() {
    final r = Random();
    final rand = List.generate(
      8,
      (_) => r.nextInt(16).toRadixString(16),
    ).join();
    return '${DateTime.now().millisecondsSinceEpoch.toRadixString(16)}$rand';
  }

  /// Title from the first prompt: its first non-empty line, trimmed to 48 chars.
  static String _titleFrom(String prompt) {
    final line = prompt
        .trim()
        .split('\n')
        .map((l) => l.trim())
        .firstWhere((l) => l.isNotEmpty, orElse: () => '');
    if (line.isEmpty) return 'New conversation';
    return line.length > 48 ? '${line.substring(0, 48).trim()}…' : line;
  }
}
