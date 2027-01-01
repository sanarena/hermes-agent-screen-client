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
  final String? command, parameters;
  const ToolText(
    this.text, {
    this.truncated = false,
    this._display,
    this.command,
    this.parameters,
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
    String? command, parameters;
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
    );
  }
}

enum WorkStepState { started, completed, failed, recorded, update }

class WorkStep {
  final String name, target, key;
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

// Read the user-facing turn only when a task is selected. Keep the question
// and reply paired, even when several turns share the same session title.
class WorkDetails {
  final String request;
  final List<String> replies;
  String get reply => replies.lastOrNull ?? '';
  final List<WorkStep> tools;
  const WorkDetails(this.request, this.replies, this.tools);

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

  static Future<WorkDetails> load(Hermes api, WorkItem item) async {
    final messages = <Json>[];
    String? cursor;
    for (var page = 0; page < 3; page++) {
      final data = await api.request(
        '${item.path('/messages')}&order=latest&limit=16&inline_images=false&tool_preview_chars=4096'
        '${cursor == null ? "" : "&before_cursor=${Uri.encodeQueryComponent(cursor)}"}',
      );
      if (data['session_id'] != item.session ||
          data['profile'] != item.profile) {
        throw const FormatException('Different session');
      }
      final rows = (data['messages'] as List)
          .whereType<Json>()
          .where(
            (m) =>
                !const {
                  'hidden',
                  'thinking',
                  'reasoning',
                }.contains(m['display_kind']) &&
                m['hidden'] != true &&
                m['is_compaction_summary'] != true &&
                m['display_kind'] != 'compaction',
          )
          .toList();
      messages.insertAll(0, rows);
      if (rows.any((m) => m['role'] == 'user')) break;
      final pagination = data['pagination'];
      if (pagination is! Json ||
          pagination['has_more'] != true ||
          pagination['next_cursor'] is! String) {
        break;
      }
      cursor = pagination['next_cursor'];
    }
    final start = messages.lastIndexWhere((m) => m['role'] == 'user');
    final request = start < 0 ? '' : _assignment(_visibleText(messages[start]));
    final replies = <String>[];
    final steps = <WorkStep>[];
    final turn = messages.skip(start + 1);
    final results = {
      for (final row in turn)
        if (row['role'] == 'tool' && _string(row['tool_call_id']).isNotEmpty)
          _string(row['tool_call_id']): row,
    };
    for (final msg in turn) {
      if (msg['role'] != 'assistant') continue;
      final text = _replyText(_visibleText(msg));
      if (text.isNotEmpty && text != replies.lastOrNull) {
        replies.add(text);
      }
      final calls = msg['tool_calls'];
      if (calls is! List) continue;
      for (final call in calls.whereType<Json>()) {
        final fn = call['function'];
        if (fn is! Json) continue;
        final name = _label(fn['name'], 64);
        if (name.isNotEmpty && !name.startsWith('_thinking')) {
          final id = _string(call['id']);
          final result = results[id];
          steps.add(
            WorkStep(
              name,
              WorkStepState.recorded,
              target: _target(fn['arguments']),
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
    }
    return WorkDetails(request, replies, steps.reversed.take(32).toList());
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
  String _turn = '';
  int _current = 0;
  int revision = 0;

  void reset([String turn = '']) {
    _turn = turn;
    _current = 0;
    _segments.clear();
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
        if (_segments.length > 32) _segments.remove(_segments.keys.first);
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
    return messages;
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

  Future<void> read(WorkItem item, ReadEvents request) async {
    Future<Json> fetch(int last, String? epoch) => request({
      'session_id': item.session,
      'last_seen': last,
      'replay_epoch': ?epoch,
    });
    var page = await fetch(_cursor, _epoch);
    // A first request may only negotiate the epoch. A ring overrun
    // requires a replay starting within the retained sequence range.
    for (final window in (summaryOnly ? [8, 2] : [64, 16, 2])) {
      if (page['truncated'] != true) break;
      final latest = _number(page['latest_seq'])!;
      final start = max(0, latest - window);
      if (start > 0) gap = true;
      page = await fetch(start, _string(page['epoch']));
    }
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
      final target = _target(payload['args']);
      final args = payload['args'];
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
    if (steps.length > (summaryOnly ? 4 : 32)) steps.removeLast();
  }
}
