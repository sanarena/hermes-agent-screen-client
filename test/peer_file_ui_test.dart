import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/peer_desktop.dart';
import 'package:hermes_screens/peer_files.dart';
import 'package:hermes_screens/peer_stream.dart';
import 'package:hermes_screens/session.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Job extends Fake implements PeerFileJob {
  _Job(this.mode);
  @override
  final String mode;
  @override
  bool get canceled => false;
  @override
  bool get finishing => false;
  @override
  void Function(String, double)? progress;
  @override
  Future<List<String>> run() async {
    await Future<void>.delayed(const Duration(milliseconds: 80));
    return mode == 'copy' ? ['/fixture/Example.txt'] : [];
  }
}

class _Peer extends PeerStream {
  @override
  final bool iosHost;
  @override
  bool get macHost => !iosHost;
  @override
  bool get allowControl => !iosHost;
  @override
  bool get fileBatches => true;
  @override
  bool get canTransfer => true;
  @override
  bool get quickFiles => macHost;
  @override
  Future<void> get stopped => Future.value();
  _Peer(DirectDevice device, this.iosHost) : super(device, (_, _, _) {}) {
    width = 1920;
    height = 1080;
  }
  final actions = <String>[];
  @override
  PeerFileJob fileJob(
    String mode, {
    List<String>? paths,
    String? destination,
    FileOffer? offer,
    int? revision,
  }) {
    if (mode == 'copy') {
      expect(offer?.plan.roots, ['Example.txt']);
      expect(revision, 1);
    }
    if (mode == 'paste') {
      expect(paths, ['/fixture/Example.txt']);
    }
    actions.add(mode);
    return _Job(mode);
  }

  @override
  Future<Object?> transfer(String? text, Uint8List? bytes) async => FileOffer({
    'id': 'test',
    'entries': [
      ['Example.txt', 5],
    ],
  });
}

void main() {
  for (final phone in [true, false]) {
    testWidgets(
      phone
          ? 'View-only phone can approve clipboard sharing without granting control'
          : 'Mobile Copy shows a shelf and Paste asks before sending the selected files',
      (t) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(390, 844);
        addTearDown(t.view.reset);
        SharedPreferences.setMockInitialValues({});
        final uri = Uri.parse('rtc://test.invalid:5943');
        final device = DirectDevice(DeviceKind.rtc, uri);
        final server = Server('Sample', uri, '', () {}, device: device);
        late Session session;
        try {
          await t.pumpWidget(
            MaterialApp(
              home: Viewer(
                server,
                'Desktop',
                start: false,
                watch: phone,
                onStatus: (value) => session = value,
                onClose: (_) {},
              ),
            ),
          );
          await t.pumpAndSettle();
          final peer = _Peer(device, phone);
          session.rfb = peer;
          session.active = true;
          session.control = !phone;
          session.update();
          await t.pumpAndSettle();
          expect(session.canSend, !phone);
          await t.tap(find.byTooltip('Screen settings'));
          await t.pumpAndSettle();
          await t.drag(find.byType(ListView).last, const Offset(0, -920));
          await t.pumpAndSettle();
          expect(find.text('File transfer'), findsOneWidget);
          expect(
            find.text(
              separateFolderPicker ? 'Send files' : 'Send files and folders',
            ),
            findsOneWidget,
          );
          if (phone) {
            expect(find.text('Copy phone clipboard'), findsOneWidget);
            await t.ensureVisible(find.text('Send my clipboard'));
            await t.pumpAndSettle();
            await t.tap(find.text('Send my clipboard'));
            await t.pumpAndSettle();
            expect(peer.actions, ['sendClipboard']);
            expect(find.text('Copied to the phone'), findsOneWidget);
            expect(session.canSend, isFalse);
          } else {
            expect(find.textContaining('usual shortcuts'), findsOneWidget);
            Navigator.of(t.element(find.text('File transfer'))).pop();
            await t.pumpAndSettle();
            t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              FileClipboard.channel,
              (call) async => switch (call.method) {
                'count' => 1,
                'readFiles' => ['/fixture/Example.txt'],
                _ => null,
              },
            );
            await t.tap(find.byTooltip('Copy selection'));
            await t.pumpAndSettle();
            expect(peer.actions, ['copy']);
            expect(find.text('Drag or copy 1'), findsOneWidget);
            await t.tap(find.byTooltip('Paste'));
            await t.pumpAndSettle();
            expect(find.text('Example.txt'), findsOneWidget);
            expect(peer.actions, ['copy']);
            await t.tap(find.widgetWithText(FilledButton, 'Paste'));
            await t.pumpAndSettle();
            expect(peer.actions, ['copy', 'paste']);
          }
        } finally {
          await t.pumpWidget(const SizedBox());
          await t.pump(const Duration(seconds: 3));
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }
}
