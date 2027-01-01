import 'dart:convert';
import 'dart:math';

import 'hermes.dart';

// Activity stays in memory for the lifetime of the monitor. Never retain the
// raw transport payload. Only the expanded panel holds visible message text.
String _string(Object? value) => value is String ? value.trim() : '';

String _label(Object? value, [int limit = 160]) {
  final text = _string(value).replaceAll(RegExp(r'\s+'), ' ');
  if (ToolText._private.hasMatch(text) || ToolText._opaque.hasMatch(text)) {
    return 'Details hidden';
  }
  return text.length > limit ? '${text.substring(0, limit)}…' : text;
}

int? _number(Object? v) => v is num && v.isFinite ? v.toInt() : null;

String _process(Object? title) {
  final command = _target({'command': title});
  if (command.isEmpty || command == 'Background') return 'Background process';
  return 'Background process · $command';
}

class WorkItem {
  final String id, kind, profile, session, title, tool, model;
  final int? elapsed;
  final bool waiting;
  WorkItem(Json raw)
    : kind = _string(raw['kind']),
      profile = _string(raw['profile']).isEmpty
          ? 'default'
          : _string(raw['profile']),
      session = _string(raw['session_id']),
      id = digest(
        jsonEncode([
          raw['profile'],
          raw['kind'],
          raw['session_id'] ?? raw['session_key'],
          raw['work_id'] ?? raw['job_id'] ?? raw['pid'] ?? raw['title'],
        ]),
      ),
      title = raw['kind'] == 'process'
          ? _process(raw['title'])
          : _label(raw['title']),
      tool = _label(raw['current_tool'], 64),
      model = _label(raw['model'], 80),
      elapsed = _number(raw['elapsed_s']),
      waiting = raw['waiting_for_user'] == true;

  bool get hasSession =>
      session.isNotEmpty && session != '.' && session != '..';
  (String, String) get sessionKey => (profile, session);
  String path([String suffix = '']) =>
      '/api/sessions/${Uri.encodeComponent(session)}$suffix?profile=${Uri.encodeQueryComponent(profile)}';

  String get category => switch (kind) {
    'managed' => 'Worker',
    'session' => 'Session',
    'cron' => 'Scheduled job',
    'side_agent' => 'Side agent',
    'delegation' => 'Delegated task',
    'process' => 'Process',
    'api' => 'API',
    '' => 'Work',
    _ => kind.replaceAll('_', ' '),
  };

  static Future<List<WorkItem>> load(Hermes api) async {
    final response = await api.request('/api/hermes/update/active-work');
    final rows = response['active_work'];
    if (rows is! List ||
        rows.any((row) => row is! Json || row['kind'] is! String)) {
      throw const FormatException('Unknown work report');
    }
    return rows.cast<Json>().map(WorkItem.new).toList();
  }
}

class SessionReport {
  final String source, title, status, model;
  final DateTime? lastReport;
  final int? tools, calls;

  SessionReport(Json data)
    : source = _label(data['source'], 48),
      title = _label(data['title']),
      status = _label(data['last_activity_description']),
      model = _label(data['model'], 80),
      tools = _number(data['tool_call_count']),
      calls = _number(data['api_call_count']),
      lastReport = _timestamp(data['last_activity_at']);

  static DateTime? _timestamp(Object? value) {
    if (value is! num || !value.isFinite || value <= 0 || value > 1e11) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch((value * 1000).round());
  }

  static Future<SessionReport> load(Hermes api, WorkItem item) async {
    final row = await api.request(item.path());
    if (row['id'] != item.session || row['profile'] != item.profile) {
      throw const FormatException('Different session');
    }
    return SessionReport(row);
  }
}

// Only describe structured targets. Don't print shell arguments, request
// bodies, model text, or the gateway's free-form tool preview.
String _target(Object? args) {
  if (args is String && args.length < 16384) {
    try {
      args = jsonDecode(args);
    } on FormatException {
      return '';
    }
  }
  if (args is! Map) return '';
  final command = _string(args['command'] ?? args['cmd']);
  if (command.isNotEmpty) {
    final words = command.split(RegExp(r'\s+'));
    final bin = words.first.split('/').last;
    if (!RegExp(r'^[a-zA-Z][\w.+-]{0,30}$').hasMatch(bin)) return '';
    if (const {
          'git',
          'flutter',
          'dart',
          'npm',
          'cargo',
          'docker',
          'kubectl',
          'go',
        }.contains(bin) &&
        words.length > 1 &&
        RegExp(r'^[a-z][a-z-]{0,18}$').hasMatch(words[1])) {
      return _label('$bin ${words[1]}');
    }
    return _label(bin);
  }
  final url = Uri.tryParse(_string(args['url']));
  if (url != null && url.hasAuthority) return _label(url.host);
  final path = _string(args['path'] ?? args['file_path'] ?? args['filename']);
  if (path.isNotEmpty) return _label(path.split(RegExp(r'[/\\]')).last, 72);
  return _label(args['action'], 40);
}

