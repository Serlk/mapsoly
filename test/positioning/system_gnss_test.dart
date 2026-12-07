import 'dart:async';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mapsoly/positioning/positioning.dart';

void main() {
  test('the reason is put in words; unknown ones are left out', () {
    expect(
      const SystemGnssVerdict('suspect', 'still: 33 m/s').reasonText,
      contains('телефон лежит'),
    );
    expect(
      const SystemGnssVerdict('suspect', 'network: 55 km').reasonText,
      contains('Wi-Fi'),
    );
    expect(const SystemGnssVerdict('suspect', 'turn').reasonText, isNotEmpty);
    expect(const SystemGnssVerdict('suspect', 'novelty').reasonText, isEmpty);
    expect(const SystemGnssVerdict('ok', '').suspect, isFalse);
    expect(const SystemGnssVerdict('off', '').suspect, isFalse);
  });

  test('the notifier passes the system verdict on to the details', () async {
    final db = LocationDb.inMemory();
    final engine = PositioningEngine(db: db);
    final system = StreamController<SystemGnssVerdict>();
    final notifier = PositioningNotifier(engine, system: system.stream);
    var details = 0, map = 0;
    notifier.details.addListener(() => details++);
    notifier.addListener(() => map++);
    expect(notifier.systemGnss, isNull);

    system.add(const SystemGnssVerdict('suspect', 'still: 33 m/s'));
    await Future<void>.delayed(Duration.zero);
    expect(notifier.systemGnss!.suspect, isTrue);
    expect(details, 1);
    // The map shows that the satellites are doubted: told once.
    expect(map, 1);
    // The same again changes nothing.
    system.add(const SystemGnssVerdict('suspect', 'still: 33 m/s'));
    await Future<void>.delayed(Duration.zero);
    expect(details, 1);
    expect(map, 1);

    system.add(const SystemGnssVerdict('ok', ''));
    await Future<void>.delayed(Duration.zero);
    expect(notifier.systemGnss!.suspect, isFalse);
    expect(details, 2);

    notifier.dispose();
    await system.close();
    await engine.dispose();
  });

  test('the system\'s network position as a coarse estimate', () {
    final p = networkReferenceFrom(
      DBusStruct([
        const DBusDouble(10.5),
        const DBusDouble(20.5),
        const DBusDouble(30),
        const DBusString('3GPP'),
        const DBusInt64(1795800000),
      ]),
    )!;
    expect(p.lat, 10.5);
    expect(p.accuracyM, 50); // never better than 50 m
    expect(p.source, PositionSource.cell);
    expect(p.timestamp.millisecondsSinceEpoch, 1795800000 * 1000);
    // None yet.
    expect(
      networkReferenceFrom(
        DBusStruct([
          const DBusDouble(double.nan),
          const DBusDouble(double.nan),
          const DBusDouble(-1),
          const DBusString(''),
          const DBusInt64(0),
        ]),
      ),
      isNull,
    );
  });
}
