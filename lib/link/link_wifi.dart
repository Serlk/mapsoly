/// Wi-Fi sweeps from Mapsoly Link devices (`MLWIF`) as one more scanner
/// for the positioning engine.
library;

import 'dart:async';

import '../positioning/models.dart';
import '../positioning/sources/sources.dart';
import 'link_line.dart';

/// One finished sweep of a device.
class LinkWifiSweep {
  LinkWifiSweep(this.receivedAt, this.observations);

  final DateTime receivedAt;

  /// Ages are zero: [LinkWifiFeed.observations] fills them in.
  final List<WifiObservation> observations;
}

/// Puts `MLWIF` parts together into sweeps and keeps the recent ones.
///
/// ```
/// $MLWIF,<ms>,<sweep>,<part>,<parts>,<bssid>:<dBm>:<channel>,...
/// ```
class LinkWifiFeed {
  LinkWifiFeed({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final _sweeps = <LinkWifiSweep>[];
  final _updates = StreamController<LinkWifiSweep>.broadcast();
  final _partial = <String, _Partial>{};

  /// Every finished sweep.
  Stream<LinkWifiSweep> get updates => _updates.stream;

  LinkWifiSweep? get last => _sweeps.isEmpty ? null : _sweeps.last;

  /// Takes one `MLWIF` line of the device [source] (any key that tells
  /// devices apart). Lines of other types are ignored.
  void add(LinkMessage m, {String source = ''}) {
    if (m.type != 'MLWIF') return;
    final sweep = m.integer(1), part = m.integer(2), parts = m.integer(3);
    if (sweep == null || part == null || parts == null) return;
    if (part < 1 || parts < 1 || part > parts || parts > 16) return;
    var p = _partial[source];
    if (part == 1 || p == null || p.sweep != sweep || p.next != part) {
      // A new sweep, or a piece went missing: start over from this one.
      if (part != 1) {
        _partial.remove(source);
        return;
      }
      p = _partial[source] = _Partial(sweep);
    }
    for (var i = 4; i < m.fields.length; i++) {
      final o = parseLinkAp(m.fields[i]);
      if (o != null) p.aps.add(o);
    }
    p.next = part + 1;
    if (part == parts) {
      _partial.remove(source);
      final s = LinkWifiSweep(_now(), List.unmodifiable(p.aps));
      _sweeps.add(s);
      // Keep two minutes: more than any age the engine asks for.
      final cut = s.receivedAt.subtract(const Duration(minutes: 2));
      _sweeps.removeWhere((x) => x.receivedAt.isBefore(cut));
      _updates.add(s);
    }
  }

  /// Every access point heard within [maxAge], each once (its latest
  /// hearing), with its age.
  List<WifiObservation> observations({
    Duration maxAge = const Duration(seconds: 30),
  }) {
    final now = _now();
    final byBssid = <String, WifiObservation>{};
    for (final s in _sweeps.reversed) {
      final age = now.difference(s.receivedAt);
      if (age > maxAge) break;
      for (final o in s.observations) {
        byBssid.putIfAbsent(
          o.bssid,
          () => WifiObservation(
            bssid: o.bssid,
            frequencyMhz: o.frequencyMhz,
            signalDbm: o.signalDbm,
            age: age.isNegative ? Duration.zero : age,
          ),
        );
      }
    }
    return byBssid.values.toList();
  }

  Future<void> close() => _updates.close();
}

class _Partial {
  _Partial(this.sweep);
  final int sweep;
  int next = 1;
  final aps = <WifiObservation>[];
}

/// `a4c3f0112233:-72:6` -> an observation; null when malformed.
WifiObservation? parseLinkAp(String field) {
  final p = field.split(':');
  if (p.length != 3) return null;
  final bssid = normalizeMac(p[0]);
  final dbm = int.tryParse(p[1]);
  final ch = int.tryParse(p[2]);
  if (bssid == null || dbm == null || dbm > 0 || dbm < -120) return null;
  return WifiObservation(
    bssid: bssid,
    signalDbm: dbm.toDouble(),
    frequencyMhz: ch == null ? null : channelToMhz(ch),
  );
}

/// Centre frequency of a Wi-Fi channel number (2.4 and 5 GHz).
int? channelToMhz(int ch) {
  if (ch >= 1 && ch <= 13) return 2407 + 5 * ch;
  if (ch == 14) return 2484;
  if (ch >= 32 && ch <= 177) return 5000 + 5 * ch;
  return null;
}

/// The phone's own scanner plus the devices' sweeps: one list, each access
/// point once, from whichever heard it last.
///
/// The phone's scan is still asked for at its own pace (the engine's timer):
/// extra reads caused by device sweeps do not spend the platform's scan
/// budget (Android allows four scans in two minutes).
class MergedWifiScanner implements WifiScanner, WifiScanUpdates {
  MergedWifiScanner(
    this.base,
    this.feed, {
    this.enabled,
    this.minRequestInterval = const Duration(seconds: 5),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// The phone's own scanner (may be null: devices only).
  final WifiScanner? base;
  final LinkWifiFeed feed;

  /// Whether the devices' sweeps are used now (a setting); null: always.
  final bool Function()? enabled;
  final Duration minRequestInterval;
  final DateTime Function() _now;
  DateTime? _lastRequest;

  bool get _useFeed => enabled?.call() ?? true;

  @override
  Stream<void> get updates =>
      feed.updates.where((_) => _useFeed).map((_) {});

  @override
  String get backend {
    final b = base?.backend;
    final s = feed.last;
    if (!_useFeed || s == null || _now().difference(s.receivedAt) > _fresh) {
      return b ?? 'none';
    }
    return b == null ? 'link' : '$b+link';
  }

  static const _fresh = Duration(seconds: 30);

  @override
  bool get reportsDbm => base?.reportsDbm ?? true;

  @override
  Future<bool> requestScan() async {
    final b = base;
    if (b == null) return false;
    final now = _now();
    final last = _lastRequest;
    if (last != null && now.difference(last) < minRequestInterval) {
      return false;
    }
    _lastRequest = now;
    return b.requestScan();
  }

  @override
  Future<List<WifiObservation>> getObservations({
    Duration maxAge = const Duration(seconds: 30),
  }) async {
    final own = await base?.getObservations(maxAge: maxAge) ?? const [];
    if (!_useFeed) return own;
    final byBssid = <String, WifiObservation>{
      for (final o in feed.observations(maxAge: maxAge)) o.bssid: o,
    };
    for (final o in own) {
      // The device's hearing wins unless the phone's is clearly fresher:
      // its level is a measured dBm, NetworkManager's a percentage.
      final d = byBssid[o.bssid];
      if (d == null || o.age + const Duration(seconds: 5) < d.age) {
        byBssid[o.bssid] = o;
      }
    }
    return byBssid.values.toList();
  }

  @override
  Future<void> close() async => base?.close();
}