// Hermes emits structured arguments and a string (often JSON) result. Only
// these two fields are eligible for the inspector. Never dump a message or
// event envelope. The text is local to the selected task.
class ToolText {
  final String text;
  final bool truncated;
  final String? _display;
  final String? command, parameters, excerpt;
  const ToolText(
    this.text, {
    this.truncated = false,
    this._display,
    this.command,
    this.parameters,
    this.excerpt,
  });
  String get display => _display ?? text;

  static const _mask = '[Sensitive value hidden]';
  static const _key =
      r'(?:authorization|(?:set[-_])?cookie|passw(?:or)?d|passphrase|secret|credentials?|'
      r'token|(?:api|private|access|client|session|secret)[_-]?key|session[_-]?id|'
      r'(?:access|refresh|id|auth|api|session)[_-]?token)';
  static final _privateKey = RegExp(_key + r'$', caseSensitive: false);
  static final _opaque = RegExp(
    r'''-----BEGIN [\w ]*PRIVATE KEY|(?:<|")/?(?:think|thinking|reasoning|analysis)[>"]''',
    caseSensitive: false,
  );
  static final _private = RegExp(
    '$_key'
    r'''["']?[ \t]*[:=]|--'''
    '$_key'
    r'(?:[ \t]+|$)|\bbearer(?:[ \t]+\S+|[ \t]*$)|'
    r'\b(?:sk-|gh[pousr]_|github[_-]pat[_-]|xox[baprs]-|AKIA)[a-z0-9_-]{10,}|'
    r'://[^/\s]{1,256}@|[?&](?:key|code|sig|signature|x-amz-signature|x-goog-signature)=|'
    r'\b(?:curl|wget)\b[^\n]{0,256}\s(?:-u|--user\b|-b\s)|'
    r'\b(?:mysql|mysqldump|mariadb)\b[^\n]{0,256}\s-p\S+|'
    r'\beyJ[\w-]{8,}\.[\w-]+\.[\w-]+',
    caseSensitive: false,
    multiLine: true,
  );

  static String _safe(String value) {
    if (_opaque.hasMatch(value)) return _mask;
    if (!_private.hasMatch(value)) return value;
    final lines = value.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (!_private.hasMatch(line)) continue;
      if (line.endsWith('\\') ||
          '"'.allMatches(line).length.isOdd ||
          "'".allMatches(line).length.isOdd ||
          _continuation.hasMatch(line)) {
        return _mask;
      }
      lines[i] = _mask;
    }
    return lines.join('\n');
  }

  static final _continuation = RegExp(
    r'''(?:[:=]\s*[|>]?\s*|\b[Bb][Ee][Aa][Rr][Ee][Rr]\s*|--[\w-]+\s*)$''',
  );

  static ToolText? parse(
    Object? raw, {
    bool clipped = false,
    int limit = 65536,
  }) {
    if (raw == null) return null;
    Object? value = raw;
    if (raw is String) {
      if (raw.length > limit * 2) {
        // A cut JSON document can contain half of a sensitive field.
        return const ToolText('[Oversized payload omitted]', truncated: true);
      }
      if (raw.trimLeft().startsWith('{')) {
        try {
          value = jsonDecode(raw);
        } on FormatException {
          /* plain output */
        }
      }
    }
    String render(Object? v) =>
        v is String ? v : const JsonEncoder.withIndent('  ').convert(v);
    String text;
    String? display;
    String? command, parameters, excerpt;
    if (value is Json) {
      clipped = clipped || value['truncated'] == true;
      final parts = <String>[];
      int? commandIndex;
      var length = 0;
      for (final entry in value.entries) {
        if (length >= limit) {
          clipped = true;
          break;
        }
        if (entry.key == 'truncated' && entry.value == true) continue;
        final name = entry.key;
        final body = _privateKey.hasMatch(name)
            ? _mask
            : _safe(render(entry.value));
        if (const {
              'output',
              'stdout',
              'stderr',
              'error',
              'text',
              'message',
            }.contains(name) &&
            entry.value is String &&
            body.trim().isNotEmpty) {
          excerpt ??= body;
        }
        if ((name == 'command' || name == 'cmd') &&
            entry.value is String &&
            commandIndex == null &&
            body.isNotEmpty &&
            body.length <= limit) {
          commandIndex = parts.length;
          command = body;
        }
        if (parts.isEmpty &&
            const {
              'command',
              'cmd',
              'output',
              'stdout',
              'path',
              'file_path',
            }.contains(name) &&
            body.length <= limit) {
          display = body.isEmpty ? '(empty)' : body;
        } else {
          display = null;
        }
        final part = body.contains('\n') ? '$name\n$body' : '$name  $body';
        parts.add(part);
        length += part.length;
      }
      text = parts.isEmpty ? '{}' : parts.join('\n');
      if (commandIndex != null && parts.length > 1 && text.length <= limit) {
        parts.removeAt(commandIndex);
        parameters = parts.join('\n');
      }
    } else {
      text = _safe(render(value));
      if (value is String) excerpt = text;
    }
    if (text.length > limit) {
      text = text.substring(0, limit);
      clipped = true;
      command = null;
      display = null;
    }
    return ToolText(
      text.isEmpty ? '(empty)' : text,
      truncated: clipped,
      display: display,
      command: command,
      parameters: parameters,
      excerpt: excerpt == null || excerpt.length > limit ? null : excerpt,
    );
  }
}

