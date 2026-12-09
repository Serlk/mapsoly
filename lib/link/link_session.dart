/// One Mapsoly Link device kept connected: reconnects, says hello, asks for
/// the streams Mapsoly uses and remembers what the device reports.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'link_line.dart';
import 'link_transport.dart';

enum LinkState { off, connecting, connected, waiting }

/// What a device said about itself in `MLHEL`.
@immutable
class LinkHello {
  const LinkHello({
    this.version = 0,
    this.kind = '',
    this.name = '',
    this.firmware = '',
    this.caps = const {},
  });

  factory LinkHello.of(LinkMessage m) => LinkHello(
    version: m.integer(0) ?? 0,
    kind: m[1],
    name: m[2],
    firmware: m[3],
    caps: m[4].split('+').where((s) => s.isNotEmpty).toSet(),
  );

  final int version;
  final String kind, name, firmware;
  final Set<String> caps;
}

/// The device's own battery (`MLBAT`).
@immutable
class LinkBattery {
  const LinkBattery(this.millivolts, this.percent, this.charging);
  final int millivolts, percent;
  final bool charging;
}

class LinkSession extends ChangeNotifier {
  LinkSession(
    this._connect, {
    required this.id,
    this.wantWifi = true,
    this.onMessage,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// Tells devices apart in the feeds (the address).
  final String id;
  final LinkConnector _connect;
  final void Function(LinkSession session, LinkMessage m)? onMessage;
  final DateTime Function() _now;

  /// Ask the device for Wi-Fi sweeps (`MLSUB,WIF,1`).
  bool wantWifi;

  LinkState _state = LinkState.off;
  LinkTransport? _transport;
  StreamSubscription<String>? _sub;
  Timer? _retry, _watchdog, _clock;
  Duration _backoff = const Duration(seconds: 2);
  bool _running = false, _disposed = false;
  DateTime? _lastLine;

  LinkState get state => _state;
  String? lastError;
  LinkHello? hello;
  LinkBattery? battery;
  bool? still;

  /// The device went to sleep (`MLSYS,sleep`): it comes back when moved.
  bool asleep = false;
  int wifiSweeps = 0;
  int wifiLastCount = 0;

  /// How often the device's sweeps arrive, smoothed.
  Duration? wifiInterval;
  DateTime? _lastSweepAt;

  void start() {
    if (_running) return;
    _running = true;
    unawaited(_open());
  }

  Future<void> stop() async {
    _running = false;
    _retry?.cancel();
    await _drop();
    _set(LinkState.off);
  }

  /// Sends one message; false when not connected or the write failed.
  Future<bool> send(LinkMessage m) async {
    final t = _transport;
    if (t == null || _state != LinkState.connected) return false;
    try {
      await t.write(utf8.encode(m.format()));
      return true;
    } on Object catch (e) {
      lastError = '$e';
      unawaited(_lost());
      return false;
    }
  }

  /// Turns the Wi-Fi sweeps on or off at the device.
  void setWantWifi(bool on) {
    if (on == wantWifi) return;
    wantWifi = on;
    unawaited(send(LinkMessage('MLSUB', ['WIF', on ? '1' : '0'])));
  }

  Future<void> _open() async {
    if (!_running) return;
    _set(LinkState.connecting);
    try {
      final t = await _connect();
      if (!_running) {
        await t.close();
        return;
      }
      _transport = t;
      _sub = t.input
          .transform(const LinkLineSplitter())
          .listen(_onLine, onDone: _lost, onError: (Object e) {
            lastError = '$e';
            _lost();
          });
      _lastLine = _now();
      _backoff = const Duration(seconds: 2);
      lastError = null;
      _set(LinkState.connected);
      await _greet();
      _watchdog = Timer.periodic(const Duration(seconds: 15), (_) {
        // Battery every 10 s, hello every 30 s: a minute of silence is a
        // dead link (unless the device said it sleeps).
        final last = _lastLine;
        if (!asleep && last != null &&
            _now().difference(last) > const Duration(seconds: 60)) {
          lastError = 'no data for a minute';
          unawaited(_lost());
        }
      });
      _clock = Timer.periodic(const Duration(hours: 1), (_) => _sendTime());
    } on Object catch (e) {
      lastError = '$e';
      await _drop();
      _scheduleRetry();
    }
  }

  Future<void> _greet() async {
    await send(const LinkMessage('MLHEL', ['1', 'app', 'Mapsoly', '', '']));
    await _sendTime();
    if (wantWifi) await send(const LinkMessage('MLSUB', ['WIF', '1']));
  }

  Future<void> _sendTime() {
    final t = _now();
    String two(int v) => v.toString().padLeft(2, '0');
    final iso =
        '${t.year}-${two(t.month)}-${two(t.day)}T'
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
    return send(LinkMessage('MLTIM', [iso]));
  }

  void _onLine(String line) {
    final m = LinkMessage.parse(line);
    if (m == null) return;
    _lastLine = _now();
    var changed = false;
    switch (m.type) {
      case 'MLHEL':
        hello = LinkHello.of(m);
        changed = true;
      case 'MLBAT':
        final mv = m.integer(0), pct = m.integer(1);
        if (mv != null && pct != null) {
          battery = LinkBattery(mv, pct, m[2] == 'chg');
          changed = true;
        }
      case 'MLSTL':
        still = m[0] == '1';
        changed = true;
      case 'MLSYS':
        asleep = m[0] == 'sleep';
        changed = true;
      case 'MLWIF':
        if (m[2] == m[3]) {
          // The last part of a sweep.
          final now = _now();
          final prev = _lastSweepAt;
          if (prev != null) {
            final d = now.difference(prev);
            if (d < const Duration(seconds: 40)) {
              final w = wifiInterval;
              wifiInterval = w == null ? d : (w * 3 + d) ~/ 4;
            }
          }
          _lastSweepAt = now;
          wifiSweeps++;
          changed = true;
        }
        wifiLastCount = m[2] == '1'
            ? m.fields.length - 4
            : wifiLastCount + m.fields.length - 4;
    }
    if (asleep && m.type != 'MLSYS') {
      asleep = false;
      changed = true;
    }
    onMessage?.call(this, m);
    if (changed && !_disposed) notifyListeners();
  }

  Future<void> _lost() async {
    if (_transport == null) return;
    await _drop();
    _scheduleRetry();
  }

  Future<void> _drop() async {
    _watchdog?.cancel();
    _clock?.cancel();
    final sub = _sub, t = _transport;
    _sub = null;
    _transport = null;
    await sub?.cancel();
    try {
      await t?.close();
    } on Object {
      // Gone already.
    }
  }

  void _scheduleRetry() {
    if (!_running) return;
    _set(LinkState.waiting);
    _retry?.cancel();
    _retry = Timer(_backoff, () => unawaited(_open()));
    final next = _backoff * 2;
    _backoff = next > const Duration(seconds: 30)
        ? const Duration(seconds: 30)
        : next;
  }

  void _set(LinkState s) {
    if (s == _state) return;
    _state = s;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _running = false;
    _retry?.cancel();
    unawaited(_drop());
    super.dispose();
  }
}
