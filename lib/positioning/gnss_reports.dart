/// What a receiver or the operating system says about an epoch besides the
/// fix itself: the Titan 2 system's own integrity verdict (`$PT2SP`) and the
/// interference figures of MediaTek receivers (`$PMTKAGC`, `$PMTKAG5`,
/// `$PMTKSPF`, `$PMTKNMA`). Shared specification: docs/positioning.md §7.
library;

import 'nmea.dart';

/// One line of side information.
sealed class GnssReport {
  const GnssReport();

  /// The report in [line], or null when the line is no such report (or its
  /// checksum is wrong).
  static GnssReport? parse(String line) {
    if (!line.contains(r'$P')) return null;
    final s = NmeaSentence.parse(line);
    if (s == null || s.talker != 'P') return null;
    return switch (s.type) {
      'PT2SP' => SystemGnssReport._from(s),
      'PMTKAGC' => JammingSample(
        l1Gain: s.intAt(6),
        l1Mode: s.intAt(7),
        l1Db: s.doubleAt(8),
      ),
      'PMTKAG5' => JammingSample(
        l5Gain: s.intAt(4),
        l5Mode: s.intAt(5),
        l5Db: s.doubleAt(6),
      ),
      'PMTKSPF' => JammingSample(indicator: s.intAt(0)),
      'PMTKNMA' => JammingSample(
        osnma: switch (s.field(0)) {
          '1' => true,
          '0' => false,
          _ => null,
        },
      ),
      _ => null,
    };
  }
}

/// The verdict of the system's own integrity check on the epoch before it
/// (Titan 2: `t2-gnssd`, on `/run/t2-gnss/nmea-raw.sock`).
///
/// ```text
/// $PT2SP,verdict,anomalies,unconfirmed,settled,to radio m,limit m,still,
///        hidden,$PMTKSPF,AGC L1 dB,G L1,AGC L5 dB,OSNMA,excluded (hex)*hh
/// ```
/// Fields are read by number; any that follow are ignored.
class SystemGnssReport extends GnssReport {
  const SystemGnssReport({
    this.verdict,
    this.anomalies = const [],
    this.unconfirmed = false,
    this.settled = false,
    this.radioDistanceM,
    this.radioLimitM,
    this.still,
    this.hidden,
    this.jamming = const JammingSample(),
    this.excludedConstellations = 0,
  });

  factory SystemGnssReport._from(NmeaSentence s) {
    bool? flag(int i) => switch (s.field(i)) {
      '1' => true,
      '0' => false,
      _ => null,
    };
    final verdict = s.field(0);
    return SystemGnssReport(
      verdict: verdict.isEmpty ? null : verdict,
      anomalies: [
        for (final a in s.field(1).split('+'))
          if (a.isNotEmpty) a,
      ],
      unconfirmed: flag(2) ?? false,
      settled: flag(3) ?? false,
      radioDistanceM: s.doubleAt(4),
      radioLimitM: s.doubleAt(5),
      still: flag(6),
      hidden: flag(7),
      jamming: JammingSample(
        indicator: s.intAt(8),
        l1Db: s.doubleAt(9),
        l1Gain: s.intAt(10),
        l5Db: s.doubleAt(11),
        osnma: flag(12),
      ),
      excludedConstellations: int.tryParse(s.field(13), radix: 16) ?? 0,
    );
  }

  /// The parsed line, or null when [line] is no `$PT2SP`.
  static SystemGnssReport? parse(String line) {
    final r = GnssReport.parse(line);
    return r is SystemGnssReport ? r : null;
  }

  /// `ok`, `suspect`, `nofix` or `off` (the check is switched off).
  final String? verdict;

  /// The system's names: radio, uniform, jump, timejump, motion, still,
  /// clock, and the hints weak and agc.
  final List<String> anomalies;
  final bool unconfirmed, settled;

  /// Distance to the system's network position and its limit, when compared.
  final double? radioDistanceM, radioLimitM;

  /// The device lies still (the system's accelerometer).
  final bool? still;

  /// The position was kept out of the filtered stream other apps read.
  final bool? hidden;
  final JammingSample jamming;

  /// Constellations left out of the solution: bit n = AOSP constellation
  /// type n (1 GPS, 3 GLONASS, 5 BeiDou, 6 Galileo).
  final int excludedConstellations;

  bool get suspect => verdict == 'suspect';

  /// The excluded constellations by name.
  List<String> get excludedNames => [
    for (final (bit, name) in const [
      (1, 'GPS'),
      (2, 'SBAS'),
      (3, 'ГЛОНАСС'),
      (4, 'QZSS'),
      (5, 'BeiDou'),
      (6, 'Galileo'),
      (7, 'NavIC'),
    ])
      if (excludedConstellations & (1 << bit) != 0) name,
  ];
}

/// Interference figures of the receiver for one epoch; any part may be
/// missing.
///
/// MediaTek: the gain index of the L1 front end, 13 being the engine's own
/// jamming threshold (`$PMTKAGC` field 7; mode, field 8: 3 = not
/// applicable), the AGC level in dB, the same for L5 (`$PMTKAG5`), and the
/// engine's interference indicator (`$PMTKSPF`: 1 fine, 2 interference,
/// 3 interference and no fix). Android: the AGC levels of
/// `GnssAutomaticGainControl` (dB; more negative = more power at the input).
class JammingSample extends GnssReport {
  const JammingSample({
    this.indicator,
    this.l1Gain,
    this.l1Mode,
    this.l1Db,
    this.l5Gain,
    this.l5Mode,
    this.l5Db,
    this.osnma,
    this.android = false,
  });

  final int? indicator;
  final int? l1Gain, l1Mode, l5Gain, l5Mode;
  final double? l1Db, l5Db;

  /// Galileo OSNMA: the authenticated solution agrees with the main one.
  final bool? osnma;

  /// Levels from Android's API: judged by their trend, not by a threshold.
  final bool android;

  bool get isEmpty =>
      indicator == null &&
      l1Gain == null &&
      l1Db == null &&
      l5Gain == null &&
      l5Db == null &&
      osnma == null;

  /// This sample with the parts [other] has filled in.
  JammingSample merge(JammingSample other) => JammingSample(
    indicator: other.indicator ?? indicator,
    l1Gain: other.l1Gain ?? l1Gain,
    l1Mode: other.l1Mode ?? l1Mode,
    l1Db: other.l1Db ?? l1Db,
    l5Gain: other.l5Gain ?? l5Gain,
    l5Mode: other.l5Mode ?? l5Mode,
    l5Db: other.l5Db ?? l5Db,
    osnma: other.osnma ?? osnma,
    android: android || other.android,
  );
}

/// A GNSS source that also passes such reports on.
abstract interface class GnssReportSource {
  Stream<GnssReport> get reports;
}