// Only these tools carry human-facing task updates. In particular a generic
// request body or a write_file payload is never a chat message.
String _taskNote(String name, Object? args) {
  final match = RegExp(
    r'(?:^|[_.:/])kanban_(comment|complete|request_review|request_changes|block|heartbeat)$',
  ).firstMatch(name);
  if (match == null) return '';
  if (args is String && args.length <= 65536) {
    try {
      args = jsonDecode(args);
    } on FormatException {
      return '';
    }
  }
  if (args is! Json) return '';
  final fields = switch (match[1]) {
    'comment' => const ['body'],
    'complete' => const ['summary', 'result'],
    'request_review' => const ['summary'],
    'heartbeat' => const ['note'],
    _ => const ['reason'],
  };
  return fields
      .map((key) => _replyText(_string((args as Json)[key])))
      .where((v) => v.isNotEmpty && v != ToolText._mask && v.length <= 8192)
      .toSet()
      .join('\n\n');
}

enum WorkStepState { started, completed, failed, recorded, update }

class WorkStep {
  final String name, target, key, note;
  final WorkStepState state;
  final num? duration;
  final ToolText? input, output;
  final int? resultId;
  // Anonymous events need a stable identity while a tool is expanded.
  final int? sequence;
  const WorkStep(
    this.name,
    this.state, {
    this.target = '',
    this.note = '',
    this.key = '',
    this.duration,
    this.input,
    this.output,
    this.resultId,
    this.sequence,
  });
  String get description => [name, if (target.isNotEmpty) target].join('  ·  ');
  WorkStep withHistory(WorkStep? saved) {
    if (saved == null || key.isEmpty || saved.key != key) return this;
    final preferSaved =
        output == null ||
        (output!.truncated &&
            saved.output != null &&
            (!saved.output!.truncated ||
                saved.output!.text.length > output!.text.length));
    return WorkStep(
      name,
      state,
      key: key,
      target: target,
      note: note.isEmpty ? saved.note : note,
      duration: duration,
      sequence: sequence,
      input: input != null && !input!.truncated ? input : saved.input ?? input,
      output: preferSaved ? saved.output : output,
      resultId: saved.resultId,
    );
  }

  Future<ToolText> readResult(Hermes api, WorkItem item) async {
    final id = resultId;
    if (id == null || id < 1 || key.isEmpty) {
      throw const FormatException('Missing result');
    }
    final response = await api.request(
      "${item.path('/messages/$id')}&inline_images=false",
    );
    final row = response['message'];
    if (response['session_id'] != item.session ||
        response['profile'] != item.profile ||
        row is! Json ||
        row['id'] != id ||
        row['role'] != 'tool' ||
        row['display_kind'] == 'hidden' ||
        row['tool_call_id'] != key) {
      throw const FormatException('Unexpected result');
    }
    final result = ToolText.parse(
      row['display_content'] ?? row['content'],
      clipped: row['content_truncated'] == true,
      limit: 262144,
    );
    if (result == null) throw const FormatException('Empty result');
    return result;
  }
}

enum BoardKind {
  comment,
  result,
  summary,
  blocked,
  changes,
  review,
  scheduled,
  error,
  response,
}

