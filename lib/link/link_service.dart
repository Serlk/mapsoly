/// The Mapsoly Link devices the user added, kept connected, and what they
/// give the app (for now: Wi-Fi sweeps for positioning).
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'link_ble.dart';
import 'link_line.dart';
import 'link_session.dart';
import 'link_transport.dart';
import 'link_wifi.dart';

/// How a device is reached.
enum LinkKind { ble, usb, tcp }

@immutable
class LinkDeviceConfig {
  const LinkDeviceConfig({
    required this.kind,
    required this.address,
    this.name = '',
  });

  final LinkKind kind;

  /// BLE: `AA:BB:CC:DD:EE:FF`; USB: `/dev/ttyACM0`; TCP: `host[:port]`.
  final String address;
  final String name;

  String get key => '${kind.name}:$address';

  factory LinkDeviceConfig.fromJson(Map<String, dynamic> j) =>
      LinkDeviceConfig(
        kind: LinkKind.values.firstWhere(
          (k) => k.name == j['kind'],
          orElse: () => LinkKind.ble,
        ),
        address: j['address'] as String? ?? '',
        name: j['name'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    'address': address,
    'name': name,
  };

  @override
  bool operator ==(Object other) =>
      other is LinkDeviceConfig &&
      other.kind == kind &&
      other.address == address &&
      other.name == name;

  @override
  int get hashCode => Object.hash(kind, address, name);
}

/// The user's devices, as stored in the settings.
@immutable
class LinkConfig {
  const LinkConfig({this.devices = const [], this.wifi = true});

  final List<LinkDeviceConfig> devices;

  /// The devices' Wi-Fi sweeps go into positioning (and, when wardriving
  /// is on, into the collected map).
  final bool wifi;

  LinkConfig copyWith({List<LinkDeviceConfig>? devices, bool? wifi}) =>
      LinkConfig(devices: devices ?? this.devices, wifi: wifi ?? this.wifi);

  factory LinkConfig.fromJson(Map<String, dynamic> j) => LinkConfig(
    devices: [
      for (final d in j['devices'] as List? ?? const [])
        if (d is Map<String, dynamic>) LinkDeviceConfig.fromJson(d),
    ],
    wifi: j['wifi'] != false,
  );

  Map<String, dynamic> toJson() => {
    'devices': [for (final d in devices) d.toJson()],
    'wifi': wifi,
  };

  @override
  bool operator ==(Object other) =>
      other is LinkConfig &&
      listEquals(other.devices, devices) &&
      other.wifi == wifi;

  @override
  int get hashCode => Object.hash(Object.hashAll(devices), wifi);
}

/// Opens the transport for one configured device.
LinkConnector linkConnectorFor(LinkDeviceConfig d) {
  switch (d.kind) {
    case LinkKind.ble:
      return () async {
        final ble = linkBle();
        if (ble == null) throw UnsupportedError('no Bluetooth LE here');
        return ble.connect(d.address);
      };
    case LinkKind.usb:
      return () => SerialLinkTransport.open(d.address);
    case LinkKind.tcp:
      final i = d.address.lastIndexOf(':');
      final port = i > 0 ? int.tryParse(d.address.substring(i + 1)) : null;
      final host = port == null ? d.address : d.address.substring(0, i);
      return () => SocketLinkTransport.tcp(host, port ?? 7470);
  }
}

class LinkService extends ChangeNotifier {
  LinkService({LinkConnector Function(LinkDeviceConfig d)? connector})
    : _connector = connector ?? linkConnectorFor;

  /// The one the app uses: positioning reads its Wi-Fi feed.
  static final instance = LinkService();

  final LinkConnector Function(LinkDeviceConfig d) _connector;
  final wifi = LinkWifiFeed();
  final _sessions = <String, LinkSession>{};
  LinkConfig _config = const LinkConfig();

  LinkConfig get config => _config;

  /// Sessions by [LinkDeviceConfig.key].
  Map<String, LinkSession> get sessions => Map.unmodifiable(_sessions);

  /// Whether positioning takes the devices' sweeps now.
  bool get wifiForPositioning => _config.wifi;

  void apply(LinkConfig config) {
    if (config == _config) return;
    _config = config;
    final wanted = {for (final d in config.devices) d.key: d};
    for (final key in _sessions.keys.toList()) {
      if (!wanted.containsKey(key)) {
        final s = _sessions.remove(key)!;
        s.removeListener(notifyListeners);
        unawaited(s.stop());
      }
    }
    for (final e in wanted.entries) {
      final s = _sessions.putIfAbsent(e.key, () {
        final s = LinkSession(
          _connector(e.value),
          id: e.key,
          wantWifi: config.wifi,
          onMessage: _onMessage,
        )..addListener(notifyListeners);
        s.start();
        return s;
      });
      s.setWantWifi(config.wifi);
    }
    notifyListeners();
  }

  void _onMessage(LinkSession s, LinkMessage m) {
    if (m.type == 'MLWIF' && _config.wifi) wifi.add(m, source: s.id);
  }

  /// Sends a message to every connected device.
  Future<void> broadcast(LinkMessage m) async {
    for (final s in _sessions.values) {
      await s.send(m);
    }
  }

  /// Stops every link (the app is going away).
  Future<void> stopAll() async {
    for (final s in _sessions.values) {
      s.removeListener(notifyListeners);
      await s.stop();
    }
    _sessions.clear();
    _config = const LinkConfig();
  }
}
