// Against a real Mapsoly Mini on USB; skipped unless MAPSOLY_MINI_PORT is
// set (e.g. /dev/ttyACM0). Prints counts only, never the addresses heard.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mapsoly/link/link_session.dart';
import 'package:mapsoly/link/link_transport.dart';
import 'package:mapsoly/link/link_wifi.dart';

void main() {
  final port = Platform.environment['MAPSOLY_MINI_PORT'];
  test(
    'Mini over USB: hello, battery, Wi-Fi sweeps into the merged scanner',
    () async {
      final feed = LinkWifiFeed();
      final session = LinkSession(
        () => SerialLinkTransport.open(port!),
        id: 'usb',
        onMessage: (s, m) => feed.add(m, source: s.id),
      );
      final sweeps = <DateTime>[];
      final sub = feed.updates.listen((s) => sweeps.add(s.receivedAt));
      session.start();
      final until = DateTime.now().add(const Duration(seconds: 25));
      while (DateTime.now().isBefore(until) && sweeps.length < 4) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      final merged = MergedWifiScanner(null, feed);
      final seen = await merged.getObservations();
      final gaps = [
        for (var i = 1; i < sweeps.length; i++)
          sweeps[i].difference(sweeps[i - 1]).inMilliseconds,
      ];
      // ignore: avoid_print
      print(
        'state=${session.state} err=${session.lastError} hello=${session.hello?.name} '
        '${session.hello?.firmware} caps=${session.hello?.caps} '
        'battery=${session.battery?.percent}% '
        'sweeps=${sweeps.length} gaps(ms)=$gaps aps=${seen.length} '
        'with dBm=${seen.where((o) => o.signalDbm != null).length} '
        'backend=${merged.backend}',
      );
      await sub.cancel();
      await session.stop();
      expect(session.hello?.kind, 'mini');
      expect(sweeps.length, greaterThanOrEqualTo(2));
      expect(seen, isNotEmpty);
    },
    skip: port == null ? 'MAPSOLY_MINI_PORT not set' : false,
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