class BoardEntry {
  final BoardKind kind;
  final String text, author;
  final DateTime? time;
  final bool previous;
  const BoardEntry(this.kind, this.text, this.author, this.time, this.previous);
}

class BoardLink {
  final String id, slug;
  const BoardLink(this.id, this.slug);

  static BoardLink? fromRequest(String request) {
    final header = RegExp(
      r'^# Kanban task (t_[a-zA-Z0-9_-]{1,64}):',
      multiLine: true,
    ).firstMatch(request);
    if (header == null) return null;
    final intro = request.substring(header.end).split('\n## ').first;
    final workspace = RegExp(
      r'^Workspace: [^\n]*',
      multiLine: true,
    ).firstMatch(intro);
    if (workspace == null) return null;
    final board = RegExp(r'/kanban/boards/([\w-]{1,80})/')
        .firstMatch(workspace[0]!);
    return BoardLink(header[1]!, board?[1] ?? '');
  }

  Future<List<BoardEntry>> load(Hermes api, WorkItem item) async {
    final data = await api.request(
      '/api/plugins/kanban/tasks/$id${slug.isEmpty ? "" : "?board=${Uri.encodeQueryComponent(slug)}"}',
    );
    final task = data['task'];
    if (task is! Json || task['id'] != id) {
      throw const FormatException('Different card');
    }
    Iterable<Json> rows(String key) => (data[key] as List? ?? const [])
        .whereType<Json>()
        .where((row) => row['task_id'] == null || row['task_id'] == id);
    final events = rows('events');
    final owners = events.where(
      (e) => e['kind'] == 'owner_admitted' && e['payload'] is Json,
    );
    final owner = owners
        .where((e) => e['payload']['session_id'] == item.session)
        .lastOrNull;
    if (owner == null &&
        (owners.isNotEmpty || _string(task['session_id']).isNotEmpty) &&
        task['session_id'] != item.session) {
      throw const FormatException('Different worker');
    }
    final run = owner?['run_id'] ?? task['current_run_id'];
    final entries = <BoardEntry>[];
    void add(
      BoardKind kind,
      Object? value,
      Object? stamp, {
      Object? author,
      Object? runId,
      bool previous = false,
    }) {
      final text = _replyText(_string(value));
      if (text.isEmpty || text == ToolText._mask) return;
      entries.add(
        BoardEntry(
          kind,
          text,
          _label(author, 48),
          SessionReport._timestamp(stamp),
          previous || runId != null && run != null && runId != run,
        ),
      );
    }

    final commentRuns = {
      for (final e in events)
        if (e['kind'] == 'commented' &&
            e['payload'] is Json &&
            e['payload']['comment_id'] != null)
          e['payload']['comment_id']: e['run_id'],
    };
    for (final c in rows('comments')) {
      add(
        BoardKind.comment,
        c['body'],
        c['created_at'],
        author: c['author'],
        runId: commentRuns[c['id']],
      );
    }
    for (final r in rows('runs')) {
      final stamp = r['ended_at'] ?? r['started_at'];
      add(
        BoardKind.summary,
        r['summary'],
        stamp,
        author: r['profile'],
        runId: r['id'],
      );
      add(
        BoardKind.error,
        r['error'],
        stamp,
        author: r['profile'],
        runId: r['id'],
      );
    }
    for (final e in events) {
      final p = e['payload'];
      if (p is! Json) continue;
      final kind = switch (e['kind']) {
        'worker_result' => BoardKind.response,
        'blocked' => BoardKind.blocked,
        'changes_requested' => BoardKind.changes,
        'review_requested' => BoardKind.review,
        'scheduled' => BoardKind.scheduled,
        _ => null,
      };
      if (kind != null) {
        add(
          kind,
          p['reason'] ?? p['summary'] ?? p['last_output'],
          e['created_at'],
          runId: e['run_id'],
        );
      }
    }
    if (!entries.any((e) => e.kind == BoardKind.summary)) {
      add(
        BoardKind.summary,
        task['latest_summary'],
        task['completed_at'],
        previous: task['status'] == 'running',
      );
    }
    add(
      BoardKind.result,
      task['result'],
      task['completed_at'],
      previous: task['status'] == 'running',
    );
    entries.sort((a, b) {
      final date = (b.time?.millisecondsSinceEpoch ?? 0).compareTo(
        a.time?.millisecondsSinceEpoch ?? 0,
      );
      if (date != 0) return date;
      if (a.kind == b.kind) return 0;
      if (a.kind == BoardKind.result) return -1;
      if (b.kind == BoardKind.result) return 1;
      return b.kind.index.compareTo(a.kind.index);
    });
    final seen = <String>{};
    return entries
        .where(
          (e) =>
              e.kind == BoardKind.comment ||
              seen.add(e.text.replaceAll(RegExp(r'\s+'), ' ')),
        )
        .toList();
  }
}

