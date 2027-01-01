import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart';
import 'hermes.dart';
import 'hermes_activity.dart';
import 'library.dart';

bool _visible(AppLifecycleState state) =>
    state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;

String _age(DateTime time) {
  final age = DateTime.now().difference(time);
  if (age.inSeconds < 5) return 'just now';
  return '${_duration(age.inSeconds)} ago';
}

String _duration(int seconds) {
  final d = Duration(seconds: seconds);
  if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
  if (d.inMinutes > 0) return '${d.inMinutes}m ${seconds % 60}s';
  return '${seconds}s';
}

class _Work {
  WorkItem item;
  SessionReport? report;
  DateTime? checked, ended;
  bool missing = false, archived = false;
  _Work(this.item);
  final preview = WorkFeed(summaryOnly: true);
  DateTime? previewed;
  (WorkStepState, String)? lastTool;
  bool updateTool(WorkStep? step) {
    final next = step == null ? null : (step.state, step.description);
    if (next == lastTool) return false;
    lastTool = next;
    return true;
  }

  String get title => item.title.isNotEmpty
      ? item.title
      : report?.title.isNotEmpty == true
      ? report!.title
      : item.category;
}

class _Monitor {
  final Server server;
  final String label;
  _Monitor(this.server, this.label);
  List<_Work> work = [], past = [];
  List<_Work> recent = [];
  bool loadingRecent = false;
  String? recentError;
  Future<void> readRecent(VoidCallback update) async {
    if (loadingRecent || !authorized) return;
    loadingRecent = true;
    recentError = null;
    update();
    try {
      final data = await server.api.request(
        '/api/profiles/sessions?profile=all&order=recent&limit=40&min_messages=2&exclude_pinned=true',
      );
      if (!authorized) return;
      recent = [
        for (final row in (data['sessions'] as List).whereType<Json>())
          if (row['id'] is String && row['profile'] is String)
            _Work(
                WorkItem({
                  'kind': 'session',
                  'session_id': row['id'],
                  'profile': row['profile'],
                  'title': row['title'],
                  'model': row['model'],
                }),
              )
              ..report = SessionReport(row)
              ..archived = true
              ..ended = row['ended_at'] is num
                  ? DateTime.fromMillisecondsSinceEpoch(
                      ((row['ended_at'] as num) * 1000).round(),
                    )
                  : null,
      ];
      if (data['errors'] is List && (data['errors'] as List).isNotEmpty) {
        recentError = 'Some profiles could not be read.';
      }
    } catch (_) {
      recentError = 'Couldn’t load recent sessions.';
    } finally {
      loadingRecent = false;
      update();
    }
  }

  DateTime? last;
  String? error;
  bool busy = false, loadingReports = false, unsupported = false;
  bool get authorized => !server.removed && !server.locked;

  // External runners may be busy inside an apparently silent provider call.
  // Limit background reads to a small rotating set of these workers. Retain
  // only brief labels on the list, never arguments or results.
  bool sampling = false;
  Future<void> sample(
    bool Function() visible,
    VoidCallback update,
    _Work? selected,
  ) async {
    if (sampling || !visible() || !authorized || error != null) return;
    final candidates =
        work
            .where(
              (w) =>
                  w != selected &&
                  w.item.kind == 'managed' &&
                  w.item.hasSession &&
                  w.report?.status.toLowerCase().contains('waiting') == true &&
                  (w.previewed == null ||
                      DateTime.now().difference(w.previewed!).inSeconds >= 12),
            )
            .toList()
          ..sort(
            (a, b) => (a.previewed?.millisecondsSinceEpoch ?? 0).compareTo(
              b.previewed?.millisecondsSinceEpoch ?? 0,
            ),
          );
    if (candidates.isEmpty) return;
    sampling = true;
    final pending = candidates.take(6).iterator;
    Future<void> worker() async {
      while (visible() && authorized && pending.moveNext()) {
        final w = pending.current;
        try {
          final rpc = await server.gateway();
          await w.preview.read(w.item, (args) {
            if (!visible() || !authorized || !work.contains(w)) {
              throw StateError('Closed');
            }
            return rpc.call('session.events.since', w.item.profile, args);
          });
          if (visible() &&
              authorized &&
              work.contains(w) &&
              w.updateTool(w.preview.latestTool)) {
            update();
          }
        } catch (_) {
          /* Optional on older gateways. */
        }
        w.previewed = DateTime.now();
      }
    }

    try {
      await Future.wait([worker(), worker()]);
    } finally {
      sampling = false;
    }
  }

  Future<void> refresh(
    bool Function() visible,
    VoidCallback update, {
    bool force = false,
    _Work? selected,
  }) async {
    if (busy) return;
    if (!authorized) {
      work.clear();
      past.clear();
      recent.clear();
      error = 'Sign in from your library to see activity.';
      update();
      return;
    }
    if (!force && unsupported) return;
    busy = true;
    try {
      final rows = await WorkItem.load(server.api);
      if (!visible() || !authorized) return;
      final now = DateTime.now();
      // Anonymous API workers can share a gateway PID. Match each row once.
      final previous = <String, List<_Work>>{};
      for (final row in work.reversed) {
        (previous[row.item.id] ??= []).add(row);
      }
      work = [
        for (final item in rows)
          (previous[item.id]?.isNotEmpty == true
                ? previous[item.id]!.removeLast()
                : _Work(item))
            ..item = item,
      ];
      final active = work.map((w) => w.item.id).toSet();
      past = [
        for (final row in previous.values.expand((rows) => rows))
          row..ended = now,
        for (final row in past)
          if (!active.contains(row.item.id)) row,
      ].take(10).toList();
      last = now;
      error = null;
      unsupported = false;
    } catch (e) {
      if (!visible()) return;
      unsupported = e is FormatException || e is Problem && e.code == 404;
      if (e is Problem && (e.code == 401 || e.code == 403)) {
        work.clear();
        past.clear();
        recent.clear();
        unsupported = true;
        error = e.code == 401
            ? 'Sign in again from your library.'
            : 'This account cannot view activity.';
      } else {
        error = unsupported
            ? 'Activity reports unavailable. Check your Hermes version.'
            : 'Couldn’t refresh activity. ${last == null ? "Check the connection." : "Showing the last report."}';
      }
    } finally {
      busy = false;
      update();
    }
    if (!visible() || error != null || loadingReports || !authorized) return;
    unawaited(sample(visible, update, selected));
    loadingReports = true;
    try {
      final due =
          work
              .where(
                (w) =>
                    w.item.hasSession &&
                    (force ||
                        w == selected ||
                        w.checked == null ||
                        DateTime.now().difference(w.checked!).inSeconds >= 30),
              )
              .toList()
            ..sort(
              (a, b) => (a.checked?.millisecondsSinceEpoch ?? 0).compareTo(
                b.checked?.millisecondsSinceEpoch ?? 0,
              ),
            );
      final queue = {for (final w in due) w.item.sessionKey: w.item}.values
          .take(16)
          .iterator;
      Future<void> worker() async {
        while (visible() && authorized && queue.moveNext()) {
          final item = queue.current;
          SessionReport? report;
          try {
            report = await SessionReport.load(server.api, item);
          } catch (_) {}
          if (!visible() || !authorized) return;
          for (final row in work.where(
            (r) => r.item.sessionKey == item.sessionKey,
          )) {
            row.report = report ?? row.report;
            row.missing = report == null;
            row.checked = DateTime.now();
          }
          update();
        }
      }

      await Future.wait([worker(), worker()]);
    } finally {
      loadingReports = false;
      unawaited(sample(visible, update, selected));
    }
  }
}

