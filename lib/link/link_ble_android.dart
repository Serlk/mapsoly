/// Mapsoly Link over BLE on Android, through LinkBleBridge.kt.
library;

import 'dart:async';

import 'package:flutter/services.dart';

import '../obd/android_rfcomm_transport.dart' show BluetoothPermissionDenied;
import '../platform/android_bridge.dart';
import 'link_ble.dart';
import 'link_transport.dart';

class AndroidLinkBle implements LinkBle {
  AndroidLinkBle({
    MethodChannel channel = androidChannel,
    EventChannel events = const EventChannel('mapsoly/android/link'),
  }) : _channel = channel,
       _events = events,
       _permissions = AndroidPermissions(channel);

  final MethodChannel _channel;
  final EventChannel _events;
  final AndroidPermissions _permissions;
  final _links = <int, _AndroidLinkTransport>{};
  StreamSubscription<Object?>? _sub;

  Future<void> _permission(String kind, {required bool ask}) async {
    if (await _permissions.has(kind)) return;
    if (ask && await _permissions.request(kind) == PermissionAnswer.granted) {
      return;
    }
    throw const BluetoothPermissionDenied();
  }

  @override
  Future<List<LinkBleDevice>> scan({
    Duration time = const Duration(seconds: 8),
  }) async {
    await _permission('bluetoothScan', ask: true);
    final raw =
        await _channel.invokeListMethod<Object?>(
          'linkScan',
          time.inMilliseconds,
        ) ??
        [];
    final out = [
      for (final d in raw)
        if (d is Map && d['address'] is String)
          LinkBleDevice(
            d['address'] as String,
            d['name'] as String? ?? d['address'] as String,
            paired: d['paired'] == true,
            rssi: d['rssi'] as int?,
          ),
    ];
    out.sort((a, b) => (b.rssi ?? -200).compareTo(a.rssi ?? -200));
    return out;
  }

  /// The code is shown by the system's own dialog: [confirm] is not used.
  @override
  Future<bool> pair(String address, PairingConfirm confirm) async {
    await _permission(AndroidPermissions.bluetooth, ask: true);
    return await _channel.invokeMethod<bool>('linkPair', address) ?? false;
  }

  @override
  Future<void> forget(String address) =>
      _channel.invokeMethod<bool>('linkForget', address);

  @override
  Future<LinkTransport> connect(String address) async {
    await _permission(AndroidPermissions.bluetooth, ask: false);
    _sub ??= _events.receiveBroadcastStream().listen(
      _onEvent,
      onError: (Object _) {},
    );
    final id = await _channel.invokeMethod<int>('linkConnect', address);
    if (id == null) throw StateError('link not opened');
    return _links[id] = _AndroidLinkTransport(this, id);
  }

  void _onEvent(Object? event) {
    if (event is! Map) return;
    final link = _links[event['id']];
    if (link == null) return;
    final data = event['data'];
    if (data is Uint8List) link._input.add(data);
    if (event['closed'] == true) {
      _links.remove(event['id']);
      unawaited(link._input.close());
    }
  }
}

class _AndroidLinkTransport implements LinkTransport {
  _AndroidLinkTransport(this._ble, this._id);

  final AndroidLinkBle _ble;
  final int _id;
  final _input = StreamController<List<int>>();
  bool _closed = false;

  @override
  Stream<List<int>> get input => _input.stream;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw StateError('link closed');
    // The platform side queues and splits writes, so the order holds.
    await _ble._channel.invokeMethod<void>('linkWrite', {
      'id': _id,
      'data': Uint8List.fromList(bytes),
    });
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _ble._channel.invokeMethod<void>('linkClose', _id);
    } on Exception {
      // Gone already.
    }
    await _input.done.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        _ble._links.remove(_id);
        unawaited(_input.close());
      },
    );
  }
}
