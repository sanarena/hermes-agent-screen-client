import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';

import 'clipboard_sync.dart';
import 'hermes.dart';
import 'peer_desktop.dart';
import 'peer_signal.dart';
import 'transfers.dart' show localName, validRelativeName;

// Keep cancellation and progress responsive even over a slower relay.
const fileBlock = 1024 * 1024;
const maxFileManifest = 256 * 1024;

void _require(bool ok, [String message = 'Invalid file transfer.']) {
  if (!ok) throw Problem(message);
}

/// The network only sees names relative to the selected roots and lengths.
/// Directory entries precede their children. Never follow a source link or
/// resolve a remote path against an existing user directory.
class FilePlan {
  final entries = <(String, int)>[];
  final _names = <String>{};
  final _directories = <String>{};
  final _sources = <String>[];
  int size = 0;
  List<String> get roots => [
    for (final (name, _) in entries)
      if (!name.contains('/')) name,
  ];
  List<List<Object>> get manifest => [
    for (final (n, s) in entries) [n, s],
  ];
  FilePlan._();

  void _add(String name, int length) {
    final slash = name.lastIndexOf('/');
    _require(
      entries.length < 1024 &&
          length >= -1 &&
          length <= maxPeerFile &&
          validRelativeName(name, windows: true) &&
          _names.add(name.toLowerCase()) &&
          (slash < 0 || _directories.contains(name.substring(0, slash))),
      'Choose up to 1,024 items with unique, portable names.',
    );
    if (length < 0) _directories.add(name);
    size += max(0, length);
    _require(size <= maxPeerFile, 'Choose up to 512 MiB per transfer.');
    entries.add((name, length));
  }

  void _validate() {
    _require(
      entries.isNotEmpty &&
          utf8.encode(jsonEncode(manifest)).length < maxFileManifest - 512,
      'Choose fewer items or shorter names.',
    );
  }

  factory FilePlan.parse(Object? list) {
    final plan = FilePlan._();
    if (list is! List) throw const Problem('Missing file list.');
    for (final entry in list) {
      if (entry case [final String name, final int length]) {
        plan._add(name, length);
      } else {
        throw const Problem('Invalid file list.');
      }
    }
    plan._validate();
    return plan;
  }

  static Future<FilePlan> scan(
    List<String> paths,
    void Function() check,
  ) async {
    final plan = FilePlan._();
    Future<void> visit(String path, String relative, [String? parent]) async {
      check();
      final type = await FileSystemEntity.type(path, followLinks: false);
      final folder = type == FileSystemEntityType.directory;
      _require(
        folder || type == FileSystemEntityType.file,
        'Choose regular files or folders.',
      );
      plan._add(relative, folder ? -1 : await File(path).length());
      final source = await File(path).resolveSymbolicLinks();
      _require(
        parent == null || File(source).parent.path == parent,
        'A selected folder changed.',
      );
      plan._sources.add(source);
      if (folder) {
        await for (final child in Directory(path).list(followLinks: false)) {
          final name = localName(child.path);
          if (child is Link || name.startsWith('.')) continue;
          await visit(child.path, '$relative/$name', source);
        }
      }
    }

    for (final path in paths) {
      if (Platform.isWindows && path.startsWith(r'\\')) {
        throw const Problem('Choose local files.');
      }
      await visit(path, localName(path));
    }
    check();
    plan._validate();
    return plan;
  }

  int blockSize(int offset) {
    _require(offset >= 0 && offset < size && offset % fileBlock == 0);
    return min(size - offset, fileBlock);
  }

  // Pack many small files into one request, including over high latency relays.
  Iterable<(int, int, int)> _ranges(int offset, int count) sync* {
    for (var i = 0; i < entries.length && count > 0; i++) {
      final length = entries[i].$2;
      if (length <= 0) continue;
      if (offset >= length) {
        offset -= length;
        continue;
      }
      final n = min(length - offset, count);
      yield (i, offset, n);
      count -= n;
      offset = 0;
    }
  }

