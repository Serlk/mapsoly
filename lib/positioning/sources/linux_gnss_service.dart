/// What the Titan 2 system GNSS service thinks of the satellites.
library;

import 'dart:async';

import 'package:dbus/dbus.dart';

import '../models.dart';

/// The system's own verdict on spoofing. On the Titan 2 `t2-gnssd` filters
/// the receiver before anyone sees it: while it suspects spoofing the NMEA
/// stream carries no position at all, so to the app it looks exactly like
/// "no fix". This says which of the two it is.
class SystemGnssVerdict {
  const SystemGnssVerdict(this.state, this.reason);

  /// `ok`, `suspect` (fixes are withheld from applications) or `off`.
  final String state;

  /// Why, as the service puts it: `network: …`, `still: …`, `turn`,
  /// `speed`, `accel`, `time`, `jump`, `agc`; empty when not suspected.
  final String reason;

  bool get suspect => state == 'suspect';

  /// The reason in a few words for the screen; empty when there is none or
  /// it is one this app does not know.
  String get reasonText {
    final key = reason.split(':').first.trim();
    return const {
          'network': 'не сходится с позицией по Wi-Fi и сотам',
          'still': 'телефон лежит, а приёмник показывает движение',
          'turn': 'движение, невозможное физически',
          'speed': 'движение, невозможное физически',
          'accel': 'движение, невозможное физически',
          'time': 'время спутников расходится с сетевым',
          'jump': 'позиция перескочила в другое место',
          'agc': 'вход приёмника забит сильным сигналом',
        }[key] ??
        '';
  }

  @override
  bool operator ==(Object other) =>
      other is SystemGnssVerdict &&
      other.state == state &&
      other.reason == reason;

  @override
  int get hashCode => Object.hash(state, reason);
}

/// Follows properties of `org.titan2.Gnss1` on the system bus: the system's
/// verdict on spoofing, whether the device lies still, and the network
/// position the system checks the satellites against. No polling: one read
/// when listened to, then the service's own change signals (at most one a
/// second). Silent where there is no such service. Reading these does not
/// switch the receiver on.
class Titan2GnssService {
  Titan2GnssService({DBusClient? client})
    : _client = client ?? DBusClient.system(),
      _ownsClient = client == null;

  final DBusClient _client;
  final bool _ownsClient;
  int _watching = 0;

  static const _name = 'org.titan2.Gnss1';

  /// Emits [build] of the [names] properties after the first read and after
  /// every change of one of them; [onMissing] when the service is not
  /// there.
  Stream<T> _watch<T>(
    List<String> names,
    T? Function(Map<String, DBusValue> props) build, {
    StreamSubscription<Object?>? Function(StreamController<T> out)? onMissing,
  }) {
    late StreamController<T> out;
    StreamSubscription<DBusPropertiesChangedSignal>? sub;
    StreamSubscription<Object?>? instead;
    final props = <String, DBusValue>{};
    void put(Map<String, DBusValue> changed) {
      props.addAll(changed);
      final value = build(props);
      if (value != null && !out.isClosed) out.add(value);
    }

    out = StreamController<T>(
      onListen: () async {
        _watching++;
        final object = DBusRemoteObject(
          _client,
          name: _name,
          path: DBusObjectPath('/org/titan2/Gnss1'),
        );
        try {
          sub = object.propertiesChanged.listen((signal) {
            if (signal.propertiesInterface != _name) return;
            final changed = signal.changedProperties;
            if (names.any(changed.containsKey)) put(changed);
          });
          put({for (final n in names) n: await object.getProperty(_name, n)});
        } on Object {
          // No such service on this system.
          await sub?.cancel();
          sub = null;
          instead = onMissing?.call(out);
        }
      },
      onCancel: () async {
        await sub?.cancel();
        await instead?.cancel();
        if (--_watching == 0 && _ownsClient) await _client.close();
      },
    );
    return out.stream;
  }

  /// The system's verdict on spoofing.
  Stream<SystemGnssVerdict> get verdicts =>
      _watch(const ['Spoofing', 'SpoofingReason'], (p) {
        final s = p['Spoofing'], r = p['SpoofingReason'];
        return SystemGnssVerdict(
          s is DBusString ? s.value : 'ok',
          r is DBusString ? r.value : '',
        );
      });

  /// Whether the device lies still, by the system's accelerometer
  /// (`DeviceStill`). Where the service is missing, [fallback] (an
  /// accelerometer of this app's own) takes over.
  Stream<bool> deviceStill({Stream<bool> Function()? fallback}) => _watch<bool>(
    const ['DeviceStill'],
    (p) {
      final v = p['DeviceStill'];
      return v is DBusBoolean ? v.value : null;
    },
    onMissing: (out) => fallback?.call().listen(out.add, onError: out.addError),
  );

  /// The position the system has from Wi-Fi and cells (GeoClue), with its
  /// accuracy and when it was measured (`NetworkReference`); null while
  /// there is none. Refreshed about every 10 minutes.
  Stream<PositionEstimate?> get networkReference => _watch<PositionEstimate?>(
    const ['NetworkReference'],
    (p) => networkReferenceFrom(p['NetworkReference']),
  );
}

/// `NetworkReference` (`(dddsx)`: latitude, longitude, accuracy in metres
/// or -1, source, unix seconds) as a coarse estimate; null when empty.
PositionEstimate? networkReferenceFrom(DBusValue? value) {
  if (value is! DBusStruct || value.children.length < 5) return null;
  final c = value.children;
  double? d(DBusValue v) => v is DBusDouble ? v.value : null;
  final lat = d(c[0]), lon = d(c[1]), acc = d(c[2]);
  final at = c[4] is DBusInt64 ? (c[4] as DBusInt64).value : 0;
  if (lat == null || lon == null || acc == null) return null;
  if (lat.isNaN || lon.isNaN || acc < 0 || at <= 0) return null;
  return PositionEstimate(
    lat: lat,
    lon: lon,
    // GeoClue's figures for cells are optimistic; never better than 50 m.
    accuracyM: acc < 50 ? 50 : acc,
    source: PositionSource.cell,
    timestamp: DateTime.fromMillisecondsSinceEpoch(at * 1000, isUtc: true),
  );
}
