import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:phoneagent/services/mms_notification.dart';

List<int> text(String s) => [...utf8.encode(s), 0];

/// An M-Notification.ind as a carrier sends it, with the given From and Subject
/// header bytes spliced in.
Uint8List pdu({List<int> from = const [], List<int> subject = const [], int type = 0x82}) =>
    Uint8List.fromList([
      0x8C, type, //
      0x98, ...text('T123'), //
      0x8D, 0x90, //
      ...from, ...subject, //
      0x8A, 0x80, // class: personal
      0x8E, 0x02, 0x96, 0x89, // size, whose bytes look like header ids
      0x88, 0x04, 0x81, 0x02, 0x0E, 0x10, // expiry
      0x83, ...text('http://mmsc/x'),
    ]);

List<int> from(List<int> address) => [0x89, address.length + 1, 0x80, ...address];

void main() {
  test('reads a plain sender and subject', () {
    final n = parseMmsNotification(pdu(
        from: from(text('+48123456789/TYPE=PLMN')), subject: [0x96, ...text('Hi')]))!;
    expect(n.from, '+48123456789');
    expect(n.subject, 'Hi');
  });

  test('reads values that carry a charset', () {
    final addr = [0xEA, ...text('+48123456789/TYPE=PLMN')];
    final subj = [0xEA, ...text('Zażółć')];
    final n = parseMmsNotification(
        pdu(from: from([addr.length, ...addr]), subject: [0x96, subj.length, ...subj]))!;
    expect(n.from, '+48123456789');
    expect(n.subject, 'Zażółć');
  });

  test('reads a long subject behind a length quote, and Latin-1', () {
    final subj = [0x84, ...latin1.encode('é' * 40), 0];
    final n = parseMmsNotification(pdu(subject: [0x96, 31, subj.length, ...subj]))!;
    expect(n.subject, 'é' * 40);
  });

  test('keeps an e-mail sender', () {
    expect(parseMmsNotification(pdu(from: from(text('a@b.pl'))))!.from, 'a@b.pl');
  });

  test('a missing or withheld sender is empty', () {
    expect(parseMmsNotification(pdu())!.from, '');
    expect(parseMmsNotification(pdu(from: [0x89, 1, 0x81]))!.from, '');
  });

  test('ignores pushes that are not an arriving message', () {
    expect(parseMmsNotification(pdu(type: 0x86)), isNull);
  });

  test('ignores a push whose type is empty', () {
    expect(parseMmsNotification(Uint8List.fromList([0x8C, 0x00])), isNull);
  });

  test('a truncated pdu yields what was readable', () {
    final whole = pdu(from: from(text('+48123456789/TYPE=PLMN')), subject: [0x96, ...text('Hi')]);
    for (var n = 0; n <= whole.length; n++) {
      parseMmsNotification(Uint8List.sublistView(whole, 0, n));
    }
    expect(parseMmsNotification(Uint8List.sublistView(whole, 0, 40))!.from, '+48123456789');
  });
}