  Future<Uint8List> read(int offset, void Function() check) async {
    final bytes = Uint8List(blockSize(offset));
    var cursor = 0;
    for (final (i, from, n) in _ranges(offset, bytes.length)) {
      check();
      final path = _sources[i];
      final file = File(path);
      _require(
        await FileSystemEntity.type(path, followLinks: false) ==
                FileSystemEntityType.file &&
            await file.resolveSymbolicLinks() == path,
        'A selected path changed.',
      );
      final input = await file.open();
      try {
        _require(
          await input.length() == entries[i].$2,
          'A selected file changed.',
        );
        await input.setPosition(from);
        final end = cursor + n;
        while (cursor < end) {
          final read = await input.readInto(bytes, cursor, end);
          _require(read > 0, 'A selected file changed.');
          cursor += read;
        }
      } finally {
        await input.close();
      }
    }
    check();
    return bytes;
  }
}

class IncomingFiles {
  final FilePlan plan;
  final Directory directory;
  int written = 0;
  bool kept = false;
  IncomingFiles._(this.plan, this.directory);
  late final String _root;
  Future<void> _validateParent(String path) async {
    final resolved = await File(path).parent.resolveSymbolicLinks();
    _require(
      resolved == _root ||
          resolved.startsWith('$_root${Platform.pathSeparator}'),
      'The destination changed.',
    );
  }

  List<String> get paths => [
    for (final root in plan.roots) '${directory.path}/$root',
  ];
  String get exportPath => paths.length == 1 ? paths.single : directory.path;

  static Future<IncomingFiles> create(
    FilePlan plan,
    Directory parent,
    void Function() check,
  ) async {
    final batch = IncomingFiles._(
      plan,
      await parent.createTemp('ScreenRobin-'),
    );
    try {
      batch._root = await batch.directory.resolveSymbolicLinks();
      for (final (name, length) in plan.entries) {
        check();
        final path = '${batch.directory.path}/$name';
        await batch._validateParent(path);
        if (length < 0) {
          _require(
            await FileSystemEntity.type(path, followLinks: false) ==
                FileSystemEntityType.notFound,
          );
          await Directory(path).create();
        } else {
          await File(path).create(exclusive: true);
        }
      }
      check();
      return batch;
    } catch (_) {
      await batch.close();
      rethrow;
    }
  }

  Future<void> put(int offset, Uint8List bytes, void Function() check) async {
    check();
    _require(bytes.length == plan.blockSize(offset));
    if (offset + bytes.length == written) return; // lost acknowledgment
    _require(offset == written);
    var cursor = 0;
    for (final (i, from, n) in plan._ranges(offset, bytes.length)) {
      check();
      final file = File('${directory.path}/${plan.entries[i].$1}');
      _require(
        await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.file,
      );
      await _validateParent(file.path);
      final output = await file.open(mode: FileMode.writeOnlyAppend);
      try {
        _require(await output.length() == from);
        await output.writeFrom(bytes, cursor, cursor + n);
        cursor += n;
      } finally {
        await output.close();
      }
    }
    check();
    written += cursor;
  }

  void complete() => _require(written == plan.size, 'Transfer interrupted.');
  Future<void> close() async {
    if (!kept) {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        /* already removed */
      }
    }
  }
}

