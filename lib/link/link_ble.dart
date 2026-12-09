/// Mapsoly Link over Bluetooth LE, whichever platform carries it.
library;

import 'dart:io';

import 'link_ble_android.dart';
import 'link_ble_bluez.dart';
import 'link_transport.dart';

/// The Link GATT service and its two characteristics.
const linkServiceUuid = '7c710000-31b7-4a2d-98c1-5a6f6c790001';
const linkTxUuid = '7c710001-31b7-4a2d-98c1-5a6f6c790001'; // device -> app
const linkRxUuid = '7c710002-31b7-4a2d-98c1-5a6f6c790001'; // app -> device

/// A device offering the Link service, found nearby or bonded before.
class LinkBleDevice {
  const LinkBleDevice(
    this.address,
    this.name, {
    this.paired = false,
    this.rssi,
  });

  final String address;
  final String name;
  final bool paired;
  final int? rssi;
}

/// Asks the user whether both screens show the same six digits.
typedef PairingConfirm = Future<bool> Function(int code);

abstract class LinkBle {
  /// Looks for Link devices for [time]; bonded ones are listed too.
  Future<List<LinkBleDevice>> scan({
    Duration time = const Duration(seconds: 8),
  });

  /// Bonds with the device: both sides show a six-digit code, the user
  /// confirms it here ([confirm]; on Android in the system's dialog) and on
  /// the device. True when bonded.
  Future<bool> pair(String address, PairingConfirm confirm);

  /// Removes the bond.
  Future<void> forget(String address);

  /// Opens the line pipe to a bonded device.
  Future<LinkTransport> connect(String address);
}

LinkBle? _ble;

/// The platform's BLE; null where there is none.
LinkBle? linkBle() {
  if (_ble != null) return _ble;
  if (Platform.isAndroid) return _ble = AndroidLinkBle();
  if (Platform.isLinux) return _ble = BluezLinkBle();
  return null;
}
