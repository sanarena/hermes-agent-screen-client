import 'dart:async';

import 'package:flutter/material.dart';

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
  bool showRecent = false, loadingRecent = false;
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

class _ActivityViewState extends State<ActivityView>
    with WidgetsBindingObserver {
  late final monitors = [
    for (final e in widget.servers.entries)
      if (!e.key.direct) _Monitor(e.key, e.value),
  ];
  Timer? timer;
  _Work? expanded;
  bool onlyWaiting = false, visible = true;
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
      if (force && monitor.showRecent) unawaited(monitor.readRecent(update));
      unawaited(
        monitor.refresh(
          () => mounted && visible,
          update,
          force: force,
          selected: expanded,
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
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.sizeOf(context).width < 540 ? 14.0 : 26.0;
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        title: const Text('Hermes activity'),
        actions: [
          IconButton(
            tooltip: 'Refresh activity',
            onPressed: () => refresh(force: true),
            icon: const Icon(Icons.refresh),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 920),
            child: ListView(
              padding: EdgeInsets.fromLTRB(padding, 16, padding, 32),
              children: [
                const Text(
                  'Work reported by Hermes gateways. Select an item to see its latest steps.',
                  style: caption,
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        decoration: const InputDecoration(
                          hintText: 'Search activity',
                          prefixIcon: Icon(Icons.search),
                          isDense: true,
                        ),
                        onChanged: (s) =>
                            setState(() => query = s.trim().toLowerCase()),
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilterChip(
                      label: const Text('Needs input'),
                      selected: onlyWaiting,
                      onSelected: (v) => setState(() => onlyWaiting = v),
                    ),
                  ],
                ),
                for (final m in monitors) ...section(m),
                const SizedBox(height: 20),
                const Text(
                  'Updates every 8 seconds while open. A job may report multiple workers. Standalone runs and some scheduled work may be absent from the gateway report.',
                  style: caption,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Iterable<Widget> section(_Monitor m) sync* {
    bool match(_Work w) =>
        (!onlyWaiting || w.item.waiting) &&
        [
          m.label,
          w.item.category,
          w.title,
          w.item.tool,
          w.item.profile,
          m.server.names[w.item.profile],
          w.report?.source,
          w.report?.status,
        ].whereType<String>().join(' ').toLowerCase().contains(query);
    final rows = m.work.where(match).toList();
    final recent = m.recent
        .where(
          (w) =>
              match(w) &&
              !m.work.any(
                (active) => active.item.sessionKey == w.item.sessionKey,
              ),
        )
        .toList();
    final past = m.past.where(match).toList();
    yield Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 10),
      child: Row(
        children: [
          Icon(
            Icons.dns_outlined,
            color: m.error == null ? iris : amber,
            size: 19,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              children: [
                Text(m.label, style: heading),
                if (m.last != null)
                  Text(
                    '${m.error == null ? "${m.work.length} reported" : "Last check"}  ·  ${_age(m.last!)}',
                    style: caption,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (m.authorized && !onlyWaiting) {
      yield Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          TextButton.icon(
            icon: Icon(
              m.showRecent ? Icons.expand_less : Icons.history,
              size: 18,
            ),
            label: Text(
              m.showRecent ? 'Hide recent sessions' : 'Recent sessions',
            ),
            onPressed: () {
              setState(() => m.showRecent = !m.showRecent);
              if (m.showRecent) unawaited(m.readRecent(update));
            },
          ),
          if (m.showRecent && m.loadingRecent)
            const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      );
      if (m.showRecent) {
        if (m.recentError != null) yield Text(m.recentError!, style: caption);
        if (!m.loadingRecent && m.recentError == null && recent.isEmpty) {
          yield const Text(
            'No matching sessions in the latest 40.',
            style: caption,
          );
        }
        for (final w in recent) {
          yield tile(m, w);
        }
        yield const Padding(
          padding: EdgeInsets.symmetric(vertical: 10),
          child: Text('Live work', style: heading),
        );
      }
    }
    if (m.error != null) {
      yield Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(m.error!, style: caption.copyWith(color: amber)),
      );
    }
    if (m.last == null && m.error == null) {
      yield const LinearProgressIndicator();
    }
    if (m.last != null && m.error == null && rows.isEmpty) {
      yield ListTile(
        shape: outline(16),
        tileColor: panel,
        leading: const Icon(Icons.coffee_outlined),
        title: Text(
          m.work.isEmpty ? 'No active work reported' : 'No matching work',
        ),
      );
    }
    for (final w in rows) {
      yield tile(m, w);
    }
    if (past.isNotEmpty) {
      yield const Padding(
        padding: EdgeInsets.symmetric(vertical: 10),
        child: Text('No longer reported', style: caption),
      );
      for (final w in past) {
        yield tile(m, w);
      }
    }
  }

  Widget tile(_Monitor m, _Work w) {
    final item = w.item;
    final report = w.report;
    final open = expanded == w;
    final live = !w.archived && w.ended == null && m.error == null;
    final tool = w.lastTool;
    final color = !live
        ? muted
        : item.waiting
        ? amber
        : tool?.$1 == WorkStepState.failed
        ? amber
        : item.tool.isNotEmpty || tool != null
        ? mint
        : sky;
    final wait = report == null
        ? null
        : RegExp(r'waiting for provider response \((\d+)s, (\w+)\)')
              .firstMatch(report.status);
    final status = w.archived
        ? w.ended == null
              ? 'Saved session'
              : 'Session ended ${_age(w.ended!)}'
        : w.ended != null
        ? 'Left the work list ${_age(w.ended!)}'
        : !live
        ? 'Last known activity'
        : item.waiting
        ? 'Needs input'
        : item.tool.isNotEmpty
        ? 'Using ${item.tool}'
        : tool != null
        ? switch (tool.$1) {
            WorkStepState.started => 'Tool started · ${tool.$2}',
            WorkStepState.failed => 'Tool failed · ${tool.$2}',
            _ => 'Last tool · ${tool.$2}',
          }
        : wait != null
        ? 'Waiting for provider · ${_duration(int.tryParse(wait[1]!) ?? 0)}'
        : item.elapsed != null
        ? 'Running · ${_duration(item.elapsed!)}'
        : 'Running';
    final profile = m.server.names[item.profile] ?? item.profile;
    return Padding(
      key: ObjectKey(w),
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: panel,
        shape: outline(16, open ? iris : line),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: () => setState(() => expanded = open ? null : w),
              child: Padding(
                padding: const EdgeInsets.all(15),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          item.waiting
                              ? Icons.front_hand_outlined
                              : item.tool.isNotEmpty || tool != null
                              ? Icons.build_outlined
                              : Icons.monitor_heart_outlined,
                          size: 18,
                          color: color,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            status,
                            style: caption.copyWith(
                              color: color,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Icon(
                          open ? Icons.expand_less : Icons.expand_more,
                          color: muted,
                          size: 20,
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      w.title,
                      maxLines: open ? null : 2,
                      overflow: open ? null : TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      [
                        profile,
                        item.category,
                        if (report != null && report.source.isNotEmpty)
                          report.source,
                      ].join('  ·  '),
                      style: caption,
                    ),
                    if (!w.archived &&
                        tool == null &&
                        report != null &&
                        report.status.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        [
                          if (wait != null && wait[2] == 'first_event')
                            'No first response reported'
                          else
                            report.status,
                          if (report.lastReport != null)
                            _age(report.lastReport!),
                        ].join('  ·  '),
                        style: caption.copyWith(color: ink),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (open) ...[
              const Divider(height: 1, color: line),
              Padding(
                padding: const EdgeInsets.all(15),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (Navigator.canPop(context) &&
                        live &&
                        m.authorized &&
                        m.server.fresh &&
                        m.server.running.contains(item.profile))
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          icon: const Icon(Icons.visibility_outlined, size: 18),
                          onPressed: () =>
                              Navigator.pop(context, (m.server, item.profile)),
                          label: const Text('Watch profile screen'),
                        ),
                      ),
                    if (!item.hasSession)
                      const Text(
                        'Hermes did not link a session to this work item. No step history is available.',
                        style: caption,
                      )
                    else ...[
                      if (w.missing)
                        const Text(
                          'Couldn’t refresh session details.',
                          style: caption,
                        ),
                      if (report != null)
                        Text(
                          [
                            if (report.model.isNotEmpty ||
                                item.model.isNotEmpty)
                              report.model.isNotEmpty
                                  ? report.model
                                  : item.model,
                            if (report.tools != null &&
                                (report.tools! > 0 || tool == null))
                              '${report.tools} tool calls',
                            if (report.calls != null && report.calls! > 0)
                              '${report.calls} API calls',
                          ].join('  ·  '),
                          style: caption,
                        ),
                      const SizedBox(height: 10),
                      if (m.authorized)
                        _Steps(
                          server: m.server,
                          item: item,
                          live: live,
                          archived: w.archived,
                          onTool: (step) {
                            if (w.updateTool(step)) update();
                          },
                        ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Steps extends StatefulWidget {
  final Server server;
  final WorkItem item;
  final bool live, archived;
  final ValueChanged<WorkStep?> onTool;
  const _Steps({
    required this.archived,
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
  bool fetching = false, failed = false;
  bool showRequest = false, showReply = false;
  int reads = 0;
  bool expandAll = false;
  bool loading = true, unavailable = false, polling = false;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(history());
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
  }

  Future<void> history() async {
    if (fetching || !visible) return;
    fetching = true;
    try {
      final rows = await WorkDetails.load(widget.server.api, widget.item);
      if (mounted) {
        setState(() {
          details = rows;
          failed = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      fetching = false;
    }
  }

  Widget message(
    String heading,
    String body,
    bool expanded,
    VoidCallback toggle,
  ) {
    final long = body.length > 400 || '\n'.allMatches(body).length > 5;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            heading,
            style: caption.copyWith(color: iris, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          if (long && !expanded)
            Text(body, maxLines: 6, overflow: TextOverflow.ellipsis)
          else
            SelectableText(body, style: const TextStyle(height: 1.4)),
          if (long)
            TextButton(
              onPressed: toggle,
              child: Text(expanded ? 'Show less' : 'Show full text'),
            ),
        ],
      ),
    );
  }

  Future<void> poll() async {
    if (polling || !visible) return;
    polling = true;
    try {
      final item = widget.item;
      final rpc = await widget.server.gateway();
      if (!mounted) return;
      final previous = feed.steps.firstOrNull;
      await feed.read(item, (args) async {
        if (!mounted || !visible) throw StateError('Closed');
        return rpc.call('session.events.since', item.profile, args);
      });
      if (mounted &&
          widget.live &&
          (++reads % 24 == 0 ||
              (previous != null &&
                  previous != feed.steps.firstOrNull &&
                  feed.steps.firstOrNull?.state == WorkStepState.update))) {
        unawaited(history());
      }
      if (mounted && widget.live) widget.onTool(feed.latestTool);
      unavailable = false;
    } catch (_) {
      if (mounted && unavailable && widget.live) unawaited(history());
      unavailable = true;
    } finally {
      polling = false;
    }
    if (!mounted) return;
    setState(() => loading = false);
    if (widget.live && visible) {
      timer = Timer(Duration(seconds: unavailable ? 12 : 1), poll);
    }
  }

  @override
  void didUpdateWidget(_Steps oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.live != widget.live) {
      timer?.cancel();
      unawaited(poll());
      if (!widget.live) unawaited(history());
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final events = feed.steps;
    final saved = details?.tools ?? <WorkStep>[];
    final indexed = {
      for (final step in saved)
        if (step.key.isNotEmpty) step.key: step,
    };
    final recorded = saved
        .where(
          (s) =>
              s.key.isEmpty ||
              (identical(indexed[s.key], s) &&
                  !events.any((e) => e.key == s.key)),
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (details case final info?) ...[
          if (info.request.isNotEmpty)
            message(
              'Latest request',
              info.request,
              showRequest,
              () => setState(() => showRequest = !showRequest),
            )
          else
            const Text(
              'No request in the recent session history.',
              style: caption,
            ),
          if (info.reply.isNotEmpty)
            message(
              'Latest agent update',
              info.reply,
              showReply,
              () => setState(() => showReply = !showReply),
            ),
        ] else if (!failed)
          const Text('Loading task details…', style: caption),
        if (failed)
          TextButton.icon(
            onPressed: history,
            icon: const Icon(Icons.refresh),
            label: const Text('Retry task details'),
          ),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 10,
          children: [
            Text(
              widget.archived ? 'Saved activity' : 'Latest steps',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            if (widget.live ||
                saved.isNotEmpty ||
                events.any((e) => e.state != WorkStepState.update))
              TextButton.icon(
                icon: Icon(
                  expandAll ? Icons.unfold_less : Icons.unfold_more,
                  size: 17,
                ),
                label: Text(expandAll ? 'Collapse tools' : 'Expand tools'),
                onPressed: () => setState(() => expandAll = !expandAll),
              ),
          ],
        ),
        if (expandAll)
          const Text(
            'Tool inputs and results can contain private text.',
            style: caption,
          ),
        if (loading) const LinearProgressIndicator(),
        if (unavailable)
          const Text(
            'Live steps unavailable for this session.',
            style: caption,
          ),
        if (feed.gap)
          const Text('Some earlier events are unavailable.', style: caption),
        if (feed.needsInput && widget.live)
          const Text(
            'Waiting for input in Hermes',
            style: TextStyle(color: amber),
          ),
        for (final step in events) stepRow(step.withHistory(indexed[step.key])),
        if (recorded.isNotEmpty) ...[
          const SizedBox(height: 12),
          const Text('Recent saved tool calls', style: caption),
          for (final step in recorded) stepRow(step),
        ],
        if (!loading &&
            details != null &&
            recorded.isEmpty &&
            !events.any((e) => e.state != WorkStepState.update))
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text(
              'Hermes hasn’t reported any tool calls for this turn. Tools run inside an external provider may be invisible here.',
              style: caption,
            ),
          ),
      ],
    );
  }

  Widget stepRow(WorkStep step) => _ToolRow(
    key: step.state == WorkStepState.update
        ? null
        : step.key.isNotEmpty
        ? ValueKey(step.key)
        : step.sequence != null
        ? ValueKey(step.sequence)
        : ObjectKey(step),
    server: widget.server,
    item: widget.item,
    step: step,
    expanded: expandAll,
  );
}

class _ToolRow extends StatefulWidget {
  final WorkStep step;
  final bool expanded;
  final WorkItem item;
  final Server server;
  const _ToolRow({
    super.key,
    required this.step,
    required this.expanded,
    required this.item,
    required this.server,
  });
  @override
  State<_ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<_ToolRow> {
  late bool open = widget.expanded;
  bool loading = false, failed = false;
  ToolText? full;

  @override
  void didUpdateWidget(_ToolRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.expanded != widget.expanded) open = widget.expanded;
  }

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
    final (icon, color, label) = switch (step.state) {
      WorkStepState.started => (Icons.build_outlined, sky, 'Started'),
      WorkStepState.completed => (
        Icons.check_circle_outline,
        mint,
        'Completed',
      ),
      WorkStepState.failed => (Icons.error_outline, amber, 'Failed'),
      WorkStepState.recorded => (Icons.history, muted, 'Saved'),
      WorkStepState.update => (Icons.chat_bubble_outline, iris, ''),
    };
    final isTool = step.state != WorkStepState.update;
    final output = full ?? step.output;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Material(
        color: isTool ? bg : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: isTool ? () => setState(() => open = !open) : null,
              child: Padding(
                padding: EdgeInsets.all(isTool ? 10 : 4),
                child: Row(
                  children: [
                    Icon(icon, size: 17, color: color),
                    const SizedBox(width: 8),
                    Expanded(child: Text(step.description)),
                    if (isTool) ...[
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          [
                            label,
                            if (step.duration != null)
                              '${step.duration!.toStringAsFixed(1)}s',
                          ].join(' · '),
                          style: caption.copyWith(color: color),
                        ),
                      ),
                      Icon(
                        open ? Icons.expand_less : Icons.expand_more,
                        color: muted,
                        size: 18,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (open && isTool)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (step.input case final input?)
                      _Payload('Arguments', input),
                    if (output != null)
                      _Payload('Result', output)
                    else
                      Text(
                        step.state == WorkStepState.started
                            ? 'Awaiting a result from Hermes…'
                            : 'No result supplied by Hermes.',
                        style: caption,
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
      ),
    );
  }
}

class _Payload extends StatelessWidget {
  final String label;
  final ToolText data;
  const _Payload(this.label, this.data);

  @override
  Widget build(BuildContext context) {
    const code = TextStyle(
      fontFamily: 'monospace',
      fontSize: 13,
      height: 1.45,
      color: ink,
    );
    final text = data.text;
    final long = text.length > 800 || '\n'.allMatches(text).length >= 8;
    final heading = data.truncated ? '$label · partial' : label;
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(heading, style: caption.copyWith(color: iris)),
          const SizedBox(height: 4),
          if (!long)
            SelectableText(text, style: code)
          else ...[
            Text(
              text.substring(0, text.length.clamp(0, 800)),
              maxLines: 8,
              overflow: TextOverflow.ellipsis,
              style: code,
            ),
            TextButton.icon(
              icon: const Icon(Icons.open_in_full, size: 16),
              label: const Text('Inspect text'),
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => Scaffold(
                      backgroundColor: bg,
                      appBar: AppBar(title: Text(heading)),
                      body: SafeArea(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(18),
                          child: SelectableText(text, style: code),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}