/// Explicit copy and paste only. Background clipboard sync never opens files.
class FileClipboard {
  static MethodChannel get channel => pcDesktop ? hostPlatform : fileBridge;
  static List<String>? _local;
  static int? _revision;
  static final _imports = Expando<bool>();
  static Future<int?> _count() =>
      (Platform.isAndroid ? hostPlatform : channel).invokeMethod<int>('count');
  static Future<List<String>?> read() async {
    if (stagedFiles &&
        _revision != null &&
        await _count() == _revision &&
        _local != null) {
      return _local;
    }
    try {
      final paths = await channel.invokeListMethod<String>('readFiles');
      if (paths == null || paths.isEmpty) return null;
      if (stagedFiles) _imports[paths] = true;
      return paths;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<void> discard(List<String> paths) async {
    if (_imports[paths] == true) await discardImports(paths);
  }

  static Future<void> publish(IncomingFiles batch, {int? revision}) async {
    batch.complete();
    final paths = batch.paths;
    await setPaths(paths, revision: revision);
    if (stagedFiles) {
      _local = paths;
      _revision = await _count();
    }
    batch.kept = true;
    Timer(const Duration(minutes: 30), () async {
      if (identical(paths, _local)) {
        _local = null;
        _revision = null;
      }
      batch.kept = false;
      await batch.close();
    });
  }

  static Future<void> setPaths(List<String> paths, {int? revision}) async {
    final ok = await channel.invokeMethod<bool>('writeFiles', {
      'paths': paths,
      'revision': revision,
    });
    _require(ok == true, 'Clipboard changed or is unavailable.');
  }
}

typedef FileApproval = Future<bool> Function(
  String operation,
  FilePlan? plan,
  Future<void> canceled,
);

/// Owned by one authenticated call. Only one transaction can be in flight.
/// The caller serializes access with clipboard and legacy transfer requests.
class HostFiles {
  HostFiles(
    this.active,
    this.choose, {
    required this.quick,
    required this.mobile,
    this.approve,
    this.board = const ClipboardBoard(),
    this.pick = chooseWorkspace,
    this.destination = peerDestination,
  });
  final bool Function() active;
  final Future<T> Function<T>(Future<T> Function()) choose;
  final bool quick, mobile;
  final FileApproval? approve;
  final ClipboardBoard board;
  final Future<List<String>?> Function({bool folder}) pick;
  final Future<String?> Function() destination;
  String? _id;
  IncomingFiles? _in;
  FilePlan? _out;
  List<String>? _imports;
  Timer? _timer;
  Completer<void>? _approval;
  bool _paste = false, _working = false, _invalid = false;
  int? _revision;
  bool get busy => _id != null;

  void _check() {
    _require(active() && !_invalid, 'Transfer stopped.');
  }

  bool cancelRequest(HttpRequest request) {
    if (_id == null || request.headers.value('X-Transfer') != _id) return false;
    cancel();
    return true;
  }

  void cancel() {
    _invalid = true;
    if (_approval?.isCompleted == false) _approval!.complete();
    if (!_working) unawaited(_clear());
  }

  Future<void> _clear() async {
    _timer?.cancel();
    _approval = null;
    final batch = _in, imports = _imports;
    _in = null;
    _out = null;
    _id = null;
    _imports = null;
    _paste = false;
    _revision = null;
    if (batch != null) await batch.close();
    if (imports != null) await discardImports(imports);
  }

  void _expire() {
    _timer?.cancel();
    _timer = Timer(const Duration(minutes: 2), cancel);
  }

  Future<void> offerCopy(HttpResponse response, List<String> paths) async {
    _require(quick && !mobile && !busy);
    _invalid = false;
    _working = true;
    try {
      final plan = await FilePlan.scan(paths, _check);
      _check();
      _out = plan;
      _id = peerSecret();
      response.headers.set('X-Kind', 'files');
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode({'id': _id, 'entries': plan.manifest}));
      _expire();
    } finally {
      _working = false;
    }
  }

  Future<bool> _allow(String mode, FilePlan? plan) async {
    final approval = _approval = Completer<void>();
    final timeout = Timer(const Duration(seconds: 45), cancel);
    try {
      return !_invalid &&
          (await approve?.call(mode, plan, approval.future) ?? false);
    } finally {
      timeout.cancel();
      _approval = null;
    }
  }

  // A phone host never offers its baseline clipboard or monitors changes.
  // Pause Android remote input through the OS prompt and the actual read.
  Future<void> _phoneClipboard(HttpRequest request, bool sending) async {
    final response = request.response;
    final id = request.headers.value('X-Transfer');
    if (!mobile || id == null || !_validId(id)) {
      response.statusCode = 403;
      return;
    }
    _id = id;
    try {
      final item = sending
          ? ClipboardItem.checked(
              request.headers.value('X-Kind'),
              await bounded(request, maxMedia),
            )
          : null;
      _require(!sending || item != null);
      _check();
      await choose(() async {
        final before = await board.count();
        _check();
        if (before == null ||
            !await _allow(
              sending ? 'sendClipboard' : 'receiveClipboard',
              null,
            )) {
          response.statusCode = 403;
          return;
        }
        _check();
        if (before != await board.count()) {
          response.statusCode = 409;
          return;
        }
        _check();
        if (item != null) {
          if (await board.replace(
                item,
                before,
                () => active() && !_invalid,
                viewer: false,
              ) ==
              null) {
            response.statusCode = 409;
          }
        } else {
          final copy = await board.read(before, media: true);
          _check();
          if (copy == null) {
            response.statusCode = 422;
            return;
          }
          response.headers.set('X-Kind', copy.kind);
          response.add(copy.bytes);
        }
      });
    } finally {
      _invalid = true;
    }
  }

  bool _validId(String id) => RegExp(r'^[A-Za-z0-9_-]{43}=$').hasMatch(id);

  Future<void> handle(HttpRequest request) async {
    final path = request.uri.path, response = request.response;
    final clipboard =
        path == '/files/clipboard/read' || path == '/files/clipboard/write';
    final start = path == '/files/start' || clipboard;
    if (_working || start && busy) {
      response.statusCode = 409;
      return;
    }
    if (!start && (_id == null || request.headers.value('X-Transfer') != _id)) {
      response.statusCode = 410;
      return;
    }
    _timer?.cancel();
    _working = true;
    if (start) _invalid = false;
    try {
      _check();
      if (clipboard) {
        await _phoneClipboard(request, path.endsWith('/write'));
      } else if (start) {
        final data = jsonDecode(
          utf8.decode(await bounded(request, maxFileManifest)),
        ) as Json;
        final mode = data['mode'] as String;
        _require(
          const ['send', 'paste', 'receive', 'receiveFolder'].contains(mode),
        );
        _paste = mode == 'paste';
        if (_paste && (!quick || mobile)) {
          response.statusCode = 403;
          return;
        }
        final id = data['id'];
        _require(id is String && _validId(id));
        _id = id as String;
        _check();
        final upload = mode == 'send' || _paste;
        final plan = upload ? FilePlan.parse(data['entries']) : null;
        if (mobile && !await choose(() => _allow(mode, plan))) {
          response.statusCode = 403;
          _invalid = true;
          return;
        }
        _check();
        if (plan != null) {
          if (_paste) {
            _revision = await FileClipboard.channel.invokeMethod<int>('count');
          }
          final folder = _paste || mobile
              ? Directory.systemTemp.path
              : await choose(destination);
          if (folder == null) {
            response.statusCode = 403;
            _invalid = true;
            return;
          }
          _check();
          _in = await IncomingFiles.create(plan, Directory(folder), _check);
        } else {
          final paths = await choose(
            () => pick(folder: mode == 'receiveFolder'),
          );
          if (paths == null || paths.isEmpty) {
            response.statusCode = 403;
            _invalid = true;
            return;
          }
          if (mobile) _imports = paths;
          _check();
          _out = await FilePlan.scan(paths, _check);
        }
        _check();
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({'id': _id, if (_out != null) 'entries': _out!.manifest}),
        );
      } else if (path == '/files/cancel') {
        _invalid = true;
      } else if (path == '/files/finish') {
        final batch = _in;
        if (batch != null) {
          batch.complete();
          if (_paste) {
            await FileClipboard.publish(batch, revision: _revision);
            _check();
            await hostPlatform.invokeMethod<void>('shortcut', 'v');
          } else if (mobile) {
            await choose(() => finishDownload(batch.exportPath));
          } else {
            batch.kept = true;
          }
        }
        _invalid = true;
      } else if (path == '/files/block') {
        final offset = int.parse(request.headers.value('X-Offset') ?? '');
        if (_out case final files?) {
          final bytes = await files.read(offset, _check);
          response.contentLength = bytes.length;
          response.add(bytes);
        } else {
          final batch = _in!;
          final length = batch.plan.blockSize(offset);
          _require(request.contentLength == length);
          final block = await bounded(request, length);
          await batch.put(offset, block, _check);
        }
      } else {
        response.statusCode = 404;
      }
    } on SocketException {
      if (path != '/files/block') _invalid = true;
      rethrow;
    } on HttpException {
      if (path != '/files/block') _invalid = true;
      rethrow;
    } catch (_) {
      _invalid = true;
      rethrow;
    } finally {
      _working = false;
      if (_invalid || !active()) {
        await _clear();
      } else if (busy) {
        _expire();
      }
    }
  }
}

