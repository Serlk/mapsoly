// The checks added with the shared integrity specification (Titan 2 system
// and this app: docs/positioning.md §7).
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:mapsoly/positioning/geo.dart';
import 'package:mapsoly/positioning/gnss_reports.dart';
import 'package:mapsoly/positioning/gnss_sanity.dart';
import 'package:mapsoly/positioning/models.dart';
import 'package:mapsoly/positioning/nmea.dart';

const lat0 = 10.0, lon0 = 20.0;
final t0 = DateTime.utc(2026, 12, 1, 12);
final proj = LocalProjection(lat0, lon0);

/// A believable sky over two constellations.
final realSky = [
  for (final (i, c) in [47.0, 44.0, 41.0, 38.0, 35.0, 31.0, 28.0].indexed)
    GnssSatellite(system: GnssSystem.gps, prn: i + 1, cn0: c, used: true),
  for (final (i, c) in [45.0, 40.0, 37.0, 33.0, 29.0, 26.0].indexed)
    GnssSatellite(system: GnssSystem.glonass, prn: 65 + i, cn0: c, used: true),
];

GnssFix fix(
  int t, {
  double east = 0,
  double north = 0,
  double? speed = 0,
  double? course,
  List<GnssSatellite>? sky,
  DateTime? networkTime,
  int ms = 0,
}) => GnssFix(
  valid: true,
  receivedAt: t0.add(Duration(seconds: t, milliseconds: ms)),
  lat: proj.lat(north),
  lon: proj.lon(east),
  accuracyM: 5,
  speedMps: speed,
  courseDeg: course,
  time: t0.add(Duration(seconds: t, milliseconds: ms)),
  networkTime: networkTime,
  satellites: sky ?? realSky,
);

DateTime at(int t) => t0.add(Duration(seconds: t));

