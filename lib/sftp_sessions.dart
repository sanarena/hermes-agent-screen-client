part of 'sftp_browser.dart';

const _bus = MethodChannel('dev.hermesscreens/sftp-sessions');
final _browsers = <String, _SftpBrowserState>{};
final _jobs = ValueNotifier<Map<String, List<Map>>>({});
final _shared = ValueNotifier<Map?>(null);

void _notice(Map data) {
  final id = data['owner'] as String;
  if (data.containsKey('jobs')) {
    final list = (data['jobs'] as List).cast<Map>();
    final all = {..._jobs.value};
    if (list.isEmpty) {
      all.remove(id);
    } else {
      all[id] = list;
    }
    _jobs.value = all;
  }
  if (data.containsKey('offer')) {
    for (final browser in _browsers.values) {
      if (browser.owner != id) browser.clipboard.clear();
    }
    _shared.value = data['offer'] as Map?;
  }
  if (data['closed'] == true && _shared.value?['owner'] == id) {
    _shared.value = null;
  }
}

Future<Object?> _busCall(String method, Map data) async {
  if (!Platform.isMacOS) return null;
  try {
    final call = _bus.invokeMethod<Object?>(method, data);
    return method == 'request'
        ? await call.timeout(const Duration(seconds: 60))
        : await call;
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
}

Future<Object?> _request(Map data) async {
  final browser = _browsers[data['owner']];
  if (browser != null) return browser.answer(data);
  return _busCall('request', data);
}

extension _Sessions on _SftpBrowserState {
  void join() {
    _browsers[owner] = this;
    queue = SftpQueue(() => sftp!, publishJobs);
    if (Platform.isMacOS) {
      _bus.setMethodCallHandler((call) async {
        final data = call.arguments as Map;
        if (call.method == 'save') {
          final editor = _currentPreview;
          if (editor != null &&
              editor.editing &&
              editor.dirty &&
              editor.external == null &&
              editor.mounted &&
              editor.focus.hasFocus) {
            await editor.save();
          }
          return true;
        }
        if (call.method == 'notice') {
          _notice(data);
          return null;
        }
        final browser = _browsers[data['owner']];
        if (call.method == 'key' &&
            browser != null &&
            browser.focus.hasPrimaryFocus &&
            browser.canDrop &&
            !browser.draggingItems &&
            browser.marquee == null) {
          final key = LogicalKeyboardKey.findKeyByKeyId(
            (data['key'] as String).codeUnitAt(0),
          );
          if (key != null) {
            browser.dispatchKey(key, true, data['shift'] == true);
          }
          return true;
        }
        if (call.method == 'request' && browser != null) {
          return browser.answer(data);
        }
        if (call.method == 'drag' && _receiver?.canDrop == true) {
          await _receiver!.importOffer(data, _receiver!.path);
          return true;
        }
        return null;
      });
      unawaited(_busCall('join', {'owner': owner}));
    }
    if (widget.profile != null) unawaited(readPins());
  }

  void leave() {
    queue.close();
    _browsers.remove(owner);
    final data = {'owner': owner, 'closed': true, 'jobs': []};
    scheduleMicrotask(() => _notice(data));
    if (Platform.isMacOS) {
      unawaited(_busCall('leave', data));
      if (_browsers.isEmpty) _bus.setMethodCallHandler(null);
    }
  }

  void publish(Map payload) {
    final data = {'owner': owner, ...payload};
    _notice(data);
    unawaited(_busCall('notice', data));
  }

  void publishJobs() {
    if (!mounted) return;
    publish({
      'jobs': [
        for (final job in queue.jobs.reversed)
          {...job.summary, 'owner': owner, 'host': widget.label},
      ],
    });
  }

  Map offer(_Selection selection) {
    parcels.removeWhere((_, p) => p.idle.elapsed > const Duration(minutes: 30));
    final key = (++serial).toString();
    final parcel = SftpParcel(sftp!, selection.from, selection.items);
    parcels[key] = parcel;
    return {
      'owner': owner,
      'key': key,
      'host': widget.label,
      'roots': parcel.roots,
    };
  }

  Future<Object?> answer(Map data) async {
    if (!mounted) return null;
    if (data.containsKey('action')) {
      queue.control(data['id'] as String, data['action'] as String);
      return true;
    }
    if (data.containsKey('drag')) {
      final group = exports.remove(data['drag']);
      if (group == null) return null;
      return offer(_Selection(group.from, group.remaining.values.toList()));
    }
    final parcel = parcels[data['key']];
    if (parcel == null) return null;
    try {
      return await parcel.pull(data['index'] as int, data['offset'] as int);
    } catch (_) {
      return null;
    }
  }

  Future<void> importOffer(Map info, String dest) async {
    final entries = (info['roots'] as List).cast<Map>();
    if (entries.isEmpty) return;
    final ok = await prompt(
      () => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const design.DialogHeading(
            Icons.swap_horiz,
            'Copy between servers?',
          ),
          content: SizedBox(
            width: 380,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${info['host']}  →  ${widget.label}',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                SelectableText(dest),
                const Divider(height: 28),
                for (final e in entries.take(4))
                  Text(e['name'], maxLines: 1, overflow: TextOverflow.ellipsis),
                if (entries.length > 4) Text('and ${entries.length - 4} more'),
                const SizedBox(height: 14),
                const Text(
                  'Keep both connections open. Folders include hidden files. Links and existing names stop the affected item.',
                  style: design.caption,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Copy'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    for (final root in entries) {
      enqueue('From ${info['host']}', root['name'], (task) async {
        await task.receiveTree(dest, root, (id, offset) async {
          final value = await _request({
            'owner': info['owner'],
            'key': info['key'],
            'index': id,
            'offset': offset,
          });
          if (value == null) {
            throw const Problem('Source changed or disconnected. Copy again.');
          }
          return value;
        });
      });
    }
  }

  Map? get incoming => _shared.value?['owner'] == owner ? null : _shared.value;

  Widget shareBar() => ValueListenableBuilder<Map?>(
    valueListenable: _shared,
    builder: (_, _, _) {
      final info = incoming;
      if (info == null) {
        return clipboard.isEmpty ? const SizedBox.shrink() : clipboardBar();
      }
      return ColoredBox(
        color: design.raised,
        child: Row(
          children: [
            const SizedBox(width: 12),
            const Icon(Icons.swap_horiz, color: _accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${(info['roots'] as List).length} from ${info['host']}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(
              onPressed: () => importOffer(info, path),
              child: const Text('Paste'),
            ),
            IconButton(
              tooltip: 'Clear clipboard',
              onPressed: () => publish({'offer': null}),
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      );
    },
  );

  SftpJob enqueue(
    String operation,
    String name,
    TransferWork work, {
    bool retryable = true,
    Future<void> Function()? cleanup,
  }) {
    final job = queue.add(
      operation,
      name,
      work,
      retryable: retryable,
      cleanup: cleanup,
    );
    unawaited(
      job.result.future.then((ok) {
        if (!mounted) return;
        viewChanged(
          () => message = ok
              ? '$operation · $name complete'
              : job.state == JobState.canceled
              ? 'Transfer canceled.'
              : job.error ?? 'Transfer failed.',
        );
        schedule(immediate: true);
      }),
    );
    return job;
  }

  Widget transferButton() => ValueListenableBuilder<Map<String, List<Map>>>(
    valueListenable: _jobs,
    builder: (_, groups, _) {
      final jobs = groups.values.expand((e) => e);
      final active = jobs
          .where((e) => ['queued', 'running', 'paused'].contains(e['state']))
          .length;
      return Badge(
        isLabelVisible: active > 0 || jobs.any((e) => e['state'] == 'failed'),
        label: Text(active > 0 ? '$active' : '!'),
        child: tool(
          'Transfers',
          Icons.swap_vert_rounded,
          showTransfers,
          active: active > 0,
        ),
      );
    },
  );

  void showTransfers() {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 580, maxHeight: 500),
          child: ValueListenableBuilder<Map<String, List<Map>>>(
            valueListenable: _jobs,
            builder: (_, groups, _) {
              final rows = groups.values.expand((g) => g).toList();
              bool finished(Map job) =>
                  ['failed', 'canceled', 'complete'].contains(job['state']);
              void control(Map job, String action) => unawaited(
                _request({
                  'owner': job['owner'],
                  'id': job['id'],
                  'action': action,
                }),
              );
              return Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 10, 6, 8),
                    child: Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Transfers',
                            style: TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        if (rows.any(finished))
                          TextButton(
                            onPressed: () {
                              for (final row in rows.where(finished)) {
                                control(row, 'clear');
                              }
                            },
                            child: const Text('Clear finished'),
                          ),
                        IconButton(
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close),
                          tooltip: 'Close',
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: rows.isEmpty
                        ? const Center(child: Text('No transfers yet'))
                        : ListView.builder(
                            itemCount: rows.length,
                            itemBuilder: (_, index) {
                              final row = rows[index];
                              final state = row['state'] as String;
                              final done = row['done'] as int,
                                  total = row['total'] as int,
                                  rate = (row['rate'] as num).toDouble();
                              final active = state == 'running';
                              final remaining = rate > 0
                                  ? ((total - done) / rate).ceil()
                                  : 0;
                              final detail = [
                                state[0].toUpperCase() + state.substring(1),
                                if (total > 0)
                                  '${bytesLabel(done)} / ${bytesLabel(total)}',
                                if (active && rate > 0)
                                  '${bytesLabel(rate.round())}/s',
                                if (active && remaining > 0)
                                  '${remaining >= 60 ? '${remaining ~/ 60}m ' : ''}${remaining % 60}s left',
                              ].join(' · ');
                              return Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  18,
                                  12,
                                  10,
                                  12,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                '${row['operation']} · ${row['host']}',
                                                style: _subtle,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                              Text(
                                                row['name'],
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        if (!finished(row)) ...[
                                          if (state == 'paused')
                                            tool(
                                              'Resume',
                                              Icons.play_arrow,
                                              () => control(row, 'resume'),
                                            )
                                          else
                                            tool(
                                              'Pause',
                                              Icons.pause,
                                              () => control(row, 'pause'),
                                            ),
                                          tool(
                                            'Cancel transfer',
                                            Icons.close,
                                            () => control(row, 'cancel'),
                                          ),
                                        ] else if (row['retry'] == true)
                                          tool(
                                            'Retry',
                                            Icons.refresh,
                                            () => control(row, 'retry'),
                                          )
                                        else
                                          Icon(
                                            state == 'complete'
                                                ? Icons.check_circle_outline
                                                : Icons.info_outline,
                                            color: state == 'complete'
                                                ? _accent
                                                : design.muted,
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 7),
                                    if (!finished(row))
                                      LinearProgressIndicator(
                                        value: total > 0
                                            ? done / total
                                            : active
                                            ? null
                                            : 0,
                                        minHeight: 3,
                                      ),
                                    const SizedBox(height: 5),
                                    Text(detail, style: _subtle),
                                    if (state == 'failed')
                                      Text(
                                        row['error'],
                                        style: _subtle.copyWith(
                                          color: design.amber,
                                        ),
                                      ),
                                  ],
                                ),
                              );
                            },
                          ),
                  ),
                  const Padding(
                    padding: EdgeInsets.all(14),
                    child: Text(
                      'Keep the SSH connections open while transferring.',
                      style: _subtle,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
