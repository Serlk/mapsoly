// Finds Link devices through BlueZ on this machine; skipped unless
// MAPSOLY_BLUEZ_SCAN is set. Discovery only: nothing is paired.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mapsoly/link/link_ble_bluez.dart';

void main() {
  test(
    'BlueZ finds a Mapsoly Link device',
    () async {
      final found = await BluezLinkBle().scan(
        time: const Duration(seconds: 6),
      );
      // ignore: avoid_print
      print([
        for (final d in found) '${d.name} paired=${d.paired} rssi=${d.rssi}',
      ]);
      expect(found, isNotEmpty);
    },
    skip: Platform.environment['MAPSOLY_BLUEZ_SCAN'] == null
        ? 'MAPSOLY_BLUEZ_SCAN not set'
        : false,
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