// Read the user-facing turn only when a task is selected. Keep the question
// and reply paired, even when several turns share the same session title.
class WorkDetails {
  final String request;
  final List<String> replies;
  String get reply => replies.lastOrNull ?? '';
  final List<WorkStep> tools;
  final BoardLink? board;
  final List<(bool, String)> earlier;
  final String? head;
  const WorkDetails(
    this.request,
    this.replies,
    this.tools, [
    this.board,
    this.earlier = const [],
    this.head,
  ]);

  static String _visibleText(Json message) {
    final content = message['display_content'] ?? message['content'];
    if (content is String) return content.trim();
    if (content is! List) return '';
    return content
        .whereType<Json>()
        .where((block) => block['type'] == 'text')
        .map((block) => _string(block['text']))
        .join('\n')
        .trim();
  }

  static String _assignment(String text) {
    // Managed workers can receive a long handoff before the actual brief.
    final header = RegExp(
      r'^# Kanban task [^\n]+',
      multiLine: true,
    ).firstMatch(text);
    if (header == null) return text;
    final task = text.substring(header.start);
    final body = RegExp(r'^## Body\s*$', multiLine: true).firstMatch(task);
    if (body == null) return header.group(0)!.substring(2);
    final rest = task.substring(body.end).trimLeft();
    final next = RegExp(
      r'^## (?:Attachments|Prior attempts|Parent task results|Recent work by|Comment thread|Parent results|Recent comments|Comments|Role history|Upstream|Previous attempts)\b',
      multiLine: true,
    ).firstMatch(rest);
    return '${header.group(0)!.substring(2)}\n\n${rest.substring(0, next?.start).trim()}';
  }

  // The endpoint returns each page in chronological order, newest page
  // first. Consume it backwards so a result can precede its call by a page.
  static Future<WorkDetails> load(
    Hermes api,
    WorkItem item, {
    void Function(WorkDetails)? onPage,
    bool Function()? active,
    WorkDetails? previous,
  }) async {
    final results = <String, Json>{};
    final seen = <int>{};
    final cursors = <String>{};
    final replies = <String>[],
        older = <(bool, String)>[],
        steps = <WorkStep>[];
    final earlierReplies = <String>[];
    String? cursor, raw, head;
    while (true) {
      final data = await api.request(
        '${item.path('/messages')}&order=latest&limit=${cursor == null ? 16 : 64}&inline_images=false&include_compacted=true&tool_preview_chars=4096'
        '${cursor == null ? "" : "&before_cursor=${Uri.encodeQueryComponent(cursor)}"}',
      );
      if (data['session_id'] != item.session ||
          data['profile'] != item.profile) {
        throw const FormatException('Different session');
      }
      if (cursor == null) {
        head = digest(jsonEncode(data));
        if (previous != null && previous.head == head) return previous;
      }
      for (final msg in (data['messages'] as List).reversed.whereType<Json>()) {
        final rowId = _number(msg['id']);
        if ((rowId != null && !seen.add(rowId)) ||
            const {
              'hidden',
              'thinking',
              'reasoning',
              'compaction',
            }.contains(msg['display_kind']) ||
            msg['hidden'] == true ||
            msg['is_compaction_summary'] == true) {
          continue;
        }
        final role = msg['role'];
        if (role == 'user') {
          final value = _visibleText(msg);
          if (raw == null) {
            raw = value;
          } else {
            if (value.isNotEmpty) {
              older.add((true, ToolText._safe(_assignment(value))));
            }
            older.addAll(earlierReplies.reversed.map((s) => (false, s)));
            earlierReplies.clear();
          }
          results.clear();
          continue;
        }
        if (role == 'tool') {
          final key = _string(msg['tool_call_id']);
          if (key.isNotEmpty) results[key] = msg;
          continue;
        }
        if (role != 'assistant') continue;
        final text = _replyText(_visibleText(msg));
        if (text.isNotEmpty) {
          if (raw == null) {
            replies.add(text);
          } else {
            earlierReplies.add(text);
          }
        }
        final calls = msg['tool_calls'];
        if (calls is! List) continue;
        for (final call in calls.reversed.whereType<Json>()) {
          final fn = call['function'];
          if (fn is! Json) continue;
          final name = _label(fn['name'], 64);
          if (name.isEmpty || name.startsWith('_thinking')) continue;
          final id = _string(call['id']);
          final result = results.remove(id);
          steps.add(
            WorkStep(
              name,
              WorkStepState.recorded,
              target: _target(fn['arguments']),
              note: _taskNote(name, fn['arguments']),
              key: id,
              input: ToolText.parse(fn['arguments']),
              output: ToolText.parse(
                result?['display_content'] ?? result?['content'],
                clipped: result?['content_truncated'] == true,
              ),
              resultId: _number(result?['id']),
            ),
          );
        }
      }
      final pagination = data['pagination'];
      final more = pagination is Json && pagination['has_more'] == true;
      final snapshot = WorkDetails(
        ToolText._safe(_assignment(raw ?? '')),
        replies.reversed.toList(),
        List.of(steps),
        BoardLink.fromRequest(raw ?? ''),
        [...older, for (final reply in earlierReplies.reversed) (false, reply)],
        more ? null : head,
      );
      if (!more || active?.call() == false) return snapshot;
      onPage?.call(snapshot);
      cursor = _string(pagination['next_cursor']);
      if (cursor.isEmpty || !cursors.add(cursor)) {
        throw const FormatException('Invalid history cursor');
      }
      await Future<void>.delayed(Duration.zero);
      if (active?.call() == false) return snapshot;
    }
  }
}

