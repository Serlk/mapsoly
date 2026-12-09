/// What carries Mapsoly Link lines: BLE, USB serial, a socket.
library;

import 'dart:async';
import 'dart:io';

/// A byte pipe to one device.
abstract class LinkTransport {
  /// Bytes from the device. Closes when the link drops.
  Stream<List<int>> get input;

  /// Sends one or more whole lines. Throws when the link is gone.
  Future<void> write(List<int> bytes);

  Future<void> close();
}

/// Opens a transport; throws when the device cannot be reached.
typedef LinkConnector = Future<LinkTransport> Function();

/// A Unix socket (the Linux link service, `/run/mapsoly-link/link.sock`)
/// or TCP (port 7470).
class SocketLinkTransport implements LinkTransport {
  SocketLinkTransport._(this._socket);

  final Socket _socket;

  static Future<SocketLinkTransport> unix(String path) async =>
      SocketLinkTransport._(
        await Socket.connect(
          InternetAddress(path, type: InternetAddressType.unix),
          0,
          timeout: const Duration(seconds: 3),
        ),
      );

  static Future<SocketLinkTransport> tcp(String host, [int port = 7470]) async {
    final s = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 5),
    );
    s.setOption(SocketOption.tcpNoDelay, true);
    return SocketLinkTransport._(s);
  }

  @override
  Stream<List<int>> get input => _socket;

  @override
  Future<void> write(List<int> bytes) async => _socket.add(bytes);

  @override
  Future<void> close() async => _socket.destroy();
}

/// USB serial (CDC ACM) on Linux: `/dev/ttyACM0`. The Mini ignores the
/// baud rate; raw mode keeps the tty from echoing or editing lines.
class SerialLinkTransport implements LinkTransport {
  SerialLinkTransport._(this._file, this._input);

  final RandomAccessFile _file;
  final StreamController<List<int>> _input;
  bool _closed = false;

  static Future<SerialLinkTransport> open(String path) async {
    final stty = await Process.run('stty', [
      '-F',
      path,
      '115200',
      'raw',
      '-echo',
      '-hupcl',
      'min',
      '1',
      'time',
      '0',
    ]);
    if (stty.exitCode != 0) {
      throw FileSystemException('stty failed: ${stty.stderr}'.trim(), path);
    }
    // Not append: seeking a tty fails (ESPIPE); truncating one is a no-op.
    final file = await File(path).open(mode: FileMode.writeOnly);
    final reader = await File(path).open();
    final input = StreamController<List<int>>();
    final t = SerialLinkTransport._(file, input);
    unawaited(t._pump(reader));
    return t;
  }

  Future<void> _pump(RandomAccessFile reader) async {
    try {
      while (!_closed) {
        final chunk = await reader.read(1024);
        if (chunk.isEmpty) break; // unplugged
        _input.add(chunk);
      }
    } on FileSystemException catch (e) {
      if (!_closed) _input.addError(e);
    } finally {
      await reader.close().catchError((Object _) => reader);
      await _input.close();
    }
  }

  @override
  Stream<List<int>> get input => _input.stream;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw const SocketException.closed();
    _file.writeFromSync(bytes);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _file.close();
  }
}

/// USB serial ports of Espressif chips (vendor 303a) on Linux: where a
/// Mini plugged into the phone shows up.
Future<List<String>> espressifSerialPorts() async {
  final out = <String>[];
  final dir = Directory('/sys/class/tty');
  if (!await dir.exists()) return out;
  await for (final e in dir.list()) {
    final name = e.path.split('/').last;
    if (!name.startsWith('ttyACM')) continue;
    try {
      // /sys/class/tty/ttyACM0/device -> the interface; its parent is the
      // USB device with idVendor.
      final iface = await Directory('${e.path}/device').resolveSymbolicLinks();
      final vendor = await File('$iface/../idVendor').readAsString();
      if (vendor.trim().toLowerCase() == '303a') out.add('/dev/$name');
    } on FileSystemException {
      continue;
    }
  }
  out.sort();
  return out;
}
