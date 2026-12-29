import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/sftp_browser.dart';

class _Client implements SftpClient {
  final folders = <String, List<String>>{
    '/home': ['Docs'],
    '/home/Docs': [],
  };
  final reads = <String>[];
  final created = <String>[];
  Completer<List<SftpName>>? waiting;
  bool denied = false;
  @override
  Future<String> absolute(String path) async => path == '.' ? '/home' : path;

  @override
  Future<List<SftpName>> listdir(String path) async {
    reads.add(path);
    final gate = waiting;
    waiting = null;
    if (gate != null) return gate.future;
    return [
      for (final name in folders[path]!)
        SftpName(
          filename: name,
          longname: name,
          attr: SftpFileAttrs(mode: const SftpFileMode.value(0x4000)),
        ),
    ];
  }

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) async {
    if (denied) {
      throw SftpStatusError(SftpStatusCode.permissionDenied, 'Denied');
    }
    created.add(path);
    folders[path.substring(0, path.lastIndexOf('/'))]!.add(
      path.split('/').last,
    );
    folders[path] = [];
  }

  final extensions = {'posix-rename@openssh.com': '1'};
  @override
  Future<SftpHandsake> get handshake async => SftpHandsake(3, extensions);

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (!folders.containsKey(path)) {
      throw SftpStatusError(SftpStatusCode.noSuchFile, 'Missing');
    }
    return SftpFileAttrs(mode: const SftpFileMode.value(0x4000));
  }

  @override
  Future<void> rmdir(String path) async {
    expect(folders[path], isEmpty);
    folders.remove(path);
    folders[path.substring(0, path.lastIndexOf('/'))]!.remove(
      path.split('/').last,
    );
  }

  @override
  Future<void> rename(String source, String target) async {
    expect(extensions.containsKey('posix-rename@openssh.com'), false);
    expect(folders.containsKey(target), false);
    await rmdir(source);
    await mkdir(target);
  }

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Client client;
  int updates = 0;
  setUp(() {
    updates = 0;
    client = _Client();
  });
  Future<void> show(WidgetTester t, {bool active = true}) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SftpBrowser(
            open: () async => client,
            active: active,
            onChanged: () => updates++,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  testWidgets('Creates only a single valid folder in the displayed directory', (
    t,
  ) async {
    await show(t);
    await t.tap(find.byTooltip('New folder'));
    await t.pumpAndSettle();
    for (final invalid in ['', '..', '../bad', 'a/b', r'a\b', 'Docs']) {
      await t.enterText(find.byType(TextFormField), invalid);
      await t.tap(find.text('Create'));
      await t.pumpAndSettle();
      expect(find.byType(TextFormField), findsOneWidget);
      expect(client.created, isEmpty);
    }
    await t.pump(const Duration(seconds: 11));
    expect(client.reads, ['/home']);
    await t.enterText(find.byType(TextFormField), 'New 📁');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(client.created, ['/home/New 📁']);
    expect(find.text('New 📁'), findsOneWidget);
    await t.tap(find.text('New 📁'));
    await t.pumpAndSettle();
    expect(find.text('This folder is empty.'), findsOneWidget);
    await t.tap(find.byTooltip('New folder'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextFormField), 'Child');
    await t.tap(find.text('Create'));
    await t.pumpAndSettle();
    expect(client.created.last, '/home/New 📁/Child');
    expect(find.text('Child'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'Creation can be canceled and permission errors keep the listing',
    (t) async {
      await show(t);
      await t.tap(find.byTooltip('New folder'));
      await t.pumpAndSettle();
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(client.created, isEmpty);
      client.denied = true;
      await t.tap(find.byTooltip('New folder'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextFormField), 'No access');
      await t.tap(find.text('Create'));
      await t.pumpAndSettle();
      expect(find.textContaining('permission'), findsOneWidget);
      expect(find.text('Docs'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Quiet polls change previews only for new listings and pause offstage',
    (t) async {
      await show(t);
      expect(updates, 1);
      await t.pump(const Duration(seconds: 10));
      expect(client.reads.length, 2);
      expect(updates, 1);
      client.folders['/home']!.add('Added');
      await t.pump(const Duration(seconds: 10));
      await t.pump();
      expect(updates, 2);
      expect(find.text('Added'), findsOneWidget);
      await show(t, active: false);
      client.folders['/home']!.remove('Added');
      await t.pump(const Duration(minutes: 1));
      expect(client.reads.length, 3);
      await show(t);
      expect(client.reads.length, 4);
      expect(find.text('Added'), findsNothing);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 1));
      expect(client.reads.length, 4);
    },
  );

  testWidgets('A slow refresh never blocks or replaces a newly opened folder', (
    t,
  ) async {
    await show(t);
    final gate = client.waiting = Completer<List<SftpName>>();
    await t.pump(const Duration(seconds: 11));
    await t.pump(const Duration(seconds: 30));
    expect(client.reads.length, 2);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await t.tap(find.text('Docs'));
    await t.pumpAndSettle();
    expect(find.text('/home/Docs'), findsOneWidget);
    gate.complete([]);
    await t.pumpAndSettle();
    expect(find.text('/home/Docs'), findsOneWidget);
    expect(client.reads.last, '/home/Docs');
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('Desktop right-click, rename, multi-select and cut into folder', (
    t,
  ) async {
    await client.mkdir('/home/Second');
    await client.mkdir('/home/Target');
    await show(t);
    Future<void> menu(String name, String action) async {
      await t.tap(find.text(name), buttons: kSecondaryMouseButton);
      await t.pumpAndSettle();
      await t.tap(find.text(action));
      await t.pumpAndSettle();
    }

    await menu('Docs', 'Rename');
    await t.enterText(find.byType(TextFormField), 'Second');
    await t.tap(find.text('Rename').last);
    await t.pumpAndSettle();
    expect(find.text('That name is already in use.'), findsOneWidget);
    await t.enterText(find.byType(TextFormField), 'First');
    await t.tap(find.text('Rename').last);
    await t.pumpAndSettle();
    await menu('First', 'Select');
    await t.tap(find.text('Second'));
    await t.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
    await menu('Second', 'Cut');
    expect(find.text('2 to move'), findsOneWidget);
    expect(client.folders['/home'], contains('First'));
    await menu('Target', 'Paste into folder');
    expect(client.folders['/home/Target'], ['First', 'Second']);
    expect(client.folders['/home'], ['Target']);
    expect(find.text('Paste'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'Phone long press, copy without replacement, recursive delete with confirmation',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 700);
      addTearDown(t.view.reset);
      await show(t);
      await t.longPress(find.text('Docs'));
      await t.pumpAndSettle();
      await t.tap(find.text('Copy'));
      await t.pumpAndSettle();
      for (final name in ['Docs copy', 'Docs copy 2']) {
        await t.tap(find.text('Paste'));
        await t.pumpAndSettle();
        expect(find.text(name), findsOneWidget);
      }
      await client.mkdir('/home/Docs/Nested');
      await t.tap(find.byTooltip('Clear clipboard'));
      await t.tap(find.byTooltip('Select items'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Select all'));
      await t.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      await t.longPress(find.text('Docs'));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete'));
      await t.pumpAndSettle();
      expect(find.text('Delete 3 items?'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(client.folders['/home']!.length, 3);
      await t.tap(find.byTooltip('Delete'));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete'));
      await t.pumpAndSettle();
      expect(client.folders, {'/home': <String>[]});
      expect(find.text('This folder is empty.'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Paste refuses descendants and selection survives reordering by name',
    (t) async {
      await show(t);
      await t.tap(find.byTooltip('Select items'));
      await t.pumpAndSettle();
      await t.tap(find.text('Docs'));
      await t.pumpAndSettle();
      await client.mkdir('/home/AAA');
      await t.pump(const Duration(seconds: 11));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Copy'));
      await t.pumpAndSettle();
      await t.tap(find.text('Docs'));
      await t.pumpAndSettle();
      await t.tap(find.text('Paste'));
      await t.pumpAndSettle();
      expect(find.textContaining('inside itself'), findsOneWidget);
      expect(client.folders['/home/Docs'], isEmpty);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'Command-click, Shift range and keyboard actions target the selected group',
    (t) async {
      await client.mkdir('/home/First');
      await client.mkdir('/home/Last');
      await show(t);
      await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await t.tap(find.text('Docs'));
      await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await t.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await t.tap(find.text('Last'));
      await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await t.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyC);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      expect(find.text('3 to copy'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.text('Paste'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'A cut conflict leaves the remaining item available to paste elsewhere',
    (t) async {
      await client.mkdir('/home/Second');
      await client.mkdir('/home/Target');
      await client.mkdir('/home/Target/Second');
      await show(t);
      await t.tap(find.byTooltip('Select items'));
      await t.pumpAndSettle();
      await t.tap(find.text('Docs'));
      await t.tap(find.text('Second'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Cut'));
      await t.pumpAndSettle();
      await t.tap(find.text('Target'));
      await t.pumpAndSettle();
      await t.tap(find.text('Paste'));
      await t.pumpAndSettle();
      expect(find.textContaining('already in use'), findsOneWidget);
      expect(find.text('1 to move'), findsOneWidget);
      expect(client.folders['/home'], ['Second', 'Target']);
      expect(client.folders['/home/Target'], ['Second', 'Docs']);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'List sorting, filtering and grid selection share the cached listing',
    (t) async {
      await client.mkdir('/home/Zebra');
      await client.mkdir('/home/Archive');
      await show(t);
      expect(
        t.getTopLeft(find.text('Docs')).dy,
        lessThan(t.getTopLeft(find.text('Zebra')).dy),
      );
      await t.tap(find.text('Name'));
      await t.pumpAndSettle();
      expect(
        t.getTopLeft(find.text('Docs')).dy,
        greaterThan(t.getTopLeft(find.text('Zebra')).dy),
      );
      await t.tap(find.byTooltip('Icon view'));
      await t.pumpAndSettle();
      expect(find.byType(GridView), findsOneWidget);
      await t.tap(find.byTooltip('Select items'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Select all'));
      await t.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      await t.enterText(find.byType(TextField), 'dOc');
      await t.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      expect(find.text('Zebra'), findsNothing);
      expect(client.reads, ['/home']);
      await client.mkdir('/home/Old Docs');
      await t.pump(const Duration(seconds: 11));
      await t.pumpAndSettle();
      expect(find.text('Old Docs'), findsOneWidget);
      expect(find.text('1 selected'), findsOneWidget);
      expect(find.text('Zebra'), findsNothing);
      await t.longPress(find.text('Docs'));
      await t.pumpAndSettle();
      await t.tap(find.text('Copy'));
      await t.pumpAndSettle();
      expect(find.text('1 to copy'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Sidebar favorites, history and direct paths work in wide windows',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1160, 670);
      addTearDown(t.view.reset);
      await show(t);
      await t.tap(find.text('Docs'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Pin folder'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Back'));
      await t.pumpAndSettle();
      expect(client.reads.last, '/home');
      await t.tap(find.byTooltip('Forward'));
      await t.pumpAndSettle();
      expect(client.reads.last, '/home/Docs');
      await t.tap(find.text('Home'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('/home/Docs'));
      await t.pumpAndSettle();
      expect(client.reads.last, '/home/Docs');
      await t.tap(find.byTooltip('Toggle sidebar'));
      await t.pumpAndSettle();
      expect(find.text('Favorites'), findsNothing);
      await t.tap(find.byTooltip('Go to folder'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextFormField), '/home');
      await t.tap(find.text('Go'));
      await t.pumpAndSettle();
      expect(client.reads.last, '/home');
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Small screens keep hidden rows out of selection and support grid actions',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 530);
      addTearDown(t.view.reset);
      await client.mkdir('/home/.hidden');
      await show(t);
      await t.tap(find.byTooltip('View options'));
      await t.pumpAndSettle();
      await t.tap(find.text('Hide hidden files'));
      await t.pumpAndSettle();
      expect(find.text('.hidden'), findsNothing);
      await t.tap(find.byTooltip('Icon view'));
      await t.pumpAndSettle();
      await t.longPress(find.text('Docs'));
      await t.pumpAndSettle();
      await t.tap(find.text('Select'));
      await t.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      expect(find.byTooltip('Deselect all'), findsOneWidget);
      for (final size in [
        const Size(320, 212),
        const Size(690, 245),
        const Size(940, 410),
      ]) {
        t.view.physicalSize = size;
        await t.pumpAndSettle();
        expect(find.text('Docs'), findsWidgets);
        expect(t.takeException(), isNull);
      }
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'Drag a selection into a folder, or Option-drag to keep the originals',
    (t) async {
      await client.mkdir('/home/Media');
      await client.mkdir('/home/Work');
      await show(t);
      await t.tap(find.byTooltip('Select items'));
      await t.pumpAndSettle();
      await t.tap(find.text('Docs'));
      await t.tap(find.text('Media'));
      await t.pumpAndSettle();
      Future<void> drag() async {
        final gesture = await t.startGesture(
          t.getCenter(find.text('Docs')),
          kind: PointerDeviceKind.mouse,
        );
        await gesture.moveBy(const Offset(24, 0));
        await t.pumpAndSettle();
        expect(find.text('Download'), findsOneWidget);
        await gesture.moveTo(t.getCenter(find.text('Work')));
        await t.pump();
        await gesture.up();
        await t.pumpAndSettle();
      }

      await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await drag();
      await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      expect(client.folders['/home/Work'], ['Docs', 'Media']);
      expect(client.folders['/home'], ['Docs', 'Media', 'Work']);
      await drag();
      expect(find.textContaining('already in use'), findsOneWidget);
      expect(client.folders['/home'], contains('Docs'));
      await client.rmdir('/home/Work/Docs');
      await drag();
      expect(client.folders['/home'], ['Media', 'Work']);
      expect(client.folders['/home/Work'], ['Media', 'Docs']);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Desktop file drops require confirmation and ignore inactive tabs',
    (t) async {
      await show(t);
      const channel = 'dev.hermesscreens/sftp-drag';
      const codec = StandardMethodCodec();
      Future<void> drop() async {
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              channel,
              codec.encodeMethodCall(
                const MethodCall('drop', ['/tmp/Example.pdf']),
              ),
              (_) {},
            );
      }

      final result = drop();
      await t.pumpAndSettle();
      expect(find.text('Upload to server?'), findsOneWidget);
      expect(find.textContaining('Example.pdf'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      await result;
      expect(client.created, isEmpty);
      await show(t, active: false);
      await drop();
      await t.pumpAndSettle();
      expect(find.text('Upload to server?'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );
}
