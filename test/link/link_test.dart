import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mapsoly/link/link_line.dart';
import 'package:mapsoly/link/link_session.dart';
import 'package:mapsoly/link/link_transport.dart';
import 'package:mapsoly/link/link_wifi.dart';
import 'package:mapsoly/positioning/models.dart';
import 'package:mapsoly/positioning/sources/sources.dart';

// Synthetic access points only (locally administered addresses).
const _a = '02aa00000001', _b = '02aa00000002', _c = '02aa00000003';

class _FakeTransport implements LinkTransport {
  final input_ = StreamController<List<int>>();
  final written = <String>[];
  bool closed = false;

  void device(String body) => input_.add(
    utf8.encode(LinkMessage.parse('\$$body')!.format()),
  );

  @override
  Stream<List<int>> get input => input_.stream;

  @override
  Future<void> write(List<int> bytes) async => written.add(utf8.decode(bytes));

  @override
  Future<void> close() async {
    closed = true;
    await input_.close();
  }
}

class _FakeScanner implements WifiScanner {
  List<WifiObservation> scan = const [];
  int requests = 0;

  @override
  String get backend => 'fake';
  @override
  bool get reportsDbm => false;
  @override
  Future<bool> requestScan() async {
    requests++;
    return true;
  }

  @override
  Future<List<WifiObservation>> getObservations({
    Duration maxAge = const Duration(seconds: 30),
  }) async => scan;
  @override
  Future<void> close() async {}
}

