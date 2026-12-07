/// GNSS source reading NMEA from a unix stream socket (on the Titan 2:
/// `/run/t2-gnss/nmea-raw.sock`, else `/run/t2-gnss/nmea.sock`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../gnss_reports.dart';
import '../models.dart';
import '../nmea.dart';
import 'sources.dart';

/// Connects when the socket exists, parses lines into fixes and reconnects
/// with exponential backoff (1 s .. [maxBackoff]) after any failure:
/// missing socket, permission denied, service restart or a silent stream
/// (no data for [silenceTimeout]).
///
/// The Titan 2 offers two sockets. `nmea.sock` is filtered by the system's
/// own spoofing check: a position it doubts is not in it at all, so this
/// app's check would see "no fix" and could not judge. `nmea-raw.sock` has
/// everything the receiver says, followed after each epoch by the system's
/// verdict (`$PT2SP`). The raw one is taken where it exists; its reports,
/// and the interference lines of MediaTek receivers, come out on
/// [reports]. Either connection switches the receiver on.
class NmeaSocketGnssSource implements GnssSource, GnssReportSource {
  NmeaSocketGnssSource({
    String? path,
    List<String>? paths,
    this.maxBackoff = const Duration(seconds: 15),
    this.silenceTimeout = const Duration(seconds: 10),
    NmeaParser? parser,
  }) : paths = path != null ? [path] : (paths ?? defaultPaths),
       _parser = parser ?? NmeaParser();

  static const defaultPaths = [
    '/run/t2-gnss/nmea-raw.sock',
    '/run/t2-gnss/nmea.sock',
  ];

  /// The sockets to try, the first that exists is used.
  final List<String> paths;

  /// The socket connected to last.
  String get path => _path ?? paths.first;
  String? _path;
  final Duration maxBackoff;
  final Duration silenceTimeout;
  final NmeaParser _parser;

  final _controller = StreamController<GnssFix>.broadcast();
  final _reports = StreamController<GnssReport>.broadcast();
  Socket? _socket;
  StreamSubscription<String>? _sub;
  Timer? _retry;
  Timer? _silence;
  bool _running = false;
  Duration _backoff = const Duration(seconds: 1);

  /// Last connection problem, for diagnostics; null while connected.
  String? lastError;

  @override
  Stream<GnssFix> get fixes => _controller.stream;

  @override
  Stream<GnssReport> get reports => _reports.stream;

  @override
  bool get connected => _socket != null;

  @override
  Future<void> start() async {
    if (_running) return;
    _running = true;
    _backoff = const Duration(seconds: 1);
    unawaited(_connect());
  }

  @override
  Future<void> stop() async {
    _running = false;
    _retry?.cancel();
    _retry = null;
    await _teardown();
  }

  Future<void> _teardown() async {
    _silence?.cancel();
    _silence = null;
    final sub = _sub;
    _sub = null;
    final s = _socket;
    _socket = null;
    await sub?.cancel();
    s?.destroy();
  }

  void _scheduleRetry() {
    if (!_running) return;
    _retry?.cancel();
    _retry = Timer(_backoff > maxBackoff ? maxBackoff : _backoff, _connect);
    final next = _backoff * 2;
    _backoff = next > maxBackoff ? maxBackoff : next;
  }

  void _armSilence() {
    _silence?.cancel();
    _silence = Timer(silenceTimeout, () {
      lastError = 'no data for ${silenceTimeout.inSeconds}s';
      _teardown().whenComplete(_scheduleRetry);
    });
  }

  Future<void> _connect() async {
    if (!_running || _socket != null) return;
    try {
      final path = paths.firstWhere(
        (p) => FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound,
        orElse: () => '',
      );
      if (path.isEmpty) {
        lastError = 'socket ${paths.join(' / ')} does not exist';
        _scheduleRetry();
        return;
      }
      _path = path;
      final socket = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
        timeout: const Duration(seconds: 5),
      );
      if (!_running) {
        socket.destroy();
        return;
      }
      _socket = socket;
      lastError = null;
      _armSilence();
      _sub = socket
          .cast<List<int>>()
          .transform(const Latin1Decoder(allowInvalid: true))
          .transform(const LineSplitter())
          .listen(
            (line) {
              _backoff = const Duration(seconds: 1);
              _armSilence();
              final report = GnssReport.parse(line);
              if (report != null) {
                if (!_reports.isClosed) _reports.add(report);
                return;
              }
              final fix = _parser.addLine(line);
              if (fix != null && !_controller.isClosed) _controller.add(fix);
            },
            onError: (Object e) {
              lastError = '$e';
              _teardown().whenComplete(_scheduleRetry);
            },
            onDone: () {
              lastError = 'connection closed';
              _teardown().whenComplete(_scheduleRetry);
            },
            cancelOnError: true,
          );
    } on Object catch (e) {
      lastError = '$e';
      _scheduleRetry();
    }
  }

  /// Stops and releases the stream. The source cannot be restarted afterwards.
  Future<void> dispose() async {
    await stop();
    await _controller.close();
    await _reports.close();
  }
}
