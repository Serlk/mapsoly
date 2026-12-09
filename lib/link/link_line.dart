/// Mapsoly Link v1 lines (docs/link-protocol.md):
///
/// ```
/// $MLxxx,field,field,...*hh\r\n
/// ```
///
/// `hh` is the XOR of the bytes between `$` and `*`, as in NMEA.
library;

import 'dart:async';
import 'dart:convert';

/// The longest line a device sends or takes, line end included.
const linkMaxLine = 255;

/// One message: its type (`MLWIF`) and its fields, by position.
class LinkMessage {
  const LinkMessage(this.type, [this.fields = const []]);

  final String type;
  final List<String> fields;

  /// Field [i], or '' when the line has fewer.
  String operator [](int i) => i < fields.length ? fields[i] : '';

  bool has(int i) => this[i].isNotEmpty;

  int? integer(int i) => int.tryParse(this[i]);

  double? number(int i) {
    final v = double.tryParse(this[i]);
    return v != null && v.isFinite ? v : null;
  }

  /// Parses one line, with or without its line end. A line without `*hh`
  /// is taken (typed on a terminal), one with a wrong checksum is not.
  static LinkMessage? parse(String line) {
    var s = line.trim();
    if (!s.startsWith(r'$')) return null;
    s = s.substring(1);
    final star = s.lastIndexOf('*');
    if (star >= 0) {
      final hex = s.substring(star + 1);
      final want = hex.length == 2 ? int.tryParse(hex, radix: 16) : null;
      s = s.substring(0, star);
      if (want == null || want != linkChecksum(s)) return null;
    }
    final parts = s.split(',');
    final type = parts.first;
    if (!RegExp(r'^ML[A-Z]{3}$').hasMatch(type)) return null;
    return LinkMessage(type, parts.sublist(1));
  }

  /// The full line, checksum and line end included.
  String format() {
    final body = [type, ...fields.map(cleanField)].join(',');
    final sum = linkChecksum(body).toRadixString(16).toUpperCase();
    return '\$$body*${sum.padLeft(2, '0')}\r\n';
  }

  @override
  String toString() => [type, ...fields].join(',');
}

/// XOR of the UTF-8 bytes of [body].
int linkChecksum(String body) {
  var x = 0;
  for (final b in utf8.encode(body)) {
    x ^= b;
  }
  return x;
}

/// Makes a text field safe: `,` becomes `;`, `*`, `$` and line ends a
/// space.
String cleanField(String s) =>
    s.replaceAll(',', ';').replaceAll(RegExp(r'[*$\r\n]'), ' ');

/// Joins bytes from a transport into lines: notifications and serial reads
/// cut lines anywhere. Overlong garbage is dropped up to the next line end.
class LinkLineSplitter extends StreamTransformerBase<List<int>, String> {
  const LinkLineSplitter({this.maxLine = 1024});

  final int maxLine;

  @override
  Stream<String> bind(Stream<List<int>> stream) {
    final buf = <int>[];
    var overlong = false;
    return stream
        .expand<String>((chunk) sync* {
          for (final b in chunk) {
            if (b == 0x0a || b == 0x0d) {
              if (buf.isNotEmpty && !overlong) {
                yield utf8.decode(buf, allowMalformed: true);
              }
              buf.clear();
              overlong = false;
            } else if (buf.length < maxLine) {
              buf.add(b);
            } else {
              overlong = true;
            }
          }
        });
  }
}