class FileOffer {
  final String id;
  final FilePlan plan;
  FileOffer(Json data)
    : id = data['id'] as String,
      plan = FilePlan.parse(data['entries']);
}

class PeerFileJob {
  final PeerSignal link;
  final String ticket;
  final bool Function() active;
  final String mode;
  final List<String>? paths;
  final FileOffer? offer;
  final ClipboardBoard board;
  final String? destination;
  final int? revision;
  bool canceled = false, finishing = false;
  void Function(String, double)? progress;
  PeerFileJob(
    this.link,
    this.ticket,
    this.active,
    this.mode, {
    this.paths,
    this.destination,
    this.offer,
    this.board = const ClipboardBoard(),
    this.revision,
  });
  void check() => _require(
    !canceled && active(),
    canceled ? 'Transfer canceled.' : 'Session changed. Transfer stopped.',
  );
  void cancel() {
    if (finishing) return;
    canceled = true;
    link.close();
  }

  Future<Uint8List> _block(
    String id,
    int offset,
    Uint8List? bytes,
    int length,
    int total,
  ) async {
    for (int attempt = 0; ; attempt++) {
      check();
      try {
        final res = await link.post(
          '/files/block',
          token: ticket,
          transferId: id,
          offset: offset,
          data: bytes,
        );
        final data = await bounded(res, bytes == null ? length : 1024);
        if (bytes == null && data.length != length) {
          throw const HttpException('Incomplete block');
        }
        return data;
      } catch (e) {
        check();
        if (attempt >= 2 ||
            !(e is SocketException ||
                e is HttpException ||
                e is TimeoutException ||
                e is Problem && e.code == 409)) {
          rethrow;
        }
        progress?.call('Reconnecting…', offset / total);
        await Future<void>.delayed(Duration(milliseconds: 350 * (attempt + 1)));
      }
    }
  }

