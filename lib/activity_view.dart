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
  bool missing = false;
  _Work(this.item);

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
  DateTime? last;
  String? error;
  bool busy = false, loadingReports = false, unsupported = false;
  bool get authorized => !server.removed && !server.locked;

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
    final live = w.ended == null && m.error == null;
    final color = !live
        ? muted
        : item.waiting
        ? amber
        : item.tool.isNotEmpty
        ? mint
        : sky;
    final status = w.ended != null
        ? 'Left the work list ${_age(w.ended!)}'
        : !live
        ? 'Last known activity'
        : item.waiting
        ? 'Needs input'
        : item.tool.isNotEmpty
        ? 'Using ${item.tool}'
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
                              : item.tool.isNotEmpty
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
                    if (report != null && report.status.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        [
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
                            if (report.tools != null)
                              '${report.tools} tool calls',
                            if (report.calls != null)
                              '${report.calls} API calls',
                          ].join('  ·  '),
                          style: caption,
                        ),
                      const SizedBox(height: 10),
                      if (m.authorized)
                        _Steps(server: m.server, item: item, live: live),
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
  final bool live;
  const _Steps({required this.server, required this.item, required this.live});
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
  bool loading = true, unavailable = false, polling = false;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(history());
    unawaited(poll());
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
          (++reads % 12 == 0 ||
              (previous != null &&
                  previous != feed.steps.firstOrNull &&
                  feed.steps.firstOrNull?.state == WorkStepState.update))) {
        unawaited(history());
      }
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
      timer = Timer(Duration(seconds: unavailable ? 12 : 2), poll);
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
    final recorded = saved
        .where((s) => s.key.isEmpty || !events.any((e) => e.key == s.key))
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
        const Text(
          'Latest steps',
          style: TextStyle(fontWeight: FontWeight.w600),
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
        for (final step in events) stepRow(step),
        if (recorded.isNotEmpty) ...[
          const SizedBox(height: 12),
          const Text('Recent saved tool calls', style: caption),
          for (final step in recorded) stepRow(step),
        ],
        if (!loading &&
            recorded.isEmpty &&
            !events.any((e) => e.state != WorkStepState.update))
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('No recent tool calls reported.', style: caption),
          ),
      ],
    );
  }

  Widget stepRow(WorkStep step) {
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
    return Padding(
      padding: const EdgeInsets.only(top: 9),
      child: Row(
        children: [
          Icon(icon, size: 17, color: color),
          const SizedBox(width: 9),
          Expanded(child: Text(step.description)),
          if (label.isNotEmpty)
            Text(
              [
                label,
                if (step.duration != null)
                  '${step.duration!.toStringAsFixed(1)}s',
              ].join(' · '),
              style: caption.copyWith(color: color),
            ),
        ],
      ),
    );
  }
}