class ActivityView extends StatefulWidget {
  final Map<Server, String> servers;
  const ActivityView({super.key, required this.servers});
  @override
  State<ActivityView> createState() => _ActivityViewState();
}

bool _split(BuildContext context) {
  final size = MediaQuery.sizeOf(context);
  return size.width >= 740 && size.height >= 460;
}

enum _Scope { live, input, recent }

typedef _Task = (_Monitor, _Work);

String _toolName(String raw) {
  final name = raw.replaceFirst(RegExp(r'^native\.'), '');
  return switch (name.toLowerCase()) {
    'terminal' || 'bash' || 'shell' || 'run_command' => 'Terminal',
    'read' || 'read_file' => 'Read',
    'write' || 'write_file' => 'Write',
    'patch' || 'edit' || 'file_change' || 'apply_patch' => 'Edit',
    'grep' || 'search_files' => 'Search',
    'glob' || 'list_directory' => 'Find files',
    _ => name.replaceAll('_', ' '),
  };
}

String _profile(_Monitor m, _Work w) =>
    m.server.names[w.item.profile] ?? w.item.profile;
bool _active(_Monitor m, _Work w) =>
    !w.archived && w.ended == null && m.error == null && m.authorized;
String _status(_Monitor m, _Work w) {
  if (w.archived) return w.ended == null ? 'Saved session' : _age(w.ended!);
  if (w.ended != null) return 'No longer reported';
  if (!_active(m, w)) return 'Last known activity';
  if (w.item.waiting) return 'Needs input';
  if (w.item.tool.isNotEmpty) return _toolName(w.item.tool);
  if (w.lastTool case final tool?) {
    final parts = tool.$2.split('  ·  ');
    return [
      if (tool.$1 == WorkStepState.failed) 'Failed',
      _toolName(parts.first),
      ...parts.skip(1),
    ].join(' · ');
  }
  final status = w.report?.status ?? '';
  if (status.toLowerCase().contains('waiting for provider')) {
    return 'Waiting for provider';
  }
  return status.isEmpty ? 'Running' : status;
}

