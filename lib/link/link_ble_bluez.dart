/// Mapsoly Link over BLE on Linux, through BlueZ on the system bus.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';

import 'link_ble.dart';
import 'link_transport.dart';

const _bluez = 'org.bluez';
const _device = 'org.bluez.Device1';
const _adapter = 'org.bluez.Adapter1';
const _gattChar = 'org.bluez.GattCharacteristic1';

class BluezLinkBle implements LinkBle {
  BluezLinkBle({DBusClient? client}) : _clientOverride = client;

  final DBusClient? _clientOverride;
  DBusClient? _systemClient;
  DBusClient get _client =>
      _clientOverride ?? (_systemClient ??= DBusClient.system());

  Future<Map<DBusObjectPath, Map<String, Map<String, DBusValue>>>>
  _objects() => DBusRemoteObjectManager(
    _client,
    name: _bluez,
    path: DBusObjectPath('/'),
  ).getManagedObjects();

  DBusRemoteObject _object(DBusObjectPath path) =>
      DBusRemoteObject(_client, name: _bluez, path: path);

  Future<DBusObjectPath> _adapterPath() async {
    final objects = await _objects();
    for (final e in objects.entries) {
      if (e.value.containsKey(_adapter)) return e.key;
    }
    throw StateError('no Bluetooth adapter');
  }

  Future<DBusObjectPath?> _devicePath(String address) async {
    final want = address.toUpperCase();
    final objects = await _objects();
    for (final e in objects.entries) {
      final d = e.value[_device];
      if (d != null && d['Address']?.asString().toUpperCase() == want) {
        return e.key;
      }
    }
    return null;
  }

  static bool _offersLink(Map<String, DBusValue> d) {
    final uuids = d['UUIDs'];
    if (uuids is DBusArray &&
        uuids.children.any((u) => u.asString().toLowerCase() == linkServiceUuid)) {
      return true;
    }
    final name = d['Name']?.asString() ?? '';
    return name.startsWith('Mapsoly');
  }

  @override
  Future<List<LinkBleDevice>> scan({
    Duration time = const Duration(seconds: 8),
  }) async {
    final adapter = _object(await _adapterPath());
    try {
      await adapter.callMethod(_adapter, 'SetDiscoveryFilter', [
        // LE only. Not by UUID: BlueZ 5.8x then misses the Mini, whose
        // 128-bit UUID sits in the advertisement; we filter ourselves.
        DBusDict.stringVariant({'Transport': const DBusString('le')}),
      ], replySignature: DBusSignature(''));
    } on DBusMethodResponseException {
      // Older BlueZ: unfiltered discovery will do.
    }
    var started = false;
    try {
      await adapter.callMethod(
        _adapter,
        'StartDiscovery',
        [],
        replySignature: DBusSignature(''),
      );
      started = true;
    } on DBusMethodResponseException {
      // Already discovering (another client): just look at what it finds.
    }
    await Future<void>.delayed(time);
    // Read before stopping: BlueZ drops the devices it only just found
    // (not paired) when discovery ends.
    final out = <LinkBleDevice>[];
    for (final e in (await _objects()).entries) {
      final d = e.value[_device];
      if (d == null || !_offersLink(d)) continue;
      final address = d['Address']?.asString();
      if (address == null) continue;
      final rssi = d['RSSI'];
      final alias = d['Alias']?.asString();
      final name = d['Name']?.asString();
      out.add(
        LinkBleDevice(
          address,
          // Without a scan response BlueZ's alias is the address with
          // dashes: the service says what it is.
          name ?? (alias != null && alias.contains('-') ? 'Mapsoly Mini' : alias ?? address),
          paired: d['Paired']?.asBoolean() ?? false,
          rssi: rssi is DBusInt16 ? rssi.value : null,
        ),
      );
    }
    if (started) {
      try {
        await adapter.callMethod(
          _adapter,
          'StopDiscovery',
          [],
          replySignature: DBusSignature(''),
        );
      } on DBusMethodResponseException {
        // Stopped already.
      }
    }
    out.sort((a, b) => (b.rssi ?? -200).compareTo(a.rssi ?? -200));
    return out;
  }

  @override
  Future<bool> pair(String address, PairingConfirm confirm) async {
    final path = await _devicePath(address);
    if (path == null) throw StateError('device not found: scan first');
    final device = _object(path);
    if ((await device.getProperty(_device, 'Paired')).asBoolean()) return true;
    // Our own agent: BlueZ asks the application that calls Pair, so the
    // code shows up in Mapsoly whatever the desktop runs.
    final agent = _PairingAgent(confirm);
    final manager = _object(DBusObjectPath('/org/bluez'));
    await _client.registerObject(agent);
    try {
      await manager.callMethod(
        'org.bluez.AgentManager1',
        'RegisterAgent',
        [agent.path, const DBusString('DisplayYesNo')],
        replySignature: DBusSignature(''),
      );
      try {
        await device.callMethod(
          _device,
          'Pair',
          [],
          replySignature: DBusSignature(''),
        );
      } on DBusMethodResponseException catch (e) {
        if (e.errorName != 'org.bluez.Error.AlreadyExists') return false;
      }
      await device.setProperty(_device, 'Trusted', const DBusBoolean(true));
      return true;
    } finally {
      try {
        await manager.callMethod(
          'org.bluez.AgentManager1',
          'UnregisterAgent',
          [agent.path],
          replySignature: DBusSignature(''),
        );
      } on DBusMethodResponseException {
        // Not registered.
      }
      await _client.unregisterObject(agent);
    }
  }