  Future<void> _clipboard(String id) async {
    final sending = mode == 'sendClipboard';
    final before = await board.count();
    _require(before != null, 'Return to ScreenRobin and try again.');
    final item = sending ? await board.read(before!, media: true) : null;
    _require(!sending || item != null, 'Copy text or supported media first.');
    check();
    progress?.call('Waiting for approval on the phone…', 0);
    final response = await link.post(
      sending ? '/files/clipboard/write' : '/files/clipboard/read',
      token: ticket,
      transferId: id,
      type: item?.kind,
      data: item?.bytes,
    );
    final bytes = await bounded(response, sending ? 1024 : maxMedia);
    check();
    if (!sending) {
      final copy = ClipboardItem.checked(
        response.headers.value('X-Kind'),
        bytes,
      );
      _require(copy != null, 'Unsupported clipboard format.');
      _require(
        await board.replace(copy!, before!, () => !canceled && active()) !=
            null,
        'Clipboard changed or this device cannot paste that format.',
      );
    }
  }

  Future<List<String>> run() async {
    String? id = offer?.id;
    IncomingFiles? received;
    try {
      check();
      if (mode == 'sendClipboard' || mode == 'receiveClipboard') {
        id = peerSecret();
        await _clipboard(id);
        id = null;
        return [];
      }
      final input = paths == null ? null : await FilePlan.scan(paths!, check);
      check();
      progress?.call(
        mode == 'paste' || mode == 'copy'
            ? 'Preparing clipboard…'
            : 'Waiting for the host…',
        0,
      );
      id ??= peerSecret();
      final reply = offer == null
          ? await link.request('/files/start', {
              'id': id,
              'mode': mode,
              if (input != null) 'entries': input.manifest,
            }, token: ticket)
          : null;
      _require(reply == null || reply['id'] == id);
      check();
      final plan = input ?? offer?.plan ?? FilePlan.parse(reply!['entries']);
      if (input == null) {
        received = await IncomingFiles.create(
          plan,
          mode == 'copy' && Platform.isAndroid
              ? Directory(
                  (await fileBridge.invokeMethod<String>('clipboardRoot'))!,
                )
              : destination == null
              ? Directory.systemTemp
              : Directory(destination!),
          check,
        );
      }
      final label = plan.roots.length == 1
          ? plan.roots.single
          : '${plan.roots.length} items';
      for (var offset = 0; offset < plan.size; offset += fileBlock) {
        check();
        final n = plan.blockSize(offset);
        final bytes = await input?.read(offset, check);
        final data = await _block(id, offset, bytes, n, plan.size);
        if (received != null) await received.put(offset, data, check);
        progress?.call(label, (offset + n) / plan.size);
      }
      check();
      received?.complete();
      finishing = true;
      progress?.call('Finishing…', 1);
      await bounded(
        await link.post('/files/finish', token: ticket, transferId: id),
        1024,
      );
      id = null;
      check();
      if (received == null) return [];
      if (mode == 'copy') {
        await FileClipboard.publish(received, revision: revision);
      } else if (destination == null) {
        await finishDownload(received.exportPath);
      } else {
        received.kept = true;
      }
      return received.paths;
    } finally {
      if (id != null) {
        final stop = PeerSignal(link.url, link.pin);
        try {
          await bounded(
            await stop
                .post('/files/cancel', token: ticket, transferId: id)
                .timeout(const Duration(seconds: 3)),
            1024,
          );
        } catch (_) {
        } finally {
          stop.close();
        }
      }
      link.close();
      await received?.close();
    }
  }
}