// Optional native records have no position in the Hermes transcript. The
// server returns newest first. Tool ids join them to live gateway events.
class NativeHistory {
  final List<WorkStep> tools;
  final List<String> messages;
  final int? before;
  const NativeHistory(this.tools, this.messages, this.before);
  static Future<NativeHistory> page(
    Hermes api,
    WorkItem item, [
    int? before,
  ]) async {
    final data = await api.request(
      '/api/plugins/native-activity/history?owner=${Uri.encodeQueryComponent(item.profile)}'
      '&session_id=${Uri.encodeQueryComponent(item.session)}${before == null ? "" : "&before=$before"}',
    );
    if (data['session_id'] != item.session || data['profile'] != item.profile) {
      throw const FormatException('Different history');
    }
    final cursor = _number(data['before']);
    if (cursor != null && (cursor <= 0 || before != null && cursor >= before)) {
      throw const FormatException('Invalid archive cursor');
    }
    final steps = <WorkStep>[], messages = <String>[];
    for (final row in (data['records'] as List).whereType<Json>()) {
      final text = _replyText(_string(row['message']));
      if (text.isNotEmpty) {
        messages.add(text);
        continue;
      }
      final id = _string(row['tool_id']), name = _label(row['name'], 64);
      if (!id.startsWith('native-') || !name.startsWith('native.')) continue;
      final args = row['args'];
      steps.add(
        WorkStep(
          name,
          row['is_error'] == true
              ? WorkStepState.failed
              : row['result'] == null
              ? WorkStepState.recorded
              : WorkStepState.completed,
          key: id,
          input: ToolText.parse(args),
          output: ToolText.parse(row['result']),
          note: _taskNote(name, args),
          target: _target(args),
        ),
      );
    }
    return NativeHistory(steps, messages, cursor);
  }
}

typedef ReadEvents = Future<Json> Function(Json params);

final _internalText = RegExp(
  r'<\/?(?:think|thinking|reasoning|analysis)\b',
  caseSensitive: false,
);

String _replyText(String text) {
  if (_internalText.hasMatch(text)) return '';
  return ToolText._safe(text.trim());
}

// Only retain visible chat frames from the selected task. Hermes stamps
// offsets in UTF-16 units, matching Dart strings, even across a reconnect.
class _ReplyStream {
  final _segments = <int, String>{};
  final _native = <String>[];

  void receiveNative(Object? messages) {
    if (messages is! List) return;
    for (final value in messages.take(6)) {
      if (value is! String || value.length > 4096) continue;
      final text = _replyText(value);
      if (text.isEmpty || text == ToolText._mask || _native.contains(text)) {
        continue;
      }
      _native.add(text);
      revision++;
    }
  }

  String _turn = '';
  int _current = 0;
  int revision = 0;

  void reset([String turn = '']) {
    _turn = turn;
    _current = 0;
    _segments.clear();
    _native.clear();
    revision++;
  }