class _ActivityViewState extends State<ActivityView>
    with WidgetsBindingObserver {
  late final monitors = [
    for (final e in widget.servers.entries)
      if (!e.key.direct) _Monitor(e.key, e.value),
  ];
  Timer? timer;
  _Task? selected;
  _Scope scope = _Scope.live;
  final search = TextEditingController();
  bool visible = true;
  String query = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    start();
  }

  void start() {
    refresh();
    timer = Timer.periodic(const Duration(seconds: 8), (_) => refresh());
  }

  void refresh({bool force = false}) {
    for (final monitor in monitors) {
      if (force && scope == _Scope.recent) {
        unawaited(monitor.readRecent(update));
      }
      unawaited(
        monitor.refresh(
          () => mounted && visible,
          update,
          force: force,
          selected: selected?.$2,
        ),
      );
    }
  }

  void update() {
    if (mounted && visible) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final show = _visible(state);
    if (show == visible) return;
    setState(() => visible = show);
    timer?.cancel();
    if (show) start();
  }

  @override
  void dispose() {
    timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    search.dispose();
    super.dispose();
  }

  void filter(_Scope value) {
    if (value == scope) return;
    setState(() {
      scope = value;
      selected = null;
    });
    if (value == _Scope.recent) {
      for (final m in monitors) {
        unawaited(m.readRecent(update));
      }
    }
  }

  void choose(_Task? task) {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => selected = task);
  }

  List<_Work> matches(_Monitor m) {
    if (!m.authorized) return [];
    final keys = {for (final w in m.work) w.item.sessionKey};
    final candidates = scope == _Scope.recent
        ? [
            for (final w in m.recent)
              if (!keys.contains(w.item.sessionKey)) w,
            for (final w in m.past)
              if (!w.item.hasSession ||
                  !m.recent.any((r) => r.item.sessionKey == w.item.sessionKey))
                w,
          ]
        : m.work;
    return [
      for (final w in candidates)
        if ((scope != _Scope.input || w.item.waiting) &&
            (query.isEmpty ||
                [
                  m.label,
                  w.item.category,
                  w.title,
                  w.item.tool,
                  w.item.profile,
                  _profile(m, w),
                  w.report?.source,
                  w.report?.status,
                  w.lastTool?.$2,
                  _status(m, w),
                ].whereType<String>().join(' ').toLowerCase().contains(query)))
          w,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final split = _split(context);
    final groups = {for (final m in monitors) m: matches(m)};
    final tasks = [
      for (final entry in groups.entries)
        for (final row in entry.value) (entry.key, row),
    ];
    // Keep an inspected worker on screen when it ends, clear on access loss.
    if (selected case final task?) {
      final (m, w) = task;
      if (!m.authorized ||
          !(m.work.contains(w) || m.past.contains(w) || m.recent.contains(w))) {
        selected = null;
      }
    }
    if (split && selected == null && query.isEmpty && tasks.isNotEmpty) {
      selected = tasks.firstWhere(
        (t) => t.$2.item.waiting,
        orElse: () => tasks.first,
      );
    }
    final current = selected;
    final focus = !split && current != null;
    final index = current == null ? -1 : tasks.indexOf(current);
    final list = taskList(groups, tasks.isEmpty);
    final detail = current == null
        ? null
        : _Inspector(
            key: ObjectKey(current.$2),
            task: current,
            onChange: update,
          );
    return PopScope(
      canPop: !focus,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && focus) choose(null);
      },
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          titleSpacing: focus ? 0 : null,
          leading: focus ? BackButton(onPressed: () => choose(null)) : null,
          title: Text(
            focus ? _profile(current.$1, current.$2) : 'Hermes activity',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontWeight: FontWeight.w600,
              fontSize: 19,
              letterSpacing: -.5,
            ),
          ),
          actions: [
            if (focus && tasks.isNotEmpty) ...[
              if (index >= 0)
                Text('${index + 1} / ${tasks.length}', style: caption),
              IconButton(
                tooltip: 'Previous task',
                onPressed: index > 0 ? () => choose(tasks[index - 1]) : null,
                icon: const Icon(Icons.keyboard_arrow_up_rounded),
              ),
              IconButton(
                tooltip: 'Next task',
                onPressed: index + 1 < tasks.length
                    ? () => choose(tasks[index + 1])
                    : null,
                icon: const Icon(Icons.keyboard_arrow_down_rounded),
              ),
            ] else
              IconButton(
                tooltip: 'Refresh activity',
                onPressed: () => refresh(force: true),
                icon: const Icon(Icons.refresh_rounded),
              ),
            const SizedBox(width: 6),
          ],
        ),
        body: SafeArea(
          child: !split
              ? detail ?? list
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(width: (width * .34).clamp(302, 430), child: list),
                    const VerticalDivider(width: 1),
                    Expanded(
                      child:
                          detail ??
                          Center(
                            child: Text(
                              tasks.isNotEmpty
                                  ? 'Select a task'
                                  : query.isNotEmpty
                                  ? 'No matching work'
                                  : scope == _Scope.input
                                  ? 'No tasks need input'
                                  : 'No task selected',
                              style: caption,
                            ),
                          ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  Widget taskList(Map<_Monitor, List<_Work>> groups, bool empty) {
    final attention = monitors
        .expand((m) => m.work)
        .where((w) => w.item.waiting)
        .length;
    void changeSearch(String text) => setState(() {
      query = text.trim().toLowerCase();
      if (selected case final t?) {
        if (!matches(t.$1).contains(t.$2)) selected = null;
      }
    });
    Widget option(_Scope value, String text) {
      final active = scope == value;
      return Expanded(
        flex: value == _Scope.input ? 14 : 10,
        child: Semantics(
          selected: active,
          button: true,
          child: Material(
            color: active ? const Color(0xff393257) : Colors.transparent,
            borderRadius: BorderRadius.circular(9),
            child: InkWell(
              onTap: () => filter(value),
              borderRadius: BorderRadius.circular(9),
              child: Container(
                alignment: Alignment.center,
                height: 38,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    text,
                    style: caption.copyWith(
                      fontWeight: FontWeight.w600,
                      color: active
                          ? ink
                          : value == _Scope.input && attention > 0
                          ? amber
                          : muted,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          child: Column(
            children: [
              TextField(
                controller: search,
                decoration: InputDecoration(
                  hintText: 'Search activity',
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  suffixIcon: search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'Clear search',
                          onPressed: () {
                            search.clear();
                            changeSearch('');
                          },
                          icon: const Icon(Icons.close, size: 18),
                        ),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                ),
                onChanged: changeSearch,
              ),
              const SizedBox(height: 10),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: panel,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: Row(
                    children: [
                      option(_Scope.live, 'Live'),
                      option(
                        _Scope.input,
                        attention == 0
                            ? 'Needs input'
                            : 'Needs input  $attention',
                      ),
                      option(_Scope.recent, 'Recent'),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            key: PageStorageKey((scope, query.isEmpty)),
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 20),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            children: [
              for (final e in groups.entries)
                if (empty ||
                    e.value.isNotEmpty ||
                    e.key.error != null ||
                    (query.isEmpty && scope != _Scope.input))
                  ...section(e.key, e.value),
              if (groups.isEmpty)
                const ListTile(
                  title: Text(
                    'Add a Hermes server to see activity.',
                    style: caption,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Iterable<Widget> section(_Monitor m, List<_Work> rows) sync* {
    final recent = scope == _Scope.recent;
    final loading =
        m.authorized &&
        (recent ? m.loadingRecent : m.last == null && m.error == null);
    final error = m.error ?? (recent ? m.recentError : null);
    yield Padding(
      padding: const EdgeInsets.fromLTRB(10, 12, 10, 7),
      child: Row(
        children: [
          Icon(
            Icons.dns_outlined,
            color: error == null ? muted : amber,
            size: 15,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              m.label,
              overflow: TextOverflow.ellipsis,
              style: caption.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          if (rows.isNotEmpty) Text('${rows.length}', style: caption),
        ],
      ),
    );
    if (loading) yield const LinearProgressIndicator(minHeight: 2);
    if (error != null || (!loading && rows.isEmpty)) {
      yield Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 12),
        child: Text(
          error ??
              (query.isNotEmpty
                  ? 'No matching work'
                  : recent
                  ? 'No recent sessions'
                  : scope == _Scope.input
                  ? 'No tasks need input'
                  : 'No active work reported'),
          style: caption.copyWith(color: error != null ? amber : muted),
        ),
      );
    }
    for (final w in rows) {
      final open = selected == (m, w);
      final active = _active(m, w);
      final tool = w.lastTool?.$1;
      final color = !active
          ? muted
          : w.item.waiting || tool == WorkStepState.failed
          ? amber
          : w.item.tool.isNotEmpty || tool == WorkStepState.started
          ? mint
          : tool == WorkStepState.completed
          ? sky
          : muted;
      final status = _status(m, w);
      final elapsed = w.item.elapsed;
      yield Padding(
        key: ObjectKey(w),
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Material(
          color: open ? const Color(0xff29253f) : Colors.transparent,
          shape: outline(
            12,
            open ? const Color(0xff665997) : Colors.transparent,
          ),
          clipBehavior: Clip.antiAlias,
          child: Semantics(
            selected: open,
            child: InkWell(
              onTap: () => choose((m, w)),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            _profile(m, w),
                            style: caption.copyWith(
                              color: open ? iris : muted,
                              fontWeight: FontWeight.w600,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (active && elapsed != null)
                          Text(
                            _duration(elapsed),
                            style: caption.copyWith(fontSize: 12),
                          ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      w.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ink,
                        fontWeight: FontWeight.w600,
                        fontSize: 14.5,
                        height: 1.32,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Row(
                      children: [
                        Icon(
                          !active
                              ? Icons.history
                              : w.item.waiting
                              ? Icons.front_hand_outlined
                              : tool == WorkStepState.failed
                              ? Icons.error_outline
                              : tool == WorkStepState.completed
                              ? Icons.check_rounded
                              : tool != null || w.item.tool.isNotEmpty
                              ? Icons.bolt_rounded
                              : Icons.schedule_rounded,
                          size: 15,
                          color: color,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            status,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: caption.copyWith(color: color),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
  }
}

class _Inspector extends StatefulWidget {
  final _Task task;
  final VoidCallback onChange;
  const _Inspector({super.key, required this.task, required this.onChange});
  @override
  State<_Inspector> createState() => _InspectorState();
}

class _InspectorState extends State<_Inspector> {
  bool brief = false;

  @override
  Widget build(BuildContext context) {
    final (m, w) = widget.task;
    final item = w.item;
    final live = _active(m, w);
    final canWatch =
        Navigator.canPop(context) &&
        live &&
        m.server.fresh &&
        m.server.running.contains(item.profile);
    final wide = _split(context);
    final inset = wide ? 24.0 : 16.0;
    final short = MediaQuery.sizeOf(context).height < 480;
    return ColoredBox(
      color: const Color(0xff12131b),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              inset,
              short ? 0 : 10,
              inset - 6,
              short ? 0 : 10,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      live ? Icons.circle : Icons.history,
                      size: live ? 8 : 16,
                      color: live ? mint : muted,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        [
                          if (wide) _profile(m, w),
                          m.label,
                          if (!live)
                            _status(m, w)
                          else if (item.waiting)
                            'Needs input',
                        ].join('  ·  '),
                        style: caption,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (canWatch)
                      IconButton(
                        tooltip: 'Watch profile screen',
                        icon: const Icon(Icons.visibility_outlined, size: 20),
                        onPressed: () =>
                            Navigator.pop(context, (m.server, item.profile)),
                      ),
                    if (item.hasSession)
                      TextButton.icon(
                        icon: Icon(
                          brief ? Icons.timeline : Icons.subject_rounded,
                          size: 17,
                        ),
                        label: Text(brief ? 'Steps' : 'Brief'),
                        onPressed: () => setState(() => brief = !brief),
                      ),
                  ],
                ),
                if (!short)
                  Padding(
                    padding: const EdgeInsets.only(right: 8, bottom: 3),
                    child: Text(
                      w.title,
                      maxLines: wide ? 3 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: heading.copyWith(
                        fontSize: wide ? 20 : 16,
                        height: 1.3,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: !item.hasSession
                ? const Center(
                    child: Text(
                      'No step history for this task.',
                      style: caption,
                    ),
                  )
                : _Steps(
                    server: m.server,
                    item: item,
                    live: live,
                    archived: w.archived,
                    brief: brief,
                    work: w,
                    onTool: (step) {
                      if (w.updateTool(step)) widget.onChange();
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

// Keep a quiet worker readable without inventing agent dialogue. Only use
// structured targets and results already filtered for the selected inspector.
String _action(WorkStep step) {
  final name = _toolName(step.name);
  final target = step.target;
  final running = step.state == WorkStepState.started;
  final what = target.isEmpty ? name : '$name · $target';
  if (step.state == WorkStepState.failed) return '$what failed.';
  if (step.state == WorkStepState.recorded) return 'Recorded $what.';
  final (verb, object) = switch (name) {
    'Terminal' => (
      running ? 'Running' : 'Ran',
      target.isEmpty ? 'a terminal command' : target,
    ),
    'Read' => (
      running ? 'Reading' : 'Read',
      target.isEmpty ? 'a file' : target,
    ),
    'Write' => (
      running ? 'Writing' : 'Wrote',
      target.isEmpty ? 'a file' : target,
    ),
    'Edit' => (
      running ? 'Editing' : 'Edited',
      target.isEmpty ? 'a file' : target,
    ),
    'Search' => (
      running ? 'Searching' : 'Searched',
      target.isEmpty ? 'the workspace' : target,
    ),
    _ => (running ? 'Running' : 'Finished', what),
  };
  return '$verb $object.';
}

String _recentActions(List<WorkStep> tools) {
  final actions = tools.map(_action).toSet().take(3);
  return actions.toList().reversed.join(' ');
}

(String, String)? _recentOutput(List<WorkStep> tools) {
  for (final tool in tools.take(8)) {
    final raw = tool.output?.excerpt;
    if (raw == null) continue;
    final text = raw.trim();
    if (text.isEmpty || text.startsWith('{') || text.startsWith('[{')) continue;
    final lines = text
        .split('\n')
        .map((line) => line.trimRight())
        .where(
          (line) =>
              line.trim().isNotEmpty &&
              !line.contains('[Sensitive value hidden]') &&
              !line.contains('\u001b') &&
              line.length <= 420,
        )
        .toList();
    if (lines.isEmpty) continue;
    final excerpt = lines
        .skip(lines.length > 5 ? lines.length - 5 : 0)
        .join('\n');
    final source = tool.target.isEmpty ? _toolName(tool.name) : tool.target;
    return (
      '${tool.state == WorkStepState.failed ? 'Error' : 'Output'} · $source',
      '${lines.length > 5 ? "…\n" : ""}$excerpt${tool.output!.truncated ? "…" : ""}',
    );
  }
  return null;
}

// Render common board formatting locally. Do not fetch images or interpret
// inline HTML, commands or links from a worker's message.
class _Prose extends StatelessWidget {
  final String value;
  const _Prose(this.value);
  static final _markup = RegExp(
    r'^#{1,6} |^\s*[-*] |\*\*|^\x60\x60\x60|\x60[^\x60\n]+\x60',
    multiLine: true,
  );
  static final _inline = RegExp(r'\*\*([^*\n]+)\*\*|\x60([^\x60\n]+)\x60');
  static const code = TextStyle(
    fontFamily: 'monospace',
    fontSize: 13.5,
    color: sky,
    backgroundColor: panel,
  );
  static const body = TextStyle(fontSize: 15, height: 1.55, color: ink);

  @override
  Widget build(BuildContext context) {
    if (!_markup.hasMatch(value)) return SelectableText(value, style: body);
    final pieces = <InlineSpan>[];
    bool fenced = false;
    for (var line in value.split('\n')) {
      if (line.startsWith('```')) {
        fenced = !fenced;
        continue;
      }
      if (pieces.isNotEmpty) pieces.add(const TextSpan(text: '\n'));
      if (fenced) {
        pieces.add(TextSpan(text: line, style: code));
        continue;
      }
      final title = RegExp(r'^#{1,6}\s+').firstMatch(line);
      if (title != null) line = line.substring(title.end);
      line = line.replaceFirstMapped(
        RegExp(r'^(\s*)[-*] '),
        (m) => '${m[1]}•  ',
      );
      final spans = <InlineSpan>[];
      var start = 0;
      for (final match in _inline.allMatches(line)) {
        if (match.start > start) {
          spans.add(TextSpan(text: line.substring(start, match.start)));
        }
        spans.add(
          TextSpan(
            text: match[1] ?? match[2],
            style: match[1] != null
                ? const TextStyle(fontWeight: FontWeight.w700)
                : code,
          ),
        );
        start = match.end;
      }
      spans.add(TextSpan(text: line.substring(start)));
      pieces.add(
        TextSpan(
          children: spans,
          style: title == null
              ? null
              : const TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
        ),
      );
    }
    return SelectableText.rich(TextSpan(children: pieces), style: body);
  }
}

class _BoardPost extends StatelessWidget {
  final BoardEntry entry;
  const _BoardPost(this.entry);

  @override
  Widget build(BuildContext context) {
    final (label, icon, color) = switch (entry.kind) {
      BoardKind.comment => ('Comment', Icons.chat_bubble_outline_rounded, sky),
      BoardKind.result => ('Result', Icons.check_circle_outline_rounded, mint),
      BoardKind.response => ('Worker reply', Icons.reply_rounded, iris),
      BoardKind.summary => ('Run summary', Icons.notes_rounded, iris),
      BoardKind.blocked => (
        'Blocked',
        Icons.pause_circle_outline_rounded,
        amber,
      ),
      BoardKind.changes => (
        'Changes requested',
        Icons.edit_note_rounded,
        amber,
      ),
      BoardKind.review => (
        'Ready for review',
        Icons.rate_review_outlined,
        mint,
      ),
      BoardKind.scheduled => ('Scheduled', Icons.schedule_rounded, iris),
      BoardKind.error => ('Run error', Icons.error_outline_rounded, amber),
    };
    final date = entry.time?.toLocal();
    final loc = MaterialLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, color: color, size: 15),
                  const SizedBox(width: 6),
                  Text(
                    label,
                    style: caption.copyWith(
                      color: color,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              if (entry.previous) const Text('Earlier run', style: caption),
              if (entry.author.isNotEmpty)
                Text(entry.author, style: caption.copyWith(color: ink)),
              if (date != null)
                Text(
                  '${loc.formatMediumDate(date)} · ${TimeOfDay.fromDateTime(date).format(context)}',
                  style: caption,
                ),
            ],
          ),
          const SizedBox(height: 8),
          _Prose(entry.text),
        ],
      ),
    );
  }
}

class _Steps extends StatefulWidget {
  final Server server;
  final WorkItem item;
  final bool live, archived, brief;
  final _Work work;
  final ValueChanged<WorkStep?> onTool;
  const _Steps({
    required this.archived,
    required this.work,
    required this.brief,
    required this.onTool,
    required this.server,
    required this.item,
    required this.live,
  });
  @override
  State<_Steps> createState() => _StepsState();
}

class _StepsState extends State<_Steps> with WidgetsBindingObserver {
  bool visible = true;
  final feed = WorkFeed();
  WorkDetails? details;
  List<BoardEntry> posts = const [];
  List<BoardEntry>? pinnedPosts;
  bool boardOffline = false;
  DateTime? lastBoardRead;
  int boardRevision = 0, pinnedBoardRevision = 0;
  bool fetching = false, failed = false, finalReadPending = false;

  // Archive pages load independently of the live socket and saved messages.
  // Never send this request from a sidebar preview.
  NativeHistory archive = const NativeHistory([], [], null);
  NativeHistory? pinnedArchive;
  bool readingArchive = false, archiveFailed = false, archiveAbsent = false;
  bool readingOlder = false, replaying = false;
  int archiveRevision = 0, pinnedArchiveRevision = 0;

  Future<void> readArchive() async {
    if (!mounted || !visible || readingArchive || archiveAbsent) return;
    if (widget.item.kind != 'managed' && !widget.archived && !feed.gap) return;
    setState(() {
      readingArchive = true;
      archiveFailed = false;
    });
    final calls = <String, WorkStep>{};
    final messages = <String>[];
    int? before;
    try {
      do {
        final page = await NativeHistory.page(
          widget.server.api,
          widget.item,
          before,
        );
        if (!mounted || !visible) return;
        for (final tool in page.tools) {
          calls.putIfAbsent(tool.key, () => tool);
        }
        messages.addAll(page.messages);
        before = page.before;
        if (before == null ||
            archive.tools.length < calls.length ||
            archive.messages.length < messages.length) {
          setState(() {
            archive = NativeHistory(
              calls.values.toList(),
              messages.reversed.toList(),
              before,
            );
            archiveRevision++;
          });
        }
        if (before != null) await Future<void>.delayed(Duration.zero);
      } while (before != null && mounted && visible);
    } catch (error) {
      if (!mounted) return;
      if (error is Problem && const [401, 403, 404, 405].contains(error.code)) {
        archiveAbsent = true;
        archive = const NativeHistory([], [], null);
        pinnedArchive = null;
      } else {
        archiveFailed = true;
      }
    } finally {
      if (mounted) setState(() => readingArchive = false);
    }
  }

  int reads = 0;
  bool expanded = false;

  bool loading = true, unavailable = false, polling = false;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    scroll.addListener(position);
    WidgetsBinding.instance.addObserver(this);
    unawaited(history());
    unawaited(readArchive());
    if (!widget.archived) {
      unawaited(poll());
    } else {
      loading = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final show = _visible(state);
    if (show == visible) return;
    visible = show;
    timer?.cancel();
    if (show && widget.live) unawaited(poll());
    if (show && (finalReadPending || details?.head == null)) {
      unawaited(history());
    }
    if (show && (archive.before != null || feed.gap)) unawaited(readArchive());
  }

  Future<void> history() async {
    if (fetching || !visible) return;
    finalReadPending = false;
    fetching = true;
    try {
      final rows = await WorkDetails.load(
        widget.server.api,
        widget.item,
        previous: details,
        active: () => mounted && visible,
        onPage: (partial) {
          if (!mounted) return;
          setState(() {
            readingOlder = true;
            if (details == null || details!.head == null) details = partial;
          });
        },
      );
      if (!visible) {
        finalReadPending = true;
        return;
      }
      if (mounted) {
        setState(() {
          if (details?.board?.id != rows.board?.id ||
              details?.board?.slug != rows.board?.slug) {
            posts = const [];
            lastBoardRead = null;
            boardOffline = false;
          }
          details = rows;
          failed = false;
        });
        final link = rows.board;
        if (link != null &&
            (!widget.live ||
                lastBoardRead == null ||
                DateTime.now().difference(lastBoardRead!).inSeconds >= 18)) {
          lastBoardRead = DateTime.now();
          try {
            final list = await link.load(widget.server.api, widget.item);
            if (!mounted) return;
            setState(() {
              if (list.length != posts.length ||
                  list.indexed.any(
                    (pair) => pair.$2.text != posts[pair.$1].text,
                  )) {
                boardRevision++;
              }
              posts = list;
              boardOffline = false;
            });
          } catch (e) {
            if (!mounted) return;
            setState(() {
              if (e is FormatException ||
                  e is Problem && const [401, 403, 404].contains(e.code)) {
                posts = const [];
                pinnedPosts = const [];
              }
              boardOffline = true;
            });
          }
        }
      }
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      fetching = false;
      if (mounted && readingOlder) setState(() => readingOlder = false);
      if (mounted && finalReadPending) unawaited(history());
    }
  }

  Future<void> poll() async {
    if (polling || !visible) return;
    polling = true;
    bool changed = true;
    try {
      final previousRequests = feed.needsInput, previousGap = feed.gap;
      final item = widget.item;
      final rpc = await widget.server.gateway();
      if (!mounted) return;
      final previous = feed.steps.firstOrNull;
      final revision = feed.chatRevision;
      await feed.read(
        item,
        (args) async {
          if (!mounted || !visible) throw StateError('Closed');
          return rpc.call('session.events.since', item.profile, args);
        },
        onRecent: () {
          if (mounted) {
            setState(() {
              loading = false;
              replaying = true;
            });
          }
        },
      );
      if (mounted &&
          !previousGap &&
          feed.gap &&
          !readingArchive &&
          archive.tools.isEmpty) {
        unawaited(readArchive());
      }
      if (mounted &&
          widget.live &&
          (++reads % 24 == 0 ||
              (previous != null &&
                  previous != feed.steps.firstOrNull &&
                  feed.steps.firstOrNull?.state == WorkStepState.update))) {
        unawaited(history());
      }
      if (mounted && widget.live) widget.onTool(feed.latestTool);
      changed =
          loading ||
          unavailable ||
          previous != feed.steps.firstOrNull ||
          previousRequests != feed.needsInput ||
          revision != feed.chatRevision ||
          previousGap != feed.gap;
      unavailable = false;
    } catch (_) {
      if (mounted && unavailable && widget.live) unawaited(history());
      unavailable = true;
    } finally {
      polling = false;
      if (mounted && replaying) setState(() => replaying = false);
    }
    if (!mounted) return;
    if (changed) {
      setState(() => loading = false);
    }
    if (widget.live && visible) {
      timer = Timer(Duration(seconds: unavailable ? 12 : 1), poll);
    }
  }

  @override
  void didUpdateWidget(_Steps oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.brief != oldWidget.brief) {
      pinned = null;
      pinnedDetails = null;
      pinnedMessages = null;
      pinnedPosts = null;
      pinnedArchive = null;
    }
    if (oldWidget.live != widget.live) {
      timer?.cancel();
      unawaited(poll());
      if (!widget.live) {
        unawaited(readArchive());
        finalReadPending = true;
        unawaited(history());
      }
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    scroll.dispose();
    super.dispose();
  }

  // Freeze just the displayed snapshot while reading older entries. Continue
  // polling into the live feed so returning to the top is instantaneous.
  final scroll = ScrollController(keepScrollOffset: false);
  List<WorkStep>? pinned;
  WorkDetails? pinnedDetails;
  List<String>? pinnedMessages;
  int pinnedRevision = 0;
  bool get newer =>
      pinned != null &&
      (archiveRevision != pinnedArchiveRevision ||
          boardRevision != pinnedBoardRevision ||
          feed.chatRevision != pinnedRevision ||
          feed.steps.firstOrNull != pinned!.firstOrNull ||
          details?.reply != pinnedDetails?.reply ||
          details?.tools.length != pinnedDetails?.tools.length ||
          details?.earlier.length != pinnedDetails?.earlier.length ||
          details?.tools.firstOrNull?.key !=
              pinnedDetails?.tools.firstOrNull?.key);

  void position() {
    if (!scroll.hasClients) return;
    if (scroll.offset > 48 && pinned == null) {
      pinned = List.of(feed.steps);
      pinnedDetails = details;
      pinnedMessages = feed.messages(details);
      pinnedRevision = feed.chatRevision;
      pinnedPosts = posts;
      pinnedArchive = archive;
      pinnedArchiveRevision = archiveRevision;
      pinnedBoardRevision = boardRevision;
    } else if (scroll.offset <= 0 && pinned != null) {
      setState(() {
        pinned = null;
        pinnedDetails = null;
        pinnedMessages = null;
        pinnedPosts = null;
        pinnedArchive = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final events = pinned ?? feed.steps;
    final info = pinned == null ? details : pinnedDetails;
    final retained = pinnedArchive ?? archive;
    final saved = [...retained.tools, ...?info?.tools];
    final indexed = {
      for (final s in saved.reversed)
        if (s.key.isNotEmpty) s.key: s,
    };
    final keys = {
      for (final e in events)
        if (e.key.isNotEmpty) e.key,
    };
    final liveSteps = [
      for (final e in events)
        if (e.state != WorkStepState.update) e.withHistory(indexed[e.key]),
    ];
    // A provider can reuse a call id on a later turn. Only the newest
    // occurrence belongs to the live row. Preserve earlier occurrences.
    final recorded = [
      for (final s in saved)
        if (!keys.contains(s.key) || !identical(indexed[s.key], s)) s,
    ];
    final tools = [...liveSteps, ...recorded];
    Key keyFor(WorkStep step) =>
        step.sequence == null &&
            step.key.isNotEmpty &&
            !identical(indexed[step.key], step)
        ? ObjectKey(step)
        : step.key.isNotEmpty
        ? ValueKey(step.key)
        : step.sequence != null
        ? ValueKey(step.sequence)
        : ObjectKey(step);
    final positions = {for (final (i, step) in tools.indexed) keyFor(step): i};
    final w = widget.work;
    final report = w.report;
    final item = widget.item;
    final status = report?.status ?? '';
    final wait = RegExp(
      r'waiting for provider response \((\d+)s',
      caseSensitive: false,
    ).firstMatch(status);
    final update = events.firstOrNull;
    final waitingForInput = widget.live && (feed.needsInput || item.waiting);
    final inset = _split(context) ? 24.0 : 16.0;
    final padding = EdgeInsets.fromLTRB(inset, 16, inset, 36);
    final meta = [
      item.category,
      if (report != null && report.source.isNotEmpty) report.source,
      if (report?.model.isNotEmpty == true)
        report!.model
      else if (item.model.isNotEmpty)
        item.model,
      if ((report?.tools ?? 0) > 0) '${report!.tools} tool calls',
      if ((report?.calls ?? 0) > 0) '${report!.calls} API calls',
    ].join('  ·  ');
    final retry = TextButton.icon(
      onPressed: history,
      icon: const Icon(Icons.refresh),
      label: const Text('Retry task details'),
    );
    if (widget.brief) {
      return ListView(
        key: const ValueKey('brief'),
        primary: false,
        padding: padding,
        children: [
          Text(meta, style: caption),
          const SizedBox(height: 18),
          if (info == null && !failed) const LinearProgressIndicator(),
          if (failed) retry,
          if (w.missing)
            const Text('Couldn’t refresh session details.', style: caption),
          if (info != null) ...[
            if (info.request.isEmpty)
              const Text('No saved request.', style: caption)
            else
              message('Latest request', info.request),
            if (info.reply.isNotEmpty)
              message('Latest agent update', info.reply),
          ],
          if (status.isNotEmpty)
            Text(
              [
                status,
                if (report?.lastReport != null) _age(report!.lastReport!),
              ].join('  ·  '),
              style: caption,
            ),
        ],
      );
    }
    final noTools = tools.isEmpty;
    final chat = pinnedMessages ?? feed.messages(info);
    final existing = chat.toSet();
    final messages = [
      for (final text in retained.messages)
        if (!existing.contains(text)) text,
      ...chat,
    ];
    final showCommands = expanded && !noTools;
    final board = pinnedPosts ?? posts;
    final boardTexts = board.map((entry) => entry.text).toSet();
    final boardUpdates = board
        .where(
          (entry) =>
              entry.kind == BoardKind.comment || !messages.contains(entry.text),
        )
        .toList();
    final notes = <String, String>{};
    for (final step in tools.reversed) {
      if (step.note.isNotEmpty &&
          !messages.contains(step.note) &&
          !boardTexts.contains(step.note)) {
        notes[step.note] = switch (step.state) {
          WorkStepState.failed => 'Task update · failed',
          WorkStepState.started => 'Task update · sending',
          _ => 'Task update',
        };
      }
    }
    final notices = <Widget>[
      for (final entry in notes.entries) message(entry.value, entry.key),
      if (!noTools && !showCommands && messages.isEmpty && notes.isEmpty) ...[
        message('Tool activity', _recentActions(tools)),
        if (board.isEmpty)
          if (_recentOutput(tools) case (final label, final output))
            message(label, output),
      ],
      if (info?.board != null &&
          board.isEmpty &&
          messages.isEmpty &&
          notes.isEmpty &&
          !showCommands &&
          info!.request.contains('\n\n'))
        message(
          'Assignment',
          info.request.substring(info.request.indexOf('\n\n') + 2),
        ),
      if (boardUpdates.isNotEmpty) ...[
        Row(
          children: [
            Text(
              'Kanban',
              style: caption.copyWith(
                fontWeight: FontWeight.w600,
                letterSpacing: .35,
              ),
            ),
            const SizedBox(width: 10),
            const Expanded(child: Divider()),
            if (info?.board?.slug.isNotEmpty == true) ...[
              const SizedBox(width: 10),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width * .32,
                ),
                child: Text(
                  info!.board!.slug,
                  textAlign: TextAlign.end,
                  overflow: TextOverflow.ellipsis,
                  style: caption,
                ),
              ),
            ],
          ],
        ),
        for (final entry in boardUpdates) _BoardPost(entry),
      ],
      if (boardOffline)
        Text(
          board.isEmpty
              ? 'Kanban updates unavailable.'
              : 'Showing the last Kanban updates.',
          style: caption,
        ),
      if (loading && noTools && messages.isEmpty && board.isEmpty)
        const LinearProgressIndicator(minHeight: 2),
      if (waitingForInput)
        const Text(
          'Waiting for input in Hermes',
          style: TextStyle(color: amber),
        ),
      if (unavailable && !widget.archived)
        const Text('Live steps unavailable for this session.', style: caption),
      if (failed) retry,
      if (noTools &&
          board.isEmpty &&
          info?.board == null &&
          messages.isEmpty &&
          !loading &&
          !unavailable &&
          !waitingForInput)
        Text(
          wait != null && widget.live
              ? 'Waiting for provider · ${_duration(int.tryParse(wait[1]!) ?? 0)}'
              : widget.live && update != null && update.name != 'Turn started'
              ? update.name
              : widget.live
              ? 'Waiting for the first update…'
              : 'No saved messages',
          style: caption,
        ),
      if (info != null && info.earlier.isNotEmpty) ...[
        const Divider(),
        const Text('Earlier conversation · newest first', style: caption),
        for (final (user, text) in info.earlier)
          message(user ? 'Request' : 'Reply', text),
      ],
      if (archiveFailed)
        TextButton.icon(
          onPressed: readArchive,
          icon: const Icon(Icons.refresh),
          label: const Text('Retry earlier activity'),
        )
      else if (feed.gap &&
          showCommands &&
          !replaying &&
          !readingArchive &&
          !readingOlder)
        const Text(
          'Showing retained commands. Hermes may have expired older live events.',
          style: caption,
        ),
    ];
    final toolCount = showCommands ? tools.length : 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (readingOlder || readingArchive || replaying)
          Padding(
            padding: EdgeInsets.symmetric(horizontal: inset, vertical: 4),
            child: const Text('Loading earlier activity…', style: caption),
          ),
        if (!noTools)
          _CommandSummary(
            steps: tools,
            expanded: showCommands,
            inset: inset,
            toggle: () {
              if (scroll.hasClients) scroll.jumpTo(0);
              setState(() => expanded = !expanded);
            },
          ),
        Expanded(
          child: Stack(
            children: [
              ListView.builder(
                key: const ValueKey('steps'),
                controller: scroll,
                padding: padding,
                itemCount: toolCount + messages.length + notices.length,
                findChildIndexCallback: (key) =>
                    showCommands ? positions[key] : null,
                itemBuilder: (context, i) {
                  if (i < toolCount) {
                    final step = tools[i];
                    return _ToolRow(
                      key: keyFor(step),
                      server: widget.server,
                      item: item,
                      step: step,
                    );
                  }
                  final messageIndex = i - toolCount;
                  if (messageIndex < messages.length) {
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 18),
                      child: _Prose(messages[messageIndex]),
                    );
                  }
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: notices[messageIndex - messages.length],
                  );
                },
              ),
              if (newer)
                Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: FilledButton.icon(
                      onPressed: () => scroll.jumpTo(0),
                      icon: const Icon(Icons.arrow_upward, size: 17),
                      label: const Text('New activity'),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget message(String label, String body) => Padding(
    padding: const EdgeInsets.only(bottom: 20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: caption.copyWith(color: iris, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        if (label.startsWith('Output ·') || label.startsWith('Error ·'))
          SelectableText(
            body,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              height: 1.55,
            ),
          )
        else
          _Prose(body),
      ],
    ),
  );
}

class _CommandSummary extends StatelessWidget {
  final List<WorkStep> steps;
  final bool expanded;
  final double inset;
  final VoidCallback toggle;
  const _CommandSummary({
    required this.steps,
    required this.expanded,
    required this.inset,
    required this.toggle,
  });

  @override
  Widget build(BuildContext context) {
    final active = steps.where((s) => s.state == WorkStepState.started);
    final errors = steps.where((s) => s.state == WorkStepState.failed).length;
    final latest = active.firstOrNull ?? steps.first;
    final detail = latest.target.isEmpty
        ? _toolName(latest.name)
        : latest.target;
    return Semantics(
      button: true,
      expanded: expanded,
      child: InkWell(
        key: const ValueKey('activity-commands'),
        onTap: toggle,
        child: Padding(
          padding: EdgeInsets.fromLTRB(inset - 5, 0, inset, 0),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 46),
            child: Row(
              children: [
                AnimatedRotation(
                  turns: expanded ? 0.25 : 0,
                  duration: const Duration(milliseconds: 150),
                  child: const Icon(
                    Icons.chevron_right_rounded,
                    size: 21,
                    color: muted,
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  steps.length == 1 ? '1 command' : '${steps.length} commands',
                  style: caption.copyWith(
                    color: expanded ? iris : ink,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: caption.copyWith(
                      fontSize: 12,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
                if (errors > 0) ...[
                  const SizedBox(width: 8),
                  Text(
                    '$errors failed',
                    style: caption.copyWith(color: amber, fontSize: 12),
                  ),
                ],
                if (active.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Icon(
                    Icons.circle,
                    size: 7,
                    color: mint,
                    semanticLabel: '${active.length} running',
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ToolRow extends StatefulWidget {
  final WorkStep step;
  final WorkItem item;
  final Server server;
  const _ToolRow({
    super.key,
    required this.step,
    required this.item,
    required this.server,
  });
  @override
  State<_ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<_ToolRow> {
  bool loading = false, failed = false;
  ToolText? full;

  Future<void> read() async {
    if (loading || widget.server.locked || widget.server.removed) return;
    setState(() {
      loading = true;
      failed = false;
    });
    try {
      full = await widget.step.readResult(widget.server.api, widget.item);
    } catch (_) {
      failed = true;
    }
    if (mounted) setState(() => loading = false);
  }

  @override
  Widget build(BuildContext context) {
    final step = widget.step;
    final name = _toolName(step.name);
    final (glyph, accent) = switch (name) {
      'Terminal' => (Icons.terminal_rounded, iris),
      'Read' => (Icons.description_outlined, sky),
      'Edit' || 'Write' => (Icons.edit_outlined, amber),
      'Search' || 'Find files' => (Icons.search_rounded, mint),
      _ => (Icons.build_outlined, iris),
    };
    final (label, color, icon) = switch (step.state) {
      WorkStepState.started => ('Running', mint, Icons.bolt_rounded),
      WorkStepState.failed => ('Failed', amber, Icons.error_outline_rounded),
      WorkStepState.recorded => ('Saved', muted, Icons.history),
      _ => ('Completed', muted, Icons.done_rounded),
    };
    final output = full ?? step.output;
    final input = step.input;
    final running = step.state == WorkStepState.started;
    final error = step.state == WorkStepState.failed;
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(glyph, size: 16, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Tooltip(
                  message: step.name,
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: caption.copyWith(
                      color: ink,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 4),
              Text(
                [
                  label,
                  if (step.duration != null)
                    '${step.duration!.toStringAsFixed(1)}s',
                ].join(' · '),
                style: caption.copyWith(color: color, fontSize: 12),
              ),
            ],
          ),
          const SizedBox(height: 8),
          DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0xff0f1018),
              border: Border(
                left: BorderSide(
                  color: accent.withValues(alpha: .55),
                  width: 2,
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (input?.command case final cmd?) ...[
                  _CodeBlock(
                    label: 'Command',
                    data: ToolText(cmd, truncated: input!.truncated),
                    accent: accent,
                    command: true,
                  ),
                  if (input.parameters case final rest?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                      child: SelectableText(rest, style: caption),
                    ),
                ] else if (input != null)
                  _CodeBlock(label: 'Arguments', data: input, accent: accent),
                if (input != null) const Divider(height: 1, color: line),
                if (output != null)
                  _CodeBlock(
                    label: error ? 'Error' : 'Result',
                    data: output,
                    accent: error ? amber : mint,
                    output: true,
                  )
                else
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: Text(
                      running ? 'Awaiting a result…' : 'No result supplied',
                      style: caption,
                    ),
                  ),
                if (output?.truncated == true &&
                    full == null &&
                    step.resultId != null)
                  TextButton(
                    onPressed: loading ? null : read,
                    child: Text(
                      loading
                          ? 'Loading…'
                          : failed
                          ? 'Retry saved result'
                          : 'Load saved result',
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CodeBlock extends StatelessWidget {
  final String label;
  final ToolText data;
  final Color accent;
  final bool command, output;
  const _CodeBlock({
    required this.label,
    required this.data,
    required this.accent,
    this.command = false,
    this.output = false,
  });

  Future<void> copy(BuildContext context) async {
    String message;
    try {
      await Clipboard.setData(ClipboardData(text: data.display));
      message = '$label copied';
    } catch (_) {
      message = 'Couldn’t copy text';
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 1)),
      );
  }

  @override
  Widget build(BuildContext context) {
    final text = data.display;
    final style = TextStyle(
      fontFamily: 'monospace',
      fontSize: 13,
      height: 1.55,
      color: output ? const Color(0xffc2c7d9) : ink,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 3, 6, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  data.truncated ? '$label · partial' : label,
                  style: caption.copyWith(
                    color: accent,
                    fontWeight: FontWeight.w600,
                    fontSize: 12,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Copy ${label.toLowerCase()}',
                onPressed: () => copy(context),
                icon: const Icon(Icons.copy_rounded, size: 16, color: muted),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (command) ...[
                  Text(r'$', style: style.copyWith(color: iris)),
                  const SizedBox(width: 9),
                ],
                Expanded(
                  child: SelectableText.rich(
                    _highlight(text, command),
                    style: style,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// Color a limited set of shell tokens or diff lines. Text selection and
// copying always use the original masked payload, including whitespace.
final _shellToken = RegExp(
  r'''(?:^|(?<=\s))(?:(?:[\w./-]+)(?=\s|$)|"[^"\n]*"|'[^'\n]*'|&&|\|\||\|)''',
  multiLine: true,
);
final _diffLine = RegExp(r'^[+-][^\n]*', multiLine: true);

TextSpan _highlight(String text, bool command) {
  if (text.length > 16384) return TextSpan(text: text);
  final spans = <TextSpan>[];
  int cursor = 0;
  bool executable = true;
  for (final m in (command ? _shellToken : _diffLine).allMatches(text)) {
    if (spans.length >= 256) break;
    final token = m[0]!;
    Color? color;
    if (command) {
      final pipe = token == '&&' || token == '|' || token == '||';
      if (pipe) {
        color = iris;
      } else if (executable) {
        color = mint;
      } else if (token.startsWith('-')) {
        color = sky;
      } else if (token.startsWith('"') || token.startsWith("'")) {
        color = amber;
      }
      executable = pipe;
    } else {
      color = token.startsWith('+') ? mint : const Color(0xffffa4aa);
    }
    if (color == null) continue;
    if (m.start > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, m.start)));
    }
    spans.add(
      TextSpan(
        text: token,
        style: TextStyle(color: color),
      ),
    );
    cursor = m.end;
  }
  if (cursor < text.length) spans.add(TextSpan(text: text.substring(cursor)));
  return TextSpan(children: spans);
}
