import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/peer_host.dart';
import 'package:hermes_screens/peer_signal.dart';
import 'package:hermes_screens/relay.dart';

class _Live extends LiveTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

void main() {
  _Live();
  test('relay prefers loopback for the local ICE hop, then Wi-Fi over VPN', () {
    final vpn = InternetAddress('10.0.0.3');
    final wifi = InternetAddress('192.0.2.3');
    final rank = relayRouteRank(wifi, 'en0', vpn);
    expect(
      relayRouteRank(InternetAddress.loopbackIPv4, 'lo0', wifi),
      lessThan(rank),
    );
    expect(
      relayRouteRank(InternetAddress.loopbackIPv6, 'lo0', wifi),
      lessThan(rank),
    );
    expect(rank, lessThan(relayRouteRank(vpn, 'utun0', vpn)));
    expect(rank, lessThan(relayRouteRank(vpn, 'wg0', null)));
  });
  test(
    'relay only uses local UDP candidates and ranks independently of SDP order',
    () async {
      final media = RelayMedia();
      addTearDown(media.close);
      await media.prepare(
        'a=candidate:1 1 udp 500 192.0.2.20 50123 typ host\r\n'
        'a=candidate:2 1 udp 400 ::1 50123 typ host\r\n'
        'a=candidate:3 1 udp 100 127.0.0.1 50123 typ host\r\n',
      );
      expect(media.candidate, contains(' 127.0.0.1 '));
    },
  );
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'Support code accepts the printed groups without ambiguous characters',
    () {
      for (var i = 0; i < 100; i++) {
        final code = newPairCode();
        expect(code.length, 8);
        expect(displayCode(code).length, 9);
        expect(validCode(displayCode(code).toLowerCase()), isTrue);
        expect(normalizeCode(displayCode(code)), code);
      }
      expect(validCode('0000-OOOO'), isFalse);
    },
  );
  test(
    'Remote cards remember only permanent grants in secure storage',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      final id = 'a' * 32;
      final url = Uri.parse('rtc://$id.$id.relay.invalid:5943');
      final pin = 'b' * 64;
      final server = Server(
        'Remote',
        url,
        pin,
        library.cache,
        device: DirectDevice(DeviceKind.rtc, url, fingerprint: pin),
      );
      final credential = peerSecret();
      await server.unlockDevice(credential, remember: true);
      library.install(server);
      expect(prefs.getString('servers'), isNot(contains(credential)));
      final card = Library(prefs).servers.single;
      await card.restoringPassword;
      expect(card.device!.password, credential);
      expect(relayId(card.device!.address), '$id$id');
      expect(card.device!.fingerprint, pin);
      await card.unlockDevice(peerSecret(), remember: false);
      final temporary = Library(prefs).servers.single;
      await temporary.restoringPassword;
      expect(temporary.locked, true);
      expect(temporary.device!.password, isNull);
    },
  );
  test('The relayed offer preserves the media description but replaces routes', () {
    const sdp =
        'm=video 9 RTP/AVP 96\r\na=mid:0\r\na=candidate:1 1 udp 10 192.0.2.1 9999 typ host\r\na=remote-candidates:1 192.0.2.2 8888\r\na=end-of-candidates\r\n';
    expect(
      RelayMedia.withoutCandidates(sdp),
      'm=video 9 RTP/AVP 96\r\na=mid:0\r\n',
    );
  });
  test(
    'Changing trust clears persisted devices and all previous grants',
    () async {
      final host = PeerHost();
      addTearDown(host.dispose);
      await host.bindTest(await PeerIdentity.create());
      final address = Uri.parse('rtc://${host.endpoint}');
      final first = host.code!;
      final a = await PeerSignal.enroll(address, host.pin, displayCode(first));
      expect(a.permanent, isTrue);
      expect(host.devices.containsKey(digest(a.token)), isTrue);
      await host.renew(permanent: false);
      expect(host.devices, isEmpty);
      expect(host.code, isNot(first));
      await expectLater(
        PeerSignal.pair(address, host.pin, first),
        throwsA(isA<Problem>()),
      );
      final b = await PeerSignal.enroll(address, host.pin, host.code!);
      expect(b.permanent, isFalse);
      final saved = await const FlutterSecureStorage().read(
        key: 'webrtc.host.devices.v1',
      );
      expect(jsonDecode(saved!), isEmpty);
      expect(host.devices.containsKey(digest(b.token)), isTrue);
      host.stop();
      expect(host.devices, isEmpty);
    },
  );
  test(
    'Relay pairs over pinned inner TLS and revokes LAN and remote access',
    () async {
      final host = PeerHost();
      addTearDown(host.dispose);
      await host.bindTest(await PeerIdentity.create(), remote: true);
      for (int i = 0; i < 150 && !host.online; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(host.online, true);
      final code = host.code!;
      // Simulate the OS switching network paths. Keep the same code and
      // host identity while replacing the registration socket.
      await host.networkChanged();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      for (int i = 0; i < 150 && !host.online; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(host.online, true);
      expect(host.code, code);
      final record = await findRemote(displayCode(code));
      expect(record.pin, host.pin);
      final result = await PeerSignal.enroll(record.address, record.pin, code);
      expect(result.permanent, true);
      expect(host.devices.keys.single, digest(result.token));
      await host.renew(permanent: false);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await expectLater(findRemote(code), throwsA(isA<Problem>()));
      final remote = PeerSignal(record.address, record.pin);
      addTearDown(remote.close);
      await expectLater(
        remote.request('/connect', {}, token: result.token),
        throwsA(isA<Problem>()),
      );
      final next = await findRemote(host.code!);
      final b = await PeerSignal.enroll(next.address, next.pin, host.code!);
      expect(b.permanent, false);
      expect(host.devices.keys.single, digest(b.token));
      await host.renew();
      expect(host.devices, isEmpty);
    },
    skip: !const bool.fromEnvironment('LIVE_RELAY'),
  );
}