void main() {
  group('uniform signal levels', () {
    test('caught within one constellation when the mix looks like a sky', () {
      // Every GPS satellite at 45, every GLONASS one at 31: altogether the
      // spread is 7 dB-Hz, within each constellation under one.
      final spoofed = [
        for (var i = 0; i < 7; i++)
          GnssSatellite(
            system: GnssSystem.gps,
            prn: i + 1,
            cn0: 45.0 + (i.isEven ? 0.4 : -0.4),
            used: true,
          ),
        for (var i = 0; i < 6; i++)
          GnssSatellite(
            system: GnssSystem.glonass,
            prn: 65 + i,
            cn0: 31.0 + (i.isEven ? 0.5 : -0.5),
            used: true,
          ),
      ];
      final c = GnssSanityChecker();
      expect(c.check(fix(0, sky: spoofed)).verdict, GnssVerdict.ok);
      expect(c.check(fix(1, sky: spoofed)).verdict, GnssVerdict.ok);
      final h = c.check(fix(2, sky: spoofed));
      expect(h.cn0StdDev, greaterThan(6));
      expect(h.verdict, GnssVerdict.suspect);
      expect(h.anomalies.map((a) => a.code), contains('uniform'));
    });

    test('a real sky in each constellation is left alone', () {
      final c = GnssSanityChecker();
      for (var t = 0; t < 30; t++) {
        expect(c.check(fix(t)).usable, isTrue, reason: 't=$t');
      }
    });

    test('fewer than six of a constellation say nothing', () {
      final few = [
        for (var i = 0; i < 5; i++)
          GnssSatellite(system: GnssSystem.galileo, prn: i + 1, cn0: 40),
        ...realSky,
      ];
      final c = GnssSanityChecker();
      for (var t = 0; t < 10; t++) {
        expect(c.check(fix(t, sky: few)).usable, isTrue);
      }
    });
  });

  group('Doppler speed against the positions', () {
    test('positions running away from the reported speed are motion', () {
      final c = GnssSanityChecker();
      GnssHealth? h;
      // It says 10 m/s; its positions go 30 m a second. The first three
      // fixes after the receiver starts are not judged; then five in a row.
      for (var t = 0; t < 12; t++) {
        h = c.check(fix(t, east: 30.0 * t, speed: 10, course: 90));
        expect(
          h.anomalies.contains(GnssAnomaly.impossibleMotion),
          t >= 7,
          reason: 't=$t',
        );
      }
      expect(h!.verdict, GnssVerdict.suspect);
    });

    test('an honest drive agrees with itself', () {
      final c = GnssSanityChecker();
      var east = 0.0;
      for (var t = 0; t < 120; t++) {
        // Speeding up and slowing down, 1 to 29 m/s.
        final v = 15.0 + 14 * math.sin(t / 8);
        east += v;
        expect(
          c.check(fix(t, east: east, speed: v, course: 90)).anomalies,
          isNot(contains(GnssAnomaly.impossibleMotion)),
          reason: 't=$t',
        );
      }
    });
  });

  test('the first fixes after the receiver starts are not judged', () {
    final c = GnssSanityChecker();
    // A device on a table: the receiver's first speed is wild.
    final speeds = [34.0, 0.0, 0.0, 0.0, 0.0, 0.0];
    for (var t = 0; t < speeds.length; t++) {
      expect(c.check(fix(t, speed: speeds[t])).usable, isTrue, reason: 't=$t');
    }
    // After a silence it starts again.
    expect(c.check(fix(30, speed: 30)).usable, isTrue);
    expect(c.check(fix(31, speed: 0)).usable, isTrue);
  });

  test('lying still while the position creeps away is caught', () {
    final c = GnssSanityChecker();
    for (var t = 0; t < 10; t++) {
      expect(c.check(fix(t)).usable, isTrue);
    }
    // Comes to rest at 10 s; a spoofer then drags the position off at
    // 3 m/s, saying the device stands.
    GnssHealth? h;
    for (var t = 10; t < 60; t++) {
      c.noteStill(at(t));
      h = c.check(fix(t, east: 3.0 * (t - 10)));
    }
    expect(h!.anomalies.map((a) => a.code), contains('still'));
    expect(h.verdict, GnssVerdict.suspect);
  });

  group('clock', () {
    test('the receiver off network time is suspect', () {
      final c = GnssSanityChecker();
      for (var t = 0; t < 3; t++) {
        expect(c.check(fix(t, networkTime: at(t))).usable, isTrue);
      }
      final h = c.check(
        fix(3, networkTime: at(3).subtract(const Duration(seconds: 9))),
      );
      expect(h.anomalies.map((a) => a.code), contains('clock'));
      expect(h.verdict, GnssVerdict.suspect);
    });

    test('a second or two is no matter, and no network time says nothing', () {
      final c = GnssSanityChecker();
      for (var t = 0; t < 30; t++) {
        final net = t.isEven ? at(t).add(const Duration(seconds: 2)) : null;
        expect(c.check(fix(t, networkTime: net)).usable, isTrue);
      }
    });
  });

  group('interference', () {
    test('the engine\'s own indicator ten epochs running: a hint only', () {
      final c = GnssSanityChecker();
      GnssHealth? h;
      for (var t = 0; t < 12; t++) {
        c.noteJamming(const JammingSample(indicator: 2), at(t));
        h = c.check(fix(t));
        expect(h.jammingSuspected, t >= 9, reason: 't=$t');
      }
      expect(h!.anomalies.map((a) => a.code), contains('agc'));
      expect(h.verdict, GnssVerdict.ok);
      expect(h.usable, isTrue);
      // Gone when it is.
      c.noteJamming(const JammingSample(indicator: 1), at(12));
      expect(c.check(fix(12)).jammingSuspected, isFalse);
    });

    test('the L1 gain at the engine\'s threshold, not in mode 3', () {
      final c = GnssSanityChecker();
      for (var t = 0; t < 10; t++) {
        c.noteJamming(const JammingSample(l1Gain: 13, l1Mode: 0), at(t));
        c.check(fix(t));
      }
      expect(c.health.jammingSuspected, isTrue);
      final d = GnssSanityChecker();
      for (var t = 0; t < 12; t++) {
        d.noteJamming(const JammingSample(l1Gain: 13, l1Mode: 3), at(t));
        d.check(fix(t));
      }
      expect(d.health.jammingSuspected, isFalse);
    });

    test('Android: L1 drops well below its median while L5 does not', () {
      final c = GnssSanityChecker();
      for (var t = 0; t < 60; t++) {
        c.noteJamming(
          JammingSample(l1Db: -2.0 + (t % 3) * 0.3, l5Db: -1, android: true),
          at(t),
        );
        expect(c.check(fix(t)).jammingSuspected, isFalse, reason: 't=$t');
      }
      for (var t = 60; t < 72; t++) {
        c.noteJamming(
          const JammingSample(l1Db: -11, l5Db: -1, android: true),
          at(t),
        );
        c.check(fix(t));
      }
      expect(c.health.jammingSuspected, isTrue);
      // Both bands down together: a strong signal nearby, not an L1
      // jammer.
      final d = GnssSanityChecker();
      for (var t = 0; t < 60; t++) {
        d.noteJamming(
          const JammingSample(l1Db: -2, l5Db: -1, android: true),
          at(t),
        );
        d.check(fix(t));
      }
      for (var t = 60; t < 72; t++) {
        d.noteJamming(
          const JammingSample(l1Db: -11, l5Db: -10, android: true),
          at(t),
        );
        d.check(fix(t));
      }
      expect(d.health.jammingSuspected, isFalse);
    });
  });

  group('the system\'s verdict', () {
    SystemGnssReport report(String line) =>
        SystemGnssReport.parse('\$$line*${nmeaChecksum(line)}')!;

    test('its radio, still and clock findings are taken over', () {
      final c = GnssSanityChecker();
      expect(c.check(fix(0)).usable, isTrue);
      c.noteSystem(
        report('PT2SP,suspect,radio+uniform,0,0,54488,6364,0,1,,6,0,6,0,0'),
        at(0),
      );
      final h = c.check(fix(1));
      expect(h.verdict, GnssVerdict.suspect);
      // The uniform levels are this app's own business: it judges them
      // itself.
      expect(h.anomalies.map((a) => a.code), ['radio']);
    });

    test('its rest flag feeds the still check', () {
      final c = GnssSanityChecker();
      GnssHealth? h;
      for (var t = 0; t < 12; t++) {
        c.noteSystem(report('PT2SP,ok,,0,0,,,1,0,,,,,,0'), at(t));
        h = c.check(fix(t, speed: t < 10 ? 0 : 20, east: 0));
      }
      expect(h!.anomalies.map((a) => a.code), contains('still'));
    });

    test('an ok verdict, or one about the levels only, changes nothing', () {
      final c = GnssSanityChecker();
      for (var t = 0; t < 10; t++) {
        c.noteSystem(report('PT2SP,suspect,uniform+motion,0,0,,,0,0'), at(t));
        expect(c.check(fix(t)).usable, isTrue);
      }
    });
  });

  group('the system\'s network position', () {
    PositionEstimate reference(int minutesOld, double east) => PositionEstimate(
      lat: proj.lat(0),
      lon: proj.lon(east),
      accuracyM: 60,
      source: PositionSource.cell,
      timestamp: at(0).subtract(Duration(minutes: minutesOld)),
    );

    test('compared as coarse up to 15 minutes old', () {
      final c = GnssSanityChecker();
      GnssHealth? h;
      for (var t = 0; t < 15; t++) {
        h = c.check(fix(t), systemRadio: reference(10, 40000));
      }
      expect(h!.anomalies.map((a) => a.code), contains('radio'));
      // 3 km is within what a coarse estimate may be off by.
      final d = GnssSanityChecker();
      for (var t = 0; t < 15; t++) {
        expect(
          d.check(fix(t), systemRadio: reference(10, 3000)).usable,
          isTrue,
        );
      }
      // Older than 15 minutes: no evidence.
      final e = GnssSanityChecker();
      for (var t = 0; t < 15; t++) {
        expect(
          e.check(fix(t), systemRadio: reference(20, 40000)).usable,
          isTrue,
        );
      }
    });

    test('the own database comes first', () {
      final own = PositionEstimate(
        lat: proj.lat(0),
        lon: proj.lon(10),
        accuracyM: 30,
        source: PositionSource.wifi,
        timestamp: at(0),
        transmittersUsed: 5,
      );
      final c = GnssSanityChecker();
      for (var t = 0; t < 15; t++) {
        expect(
          c.check(fix(t), radio: own, systemRadio: reference(1, 40000)).usable,
          isTrue,
        );
      }
    });
  });

  group('reports', () {
    test('the system\'s line, field by field', () {
      final r = SystemGnssReport.parse(
        '\$PT2SP,suspect,radio+uniform+motion+still,0,1,54488,6364,1,1,2,6,13,'
        '5.5,1,62*${nmeaChecksum('PT2SP,suspect,radio+uniform+motion+still,0,1,54488,6364,1,1,2,6,13,5.5,1,62')}',
      )!;
      expect(r.suspect, isTrue);
      expect(r.anomalies, ['radio', 'uniform', 'motion', 'still']);
      expect(r.unconfirmed, isFalse);
      expect(r.settled, isTrue);
      expect(r.radioDistanceM, 54488);
      expect(r.radioLimitM, 6364);
      expect(r.still, isTrue);
      expect(r.hidden, isTrue);
      expect(r.jamming.indicator, 2);
      expect(r.jamming.l1Db, 6);
      expect(r.jamming.l1Gain, 13);
      expect(r.jamming.l5Db, 5.5);
      expect(r.jamming.osnma, isTrue);
      expect(r.excludedNames, ['GPS', 'BeiDou', 'Galileo']);
    });

    test('empty fields, extra fields, and broken lines', () {
      const body = 'PT2SP,ok,,0,0,,,0,0,,,,,,0,new,more';
      final r = SystemGnssReport.parse('\$$body*${nmeaChecksum(body)}')!;
      expect(r.verdict, 'ok');
      expect(r.anomalies, isEmpty);
      expect(r.radioDistanceM, isNull);
      expect(r.jamming.isEmpty, isTrue);
      expect(SystemGnssReport.parse('\$PT2SP,ok,,0,0*00'), isNull);
      expect(GnssReport.parse('\$GNGGA,1*00'), isNull);
    });

    test('MediaTek interference lines', () {
      GnssReport? p(String body) =>
          GnssReport.parse('\$$body*${nmeaChecksum(body)}');
      final agc =
          p('PMTKAGC,102247.000,2914,3164,5632,5642,0,13,0,6,118,0')
              as JammingSample;
      expect([agc.l1Gain, agc.l1Mode, agc.l1Db], [13, 0, 6]);
      final ag5 =
          p('PMTKAG5,102247.000,5010,5035,0,2,0,7,109,0') as JammingSample;
      expect([ag5.l5Gain, ag5.l5Mode, ag5.l5Db], [2, 0, 7]);
      expect((p('PMTKSPF,2') as JammingSample).indicator, 2);
      expect((p('PMTKNMA,1') as JammingSample).osnma, isTrue);
      expect(agc.merge(ag5).l5Db, 7);
      expect(agc.merge(ag5).l1Gain, 13);
    });
  });

  test('a recorded spoofer: the app agrees with the system', () {
    // 60 s recorded on a Titan 2 under a spoofer on 2026-12-01, with the
    // system's verdict after every epoch. Moved to a made-up place (the
    // shape of the track is kept) and without the sky's geometry; the
    // receiver's other lines are left out.
    final lines = File(
      'test/positioning/data/spoof-loop-20261201-synthetic.nmea',
    ).readAsLinesSync();
    final parser = NmeaParser();
    final c = GnssSanityChecker();
    var epochs = 0, suspect = 0, firstSuspect = 0, same = 0, compared = 0;
    String? ours;
    final codes = <String>{};
    for (final line in lines) {
      final report = SystemGnssReport.parse(line);
      if (report != null) {
        if (ours != null) {
          compared++;
          if (report.verdict == ours) same++;
        }
        continue;
      }
      final raw = parser.addLine(line);
      if (raw == null) continue;
      epochs++;
      final h = c.check(
        GnssFix(
          valid: raw.valid,
          receivedAt: raw.time!,
          lat: raw.lat,
          lon: raw.lon,
          accuracyM: raw.accuracyM,
          speedMps: raw.speedMps,
          courseDeg: raw.courseDeg,
          time: raw.time,
          satellites: raw.satellites,
        ),
      );
      ours = h.spoofingSuspected ? 'suspect' : 'ok';
      if (h.spoofingSuspected) {
        suspect++;
        if (firstSuspect == 0) firstSuspect = epochs;
        codes.addAll(h.anomalies.map((a) => a.code));
      }
    }
    expect(epochs, 60);
    expect(firstSuspect, lessThanOrEqualTo(4));
    expect(suspect / epochs, greaterThanOrEqualTo(0.95));
    expect(codes, containsAll(['uniform', 'motion']));
    expect(compared, 60);
    expect(same / compared, greaterThanOrEqualTo(0.95));
  });
}