  @override
  Future<void> forget(String address) async {
    final path = await _devicePath(address);
    if (path == null) return;
    await _object(await _adapterPath()).callMethod(_adapter, 'RemoveDevice', [
      path,
    ], replySignature: DBusSignature(''));
  }

  @override
  Future<LinkTransport> connect(String address) async {
    final path = await _devicePath(address);
    if (path == null) throw StateError('device not known to BlueZ');
    final device = _object(path);
    if (!(await device.getProperty(_device, 'Connected')).asBoolean()) {
      await device.callMethod(
        _device,
        'Connect',
        [],
        replySignature: DBusSignature(''),
      );
    }
    // The GATT objects appear once the services are resolved.
    for (var i = 0; i < 100; i++) {
      if ((await device.getProperty(_device, 'ServicesResolved')).asBoolean()) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    DBusObjectPath? tx, rx;
    for (final e in (await _objects()).entries) {
      if (!e.key.value.startsWith('${path.value}/')) continue;
      final c = e.value[_gattChar];
      final uuid = c?['UUID']?.asString().toLowerCase();
      if (uuid == linkTxUuid) tx = e.key;
      if (uuid == linkRxUuid) rx = e.key;
    }
    if (tx == null || rx == null) {
      throw StateError('no Mapsoly Link service on $address');
    }
    final t = _BluezTransport(_object(path), _object(tx), _object(rx));
    await t._start();
    return t;
  }
}

class _BluezTransport implements LinkTransport {
  _BluezTransport(this._dev, this._tx, this._rx);

  final DBusRemoteObject _dev, _tx, _rx;
  final _input = StreamController<List<int>>();
  StreamSubscription<DBusPropertiesChangedSignal>? _valueSub, _devSub;
  int _chunk = 20;
  bool _closed = false;

  Future<void> _start() async {
    _valueSub = _tx.propertiesChanged.listen((s) {
      final v = s.changedProperties['Value'];
      if (v is DBusArray) _input.add(v.asByteArray().toList());
    });
    _devSub = _dev.propertiesChanged.listen((s) {
      final c = s.changedProperties['Connected'];
      if (c is DBusBoolean && !c.value) unawaited(_end());
    });
    try {
      final mtu = await _rx.getProperty(_gattChar, 'MTU');
      if (mtu is DBusUint16 && mtu.value > 23) _chunk = mtu.value - 3;
    } on DBusMethodResponseException {
      // BlueZ before 5.62: 20 bytes a write.
    }
    await _tx.callMethod(
      _gattChar,
      'StartNotify',
      [],
      replySignature: DBusSignature(''),
    );
  }

  @override
  Stream<List<int>> get input => _input.stream;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw StateError('link closed');
    for (var at = 0; at < bytes.length; at += _chunk) {
      final end = at + _chunk < bytes.length ? at + _chunk : bytes.length;
      await _rx.callMethod(_gattChar, 'WriteValue', [
        DBusArray.byte(Uint8List.fromList(bytes.sublist(at, end))),
        DBusDict.stringVariant({'type': const DBusString('command')}),
      ], replySignature: DBusSignature(''));
    }
  }

  Future<void> _end() async {
    if (_closed) return;
    _closed = true;
    await _valueSub?.cancel();
    await _devSub?.cancel();
    await _input.close();
  }

  @override
  Future<void> close() async {
    final wasOpen = !_closed;
    await _end();
    if (!wasOpen) return;
    try {
      await _tx.callMethod(
        _gattChar,
        'StopNotify',
        [],
        replySignature: DBusSignature(''),
      );
      // Let go of the link: the device advertises again for the next one.
      await _dev.callMethod(
        _device,
        'Disconnect',
        [],
        replySignature: DBusSignature(''),
      );
    } on DBusMethodResponseException {
      // Gone already.
    }
  }
}

/// Answers BlueZ during one Pair call: numeric comparison through the app.
class _PairingAgent extends DBusObject {
  _PairingAgent(this._confirm)
    : super(DBusObjectPath('/dev/mapsoly/link_agent'));

  final PairingConfirm _confirm;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall c) async {
    if (c.interface != 'org.bluez.Agent1') {
      return DBusMethodErrorResponse.unknownInterface();
    }
    switch (c.name) {
      case 'RequestConfirmation':
        final code = c.values.length > 1 ? c.values[1].asUint32() : -1;
        return await _confirm(code)
            ? DBusMethodSuccessResponse()
            : DBusMethodErrorResponse('org.bluez.Error.Rejected');
      case 'RequestAuthorization':
      case 'AuthorizeService':
      case 'DisplayPasskey':
      case 'Release':
      case 'Cancel':
        return DBusMethodSuccessResponse();
      default:
        // PIN entry and passkey typing: not what the Mini does.
        return DBusMethodErrorResponse('org.bluez.Error.Rejected');
    }
  }
}
