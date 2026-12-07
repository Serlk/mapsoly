// Replays an NMEA recording through the app's spoofing check and, where the
// recording carries the Titan 2 system's own verdicts ($PT2SP), compares the
// two epoch by epoch. Prints counts only, never a position.
//
//   dart run tool/replay_nmea.dart <file.nmea> [--still] [--radio=lat,lon,acc]
//                                   [--system] [--verbose]
//
// --still        the device lies still the whole time (noteStill every epoch)
// --radio=...    a coarse (cell) radio estimate at that place, every epoch
// --system       feed the $PT2SP lines to the checker as the system's input
//                (as the engine does on the Titan 2)
// --verbose      one line per epoch
//
// The time of arrival of each epoch is its RMC time, as in the system's
// integrity-replay.
import 'dart:io';

import 'package:mapsoly/positioning/gnss_reports.dart';
import 'package:mapsoly/positioning/gnss_sanity.dart';
import 'package:mapsoly/positioning/models.dart';
import 'package:mapsoly/positioning/nmea.dart';

void main(List<String> args) {
  final file = args.firstWhere((a) => !a.startsWith('--'));
  final still = args.contains('--still');
  final system = args.contains('--system');
  final verbose = args.contains('--verbose');
  final radioArg = args
      .where((a) => a.startsWith('--radio='))
      .map((a) => a.substring(8).split(',').map(double.parse).toList())
      .firstOrNull;

  final parser = NmeaParser();
  final checker = GnssSanityChecker();
  var epochs = 0, fixes = 0, suspect = 0, firstSuspect = -1;
  var compared = 0, agree = 0;
  final ours = <String, int>{};
  final theirs = <String, int>{};
  String? lastOurs;
  GnssHealth? lastHealth;
  DateTime? lastAt;

  void count(Map<String, int> m, String key) => m[key] = (m[key] ?? 0) + 1;

  for (final line in File(file).readAsLinesSync()) {
    final report = SystemGnssReport.parse(line);
    if (report != null) {
      if (system && lastAt != null) checker.noteSystem(report, lastAt);
      if (report.verdict != null && lastOurs != null) {
        compared++;
        final their = report.verdict!;
        count(theirs, '$their ${report.anomalies.join('+')}');
        if (their == lastOurs) agree++;
        if (verbose) {
          stdout.writeln(
            '  system: $their ${report.anomalies.join('+')}'
            '${report.still == true ? ' still' : ''}',
          );
        }
      }
      continue;
    }
    final raw = parser.addLine(line);
    if (raw == null) continue;
    epochs++;
    final at = raw.time ?? lastAt ?? DateTime.utc(2026);
    lastAt = at;
    final fix = GnssFix(
      valid: raw.valid,
      receivedAt: at,
      lat: raw.lat,
      lon: raw.lon,
      altitudeM: raw.altitudeM,
      accuracyM: raw.accuracyM,
      speedMps: raw.speedMps,
      courseDeg: raw.courseDeg,
      time: raw.time,
      hdop: raw.hdop,
      fixQuality: raw.fixQuality,
      satellitesUsed: raw.satellitesUsed,
      satellites: raw.satellites,
    );
    if (still) checker.noteStill(at);
    final r = radioArg;
    final radio = r == null
        ? null
        : PositionEstimate(
            lat: r[0],
            lon: r[1],
            accuracyM: r[2],
            source: PositionSource.cell,
            timestamp: at,
          );
    final h = lastHealth = checker.check(fix, radio: radio);
    if (fix.hasPosition) fixes++;
    final name = switch (h.verdict) {
      GnssVerdict.noFix => 'nofix',
      GnssVerdict.ok => 'ok',
      GnssVerdict.suspect => 'suspect',
    };
    lastOurs = name;
    if (h.verdict == GnssVerdict.suspect) {
      suspect++;
      if (firstSuspect < 0) firstSuspect = epochs;
    }
    final codes = h.anomalies.map((a) => a.code).toList()..sort();
    count(ours, '$name ${codes.join('+')}');
    if (verbose) {
      stdout.writeln(
        '#$epochs $name ${codes.join('+')}'
        '${h.unconfirmed ? ' unconfirmed' : ''}'
        ' v=${fix.speedMps?.toStringAsFixed(1)}'
        ' cn0 sd ${h.cn0StdDev?.toStringAsFixed(1)}',
      );
    }
  }
  stdout.writeln('epochs $epochs, with a position $fixes');
  stdout.writeln(
    'ours: suspect $suspect'
    '${firstSuspect > 0 ? ', from epoch $firstSuspect' : ''}',
  );
  for (final e in ours.entries.toList()..sort((a, b) => b.value - a.value)) {
    stdout.writeln('  ${e.value.toString().padLeft(4)}  ${e.key}');
  }
  if (compared > 0) {
    stdout.writeln('system: $compared verdicts, same as ours in $agree');
    for (final e
        in theirs.entries.toList()..sort((a, b) => b.value - a.value)) {
      stdout.writeln('  ${e.value.toString().padLeft(4)}  ${e.key}');
    }
  }
  if (lastHealth == null) exitCode = 1;
}
