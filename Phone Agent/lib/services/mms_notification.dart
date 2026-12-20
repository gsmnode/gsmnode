import 'dart:convert';
import 'dart:typed_data';

/// Sender and subject of an arriving MMS. [from] is empty when the sender is
/// withheld or the carrier left the header out.
class MmsNotification {
  final String from;
  final String subject;
  const MmsNotification(this.from, this.subject);
}

/// Reads the headers of an M-Notification.ind PDU (OMA MMS Encapsulation 1.2).
/// Returns null for any other MMS push — a delivery or read report, say — as
/// those are not an arriving message. A PDU cut short gives what came before.
MmsNotification? parseMmsNotification(Uint8List pdu) {
  var from = '';
  var subject = '';
  final r = _Reader(pdu);
  try {
    while (!r.atEnd) {
      final field = r.byte();
      final value = r.value();
      switch (field) {
        case 0x8C: // Message-Type
          if (value.isEmpty || value.first != 0x82) return null;
        case 0x89: // From: address-present token, then the address
          if (value.isNotEmpty && value.first == 0x80) {
            from = _encodedString(Uint8List.sublistView(value, 1))
                .split('/TYPE=')
                .first;
          }
        case 0x96: // Subject
          subject = _encodedString(value, unwrapped: true);
      }
    }
  } on RangeError {
    // Truncated or malformed: keep what was readable.
  }
  return MmsNotification(from.trim(), subject.trim());
}

/// Decodes an Encoded-string-value: plain text, or a charset and then text.
/// [unwrapped] says [_Reader.value] already took the length prefix off.
String _encodedString(Uint8List bytes, {bool unwrapped = false}) {
  if (bytes.isEmpty) return '';
  if (!unwrapped && bytes.first < 32) bytes = _Reader(bytes).value();
  if (bytes.isEmpty) return '';

  var charset = 106;
  var start = 0;
  if (bytes.first >= 0x80) {
    charset = bytes.first & 0x7F;
    start = 1;
  } else if (bytes.first < 32) {
    start = 1 + bytes.first;
    charset = 0;
    for (var i = 1; i < start; i++) {
      charset = charset << 8 | bytes[i];
    }
  }
  var text = Uint8List.sublistView(bytes, start);

  // UCS-2 and UTF-16 hold zero bytes throughout, so only a final pair ends them.
  if (charset == 1000 || charset == 1015) {
    final units = <int>[
      for (var i = 0; i + 1 < text.length; i += 2) text[i] << 8 | text[i + 1],
    ];
    if (units.isNotEmpty && units.first == 0xFEFF) units.removeAt(0);
    while (units.isNotEmpty && units.last == 0) {
      units.removeLast();
    }
    return String.fromCharCodes(units);
  }
  final end = text.indexOf(0);
  if (end >= 0) text = Uint8List.sublistView(text, 0, end);
  if (text.isNotEmpty && text.first == 0x7F) text = Uint8List.sublistView(text, 1);
  return charset == 4
      ? latin1.decode(text)
      : utf8.decode(text, allowMalformed: true);
}

/// Walks WSP header values. Reading past the end throws a [RangeError].
class _Reader {
  _Reader(this._b);

  final Uint8List _b;
  int _i = 0;

  bool get atEnd => _i >= _b.length;
  int byte() => _b[_i++];

  /// The next value, without its length prefix if it has one. The first byte
  /// tells the form: a length, a quoted length, text, or a single octet.
  Uint8List value() {
    final first = _b[_i];
    if (first >= 0x80) return _take(1);
    if (first >= 32) return _take(_b.indexOf(0, _i) + 1 - _i);
    _i++;
    if (first < 31) return _take(first);
    var length = 0;
    int b;
    do {
      b = byte();
      length = length << 7 | b & 0x7F;
    } while (b & 0x80 != 0);
    return _take(length);
  }

  Uint8List _take(int n) {
    RangeError.checkValidRange(_i, _i + n, _b.length);
    final v = Uint8List.sublistView(_b, _i, _i + n);
    _i += n;
    return v;
  }
}