  void receive(String type, Json payload) {
    final turn = _string(payload['turn_id']);
    if (type == 'message.start') {
      if (turn.isEmpty || turn != _turn) reset(turn);
      return;
    }
    if (turn.isNotEmpty && turn != _turn) {
      if (_turn.isNotEmpty) return;
      _turn = turn;
    }
    if (const {
          'hidden',
          'reasoning',
          'thinking',
          'compaction',
        }.contains(payload['display_kind']) ||
        payload['is_compaction_summary'] == true ||
        payload['hidden'] == true ||
        payload['role'] != null && payload['role'] != 'assistant') {
      return;
    }
    final segment = _number(payload['segment']) ?? _current;
    if (segment < _current) return;
    final delta = type == 'message.delta';
    final text =
        payload['display_content'] ??
        payload['text'] ??
        (type == 'message.complete' ? payload['content'] : null);
    if (text is String && text.isNotEmpty) {
      final old = _segments[segment] ?? '';
      var value = text;
      if (delta) {
        final offset = _number(payload['offset']) ?? old.length;
        if (offset > old.length ||
            offset < 0 ||
            offset + text.length <= old.length) {
          return;
        }
        value = old + text.substring(old.length - offset);
      }
      value = value.substring(0, min(value.length, 65536));
      if (value != old) {
        _segments[segment] = value;
        revision++;
      }
    }
    if (type == 'message.interim' ||
        delta &&
            payload.containsKey('text') &&
            text == null &&
            !payload.containsKey('segment')) {
      _current = segment + 1;
    } else {
      _current = segment;
    }
  }

  List<String> merge(List<String> saved) {
    final messages = [...saved];
    final live = _segments.values
        .map(_replyText)
        .where((s) => s.isNotEmpty)
        .toList();
    // History may contain just the final answer while the event replay also
    // includes interim assistant messages. Insert those before the answer.
    final common = live.lastIndexWhere(saved.contains);
    if (common >= 0) {
      final anchor = messages.lastIndexOf(live[common]);
      messages.insertAll(
        anchor,
        live.take(common).where((s) => !saved.contains(s)),
      );
    }
    for (final text in live.skip(common + 1)) {
      if (messages.contains(text)) continue;
      final last = messages.lastOrNull;
      if (last != null && last.startsWith(text)) continue;
      if (last != null && text.startsWith(last)) messages.removeLast();
      messages.add(text);
    }
    return [
      for (final note in _native)
        if (!messages.any((m) => m == note || m.startsWith('$note\n'))) note,
      ...messages,
    ];
  }
}

class WorkFeed {
  final bool summaryOnly;
  WorkFeed({this.summaryOnly = false});
  final _chat = _ReplyStream();
  int get chatRevision => _chat.revision;
  List<String> messages(WorkDetails? details) =>
      _chat.merge(details?.replies ?? const []);
  WorkStep? get latestTool {
    for (final step in steps) {
      if (step.state != WorkStepState.update) return step;
      if (step.name == 'Turn started') break;
    }
    return null;
  }

  String? _epoch;
  int _cursor = 0;
  bool gap = false, needsInput = false;
  final steps = <WorkStep>[];

  Future<void> read(
    WorkItem item,
    ReadEvents request, {
    void Function()? onRecent,
  }) async {
    Future<Json> fetch(int last, String? epoch) => request({
      'session_id': item.session,
      'last_seen': last,
      'replay_epoch': ?epoch,
    });
    final since = _cursor, priorEpoch = _epoch;
    var page = await fetch(since, priorEpoch);
    // A cold reader must negotiate the epoch even for an intact ring.
    // Paint a small tail before retrieving the rest of the replay.
    final negotiated = page['truncated'] == true;
    final initial = _number(page['latest_seq'])!;
    final epoch = _string(page['epoch']);
    final floor = priorEpoch == epoch && since <= initial ? since : 0;
    var start = floor;
    if (negotiated) {
      for (final size in (summaryOnly ? [8, 2] : [64, 16, 2, 1])) {
        start = max(floor, initial - size);
        page = await fetch(start, epoch);
        if (page['truncated'] != true) break;
        if (start == initial) break;
      }
    }
    if (page['truncated'] == true) {
      gap = true;
      return;
    }

    if (!summaryOnly &&
        negotiated &&
        start > floor &&
        _string(page['epoch']) == epoch) {
      if (onRecent != null && priorEpoch == null) {
        _apply(page);
        onRecent();
      }
      // Hermes responds with no events if the cursor is one event too
      // old. Search for the first accepted cursor, keeping each successful
      // response. A concurrent eviction must not discard the first page.
      int rejected = floor - 1;
      var probe = floor;
      while (start > rejected + 1) {
        Json candidate;
        try {
          candidate = await fetch(probe, epoch);
        } catch (_) {
          // Keep the already painted tail. Re-negotiate before advancing
          // past the failed backfill on the next poll.
          if (priorEpoch == null) {
            _epoch = null;
            _cursor = 0;
          }
          rethrow;
        }
        if (_string(candidate['epoch']) != epoch) break;
        if (candidate['truncated'] == true) {
          rejected = probe;
        } else {
          start = probe;
          page = candidate;
        }
        // Try the usual ring capacity before bisecting a byte-limited
        // ring. Verify the boundary rather than assuming a fixed size.
        if (probe == floor && rejected == floor && initial - 512 > floor) {
          probe = initial - 512;
        } else if (start == initial - 512 && rejected == floor) {
          probe = start - 1;
        } else {
          probe = (rejected + start) ~/ 2;
        }
      }
      if (priorEpoch == null && onRecent != null) {
        _cursor = 0;
        steps.clear();
        _chat.reset();
        gap = false;
      }
    }
    _apply(page);
  }