void main() {
  group('LinkMessage', () {
    test('formats with the checksum the firmware computes', () {
      // XOR of "MLBAT,3870,62,dis", as proto.h wraps it.
      final line = const LinkMessage('MLBAT', ['3870', '62', 'dis']).format();
      expect(line, startsWith(r'$MLBAT,3870,62,dis*'));
      expect(line, endsWith('\r\n'));
      expect(LinkMessage.parse(line)!.fields, ['3870', '62', 'dis']);
    });

    test('takes a line without checksum, drops a wrong one', () {
      expect(LinkMessage.parse(r'$MLPNG')!.type, 'MLPNG');
      expect(LinkMessage.parse(r'$MLBAT,1,2,dis*00'), isNull);
      expect(LinkMessage.parse(r'$GPGGA,1,2'), isNull);
      expect(LinkMessage.parse(r'$MLSHOT,1'), isNull);
    });

    test('cleans text fields', () {
      final m = LinkMessage.parse(
        const LinkMessage('MLNAV', ['right', '350', 'Улица, 5*']).format(),
      )!;
      expect(m[2], 'Улица; 5 ');
      expect(m[7], '');
    });

    test('joins lines cut anywhere', () async {
      final bytes = utf8.encode('\$MLPNG*0E\r\n\$MLSTL,1\r\n\$MLSTL,0\n');
      final chunks = [
        bytes.sublist(0, 3),
        bytes.sublist(3, 14),
        bytes.sublist(14),
      ];
      final lines = await Stream<List<int>>.fromIterable(
        chunks,
      ).transform(const LinkLineSplitter()).toList();
      expect(lines, [r'$MLPNG*0E', r'$MLSTL,1', r'$MLSTL,0']);
    });
  });

  group('LinkWifiFeed', () {
    test('puts parts of a sweep together', () {
      var now = DateTime(2026, 12, 9, 12);
      final feed = LinkWifiFeed(now: () => now);
      feed.add(LinkMessage.parse('\$MLWIF,1000,7,1,2,$_a:-50:6,$_b:-70:11')!);
      expect(feed.last, isNull);
      feed.add(LinkMessage.parse('\$MLWIF,1000,7,2,2,$_c:-90:1')!);
      expect(feed.last!.observations, hasLength(3));
      final o = feed.observations().firstWhere((o) => o.bssid.endsWith('01'));
      expect(o.bssid, '02:aa:00:00:00:01');
      expect(o.signalDbm, -50);
      expect(o.frequencyMhz, 2437);
      now = now.add(const Duration(seconds: 3));
      expect(feed.observations().first.age, const Duration(seconds: 3));
      expect(feed.observations(maxAge: const Duration(seconds: 2)), isEmpty);
    });

    test('drops a sweep with a missing part', () {
      final feed = LinkWifiFeed();
      feed.add(LinkMessage.parse('\$MLWIF,1000,7,1,3,$_a:-50:6')!);
      feed.add(LinkMessage.parse('\$MLWIF,1000,7,3,3,$_c:-90:1')!);
      expect(feed.last, isNull);
    });

    test('an empty sweep counts: nothing heard', () {
      final feed = LinkWifiFeed();
      feed.add(LinkMessage.parse(r'$MLWIF,1000,8,1,1')!);
      expect(feed.last!.observations, isEmpty);
    });

    test('keeps the latest hearing of each access point', () {
      var now = DateTime(2026, 12, 9, 12);
      final feed = LinkWifiFeed(now: () => now);
      feed.add(LinkMessage.parse('\$MLWIF,1,1,1,1,$_a:-80:6')!);
      now = now.add(const Duration(seconds: 3));
      feed.add(LinkMessage.parse('\$MLWIF,2,2,1,1,$_a:-60:6')!);
      final list = feed.observations();
      expect(list, hasLength(1));
      expect(list.single.signalDbm, -60);
      expect(list.single.age, Duration.zero);
    });
  });

  group('MergedWifiScanner', () {
    test('device sweeps and the phone scan, each AP once', () async {
      final now = DateTime(2026, 12, 9, 12);
      final feed = LinkWifiFeed(now: () => now);
      final phone = _FakeScanner()
        ..scan = [
          // Heard by both: the device's dBm wins over a phone percentage
          // that is not clearly fresher.
          const WifiObservation(
            bssid: '02:aa:00:00:00:01',
            signalPercent: 50,
            age: Duration(seconds: 2),
          ),
          // Only the phone (5 GHz).
          const WifiObservation(
            bssid: '02:aa:00:00:00:09',
            frequencyMhz: 5180,
            signalPercent: 40,
          ),
        ];
      feed.add(LinkMessage.parse('\$MLWIF,1,1,1,1,$_a:-55:6,$_b:-75:1')!);
      var on = true;
      final merged = MergedWifiScanner(
        phone,
        feed,
        enabled: () => on,
        now: () => now,
      );
      final list = await merged.getObservations();
      expect(list.map((o) => o.bssid).toSet(), {
        '02:aa:00:00:00:01',
        '02:aa:00:00:00:02',
        '02:aa:00:00:00:09',
      });
      expect(
        list.firstWhere((o) => o.bssid.endsWith('01')).signalDbm,
        -55,
      );
      expect(merged.backend, 'fake+link');
      on = false;
      expect(await merged.getObservations(), hasLength(2));
      expect(merged.backend, 'fake');
    });

    test('the phone is asked to scan at its own pace only', () async {
      var now = DateTime(2026, 12, 9, 12);
      final phone = _FakeScanner();
      final merged = MergedWifiScanner(phone, LinkWifiFeed(), now: () => now);
      await merged.requestScan();
      now = now.add(const Duration(seconds: 3));
      await merged.requestScan();
      expect(phone.requests, 1);
      now = now.add(const Duration(seconds: 3));
      await merged.requestScan();
      expect(phone.requests, 2);
    });

    test('says when a sweep arrives', () async {
      final feed = LinkWifiFeed();
      final merged = MergedWifiScanner(null, feed);
      final got = merged.updates.first;
      feed.add(LinkMessage.parse('\$MLWIF,1,1,1,1,$_a:-55:6')!);
      await got.timeout(const Duration(seconds: 1));
    });
  });

  group('LinkSession', () {
    test('greets, asks for Wi-Fi, reads what the device reports', () async {
      final t = _FakeTransport();
      final got = <LinkMessage>[];
      final s = LinkSession(
        () async => t,
        id: 'test',
        onMessage: (_, m) => got.add(m),
        now: () => DateTime(2026, 12, 9, 12, 30, 5),
      );
      s.start();
      await pumpEventQueue();
      expect(s.state, LinkState.connected);
      final sent = t.written.map((l) => LinkMessage.parse(l)!).toList();
      expect(sent.map((m) => m.type), ['MLHEL', 'MLTIM', 'MLSUB']);
      expect(sent[1][0], '2026-12-09T12:30:05');
      expect(sent[2].fields, ['WIF', '1']);

      t.device('MLHEL,1,mini,Mapsoly Mini,0.4.0,imu+bat+wifi');
      t.device('MLBAT,3950,71,dis');
      t.device('MLWIF,5,3,1,2,$_a:-50:6');
      t.device('MLWIF,5,3,2,2,$_b:-60:6');
      await pumpEventQueue();
      expect(s.hello!.name, 'Mapsoly Mini');
      expect(s.hello!.caps, contains('wifi'));
      expect(s.battery!.percent, 71);
      expect(s.battery!.charging, isFalse);
      expect(s.wifiSweeps, 1);
      expect(s.wifiLastCount, 2);
      expect(got.where((m) => m.type == 'MLWIF'), hasLength(2));

      s.setWantWifi(false);
      await pumpEventQueue();
      expect(LinkMessage.parse(t.written.last)!.fields, ['WIF', '0']);
      await s.stop();
      expect(t.closed, isTrue);
      expect(s.state, LinkState.off);
    });

    testWidgets('tries again when the device cannot be reached', (
      tester,
    ) async {
      var tries = 0;
      final s = LinkSession(() async {
        tries++;
        throw StateError('away');
      }, id: 'x');
      s.start();
      await tester.pump();
      expect(s.state, LinkState.waiting);
      expect(tries, 1);
      await tester.pump(const Duration(seconds: 2));
      expect(tries, 2);
      await tester.pump(const Duration(seconds: 4));
      expect(tries, 3);
      await s.stop();
    });
  });
}
