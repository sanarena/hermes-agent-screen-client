import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/peer_host.dart';
import 'package:hermes_screens/peer_signal.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Binding extends LiveTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

void main() {
  _Binding();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });
  test('Direct WebRTC addresses and network selection', () {
    expect(
      deviceAddress('host.test', DeviceKind.rtc).toString(),
      'rtc://host.test:5943',
    );
    for (final input in [
      'https://host.test',
      'rtc://name@host.test',
      'host.test:0',
      'host.test?a=secret',
      'host.test/path',
    ]) {
      expect(
        () => deviceAddress(input, DeviceKind.rtc),
        throwsA(isA<Problem>()),
      );
    }
    for (final address in [
      '10.0.0.4',
      '192.168.3.8',
      '172.31.0.2',
      '100.64.5.1',
    ]) {
      expect(privateNetwork(InternetAddress(address)), isTrue);
    }
    for (final address in [
      '127.0.0.1',
      '::1',
      '0.0.0.0',
      '172.32.0.1',
      '100.128.0.1',
      '203.0.113.8',
    ]) {
      expect(privateNetwork(InternetAddress(address)), isFalse);
    }
  });
  test('Host is opt-in. Pairing is pinned, single-use and revocable', () async {
    final host = PeerHost();
    addTearDown(host.dispose);
    expect(host.running, isFalse);
    expect(host.allowControl, isFalse);
    final identity = await PeerIdentity.create();
    expect(identity.expired, isFalse);
    await host.bindTest(identity);
    final url = Uri.parse('rtc://${host.endpoint}');
    final pin = await inspectCertificate(url);
    expect(pin, identity.pin);
    final code = host.code!;
    await expectLater(
      PeerSignal.pair(url, digest('other'), code),
      throwsA(isA<HandshakeException>()),
    );
    expect(host.devices, isEmpty);
    final key = await PeerSignal.pair(url, pin, code);
    expect(host.code, isNull);
    expect(host.devices.keys.single, digest(key));
    await expectLater(PeerSignal.pair(url, pin, code), throwsA(isA<Problem>()));
    final signal = PeerSignal(url, pin);
    addTearDown(signal.close);
    for (final path in ['/copy', '/paste', '/receive', '/send']) {
      await expectLater(signal.post(path, token: key), throwsA(isA<Problem>()));
    }
    // The permanent pairing alone must not turn a stale return into a new call.
    await expectLater(
      signal.request('/connect', {'resume': 'expired'}, token: key),
      throwsA(isA<Problem>().having((e) => e.code, 'status', 410)),
    );
    expect(host.connected, isNull);
    await host.revoke(host.devices.keys.single);
    expect(host.devices, isEmpty);
    await expectLater(
      signal.request('/connect', {}, token: key),
      throwsA(
        isA<Problem>().having((e) => e.message, 'error', contains('pairing')),
      ),
    );
    host.invite();
    for (var i = 0; i < 5; i++) {
      await expectLater(
        PeerSignal.pair(url, pin, 'wrong'),
        throwsA(isA<Problem>()),
      );
    }
    expect(host.code, isNull);
    host.invite();
    host.stop();
    expect(host.running, isFalse);
    expect(host.code, isNull);
    expect(host.connected, isNull);
    await expectLater(inspectCertificate(url), throwsA(isA<SocketException>()));
  });
  test(
    'Remembered pairing restores without a secret in card metadata',
    () async {
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      final url = deviceAddress('desk.local', DeviceKind.rtc);
      final pin = digest('certificate'), credential = peerSecret();
      final server = library.add(
        'Desk',
        url,
        pin,
        device: DirectDevice(DeviceKind.rtc, url, fingerprint: pin),
      );
      await server.unlockDevice(credential, remember: true);
      library.cache();
      expect(prefs.getString('servers'), isNot(contains(credential)));
      final restored = Library(prefs).servers.single;
      await restored.restoringPassword;
      expect(restored.device?.peer, isTrue);
      expect(restored.device?.fingerprint, pin);
      expect(restored.device?.password, credential);
      expect(restored.locked, isFalse);
    },
  );
  test(
    'Transfers never overwrite and remove cancelled or truncated files',
    () async {
      final folder = await Directory.systemTemp.createTemp('peer-files-');
      addTearDown(() => folder.delete(recursive: true));
      final dest = File('${folder.path}/file');
      Future<void> save(int size, bool active) =>
          savePeerFile(dest, Stream.value([1, 2]), size, () => active);
      await expectLater(save(2, false), throwsA(isA<Problem>()));
      await expectLater(save(3, true), throwsA(isA<Problem>()));
      await expectLater(save(maxPeerFile + 1, true), throwsA(isA<Problem>()));
      expect(await dest.exists(), isFalse);
      await save(2, true);
      await expectLater(save(2, true), throwsA(isA<FileSystemException>()));
      expect(await dest.readAsBytes(), [1, 2]);
    },
  );
}