  void _apply(Json page) {
    final epoch = _string(page['epoch']);
    final latest = _number(page['latest_seq'])!;
    if (epoch != _epoch || latest < _cursor) {
      if (_epoch != null) gap = true;
      steps.clear();
      _chat.reset();
      _cursor = 0;
      _epoch = epoch;
    }
    final requests = page['open_requests'];
    needsInput = requests is List && requests.isNotEmpty;
    if (page['truncated'] == true) gap = true;
    for (final event in (page['events'] as List).whereType<Json>()) {
      final seq = _number(event['seq']);
      if (seq == null || seq <= _cursor) continue;
      if (seq > _cursor + 1) gap = true;
      _cursor = seq;
      _event(event);
    }
    _cursor = max(latest, _cursor);
  }

  void _event(Json event) {
    final type = event['type'];
    final payload = event['payload'];
    final summary = switch (type) {
      'message.start' => 'Turn started',
      'message.delta' => 'Writing a reply',
      'message.interim' => 'Agent update',
      'message.complete' => 'Reply ready',
      _ => null,
    };
    if (summary != null) {
      if (!summaryOnly && payload is Json) _chat.receive(type, payload);
      if (steps.firstOrNull?.name == summary) return;
      steps.insert(0, WorkStep(summary, WorkStepState.update));
    } else if (const {
          'tool.start',
          'tool.progress',
          'tool.complete',
        }.contains(type) &&
        payload is Json) {
      final key = _string(payload['tool_call_id'] ?? payload['tool_id']);
      final index = key.isEmpty
          ? -1
          : steps.indexWhere((step) => step.key == key);
      final previous = index < 0 ? null : steps[index];
      final name = _label(payload['name'] ?? payload['tool_name'], 64);
      if (name.startsWith('_thinking') || name.isEmpty && previous == null) {
        return;
      }
      var args = payload['args'];
      if (name.startsWith('native.') &&
          key.startsWith('native-') &&
          args is Json &&
          args.containsKey('_screenrobin_messages')) {
        final fields = Map<String, dynamic>.of(args);
        final messages = fields.remove('_screenrobin_messages');
        if (!summaryOnly && payload['hidden'] != true) {
          _chat.receiveNative(messages);
        }
        args = fields;
      }
      final target = _target(args);
      final hasArgs = args is Map ? args.isNotEmpty : _string(args).isNotEmpty;
      final state = type != 'tool.complete'
          ? WorkStepState.started
          : payload['is_error'] == true
          ? WorkStepState.failed
          : WorkStepState.completed;
      if (index >= 0) steps.removeAt(index);
      steps.insert(
        0,
        WorkStep(
          name.isEmpty ? previous!.name : name,
          state,
          key: key,
          sequence: _number(event['seq']),
          note: summaryOnly
              ? ''
              : hasArgs
              ? _taskNote(name, args)
              : previous?.note ?? '',
          input: summaryOnly
              ? null
              : hasArgs
              ? ToolText.parse(args)
              : previous?.input,
          output: summaryOnly
              ? null
              : type == 'tool.complete'
              ? ToolText.parse(payload['result'] ?? payload['result_text'])
              : previous?.output,
          target: target.isEmpty ? previous?.target ?? '' : target,
          duration: payload['duration_s'] is num ? payload['duration_s'] : null,
        ),
      );
    }
    if (summaryOnly && steps.length > 4) steps.removeLast();
  }
}
