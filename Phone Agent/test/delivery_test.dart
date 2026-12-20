import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:phoneagent/services/delivery.dart';
import 'package:phoneagent/services/sms_service.dart';

SmsStatus delivered({int recipient = 0, int recipients = 1, int part = 0, int parts = 1, int? pdu}) =>
    SmsStatus('m1', 'delivered', true,
        pduStatus: pdu,
        format: pdu == null ? null : '3gpp',
        recipient: recipient,
        recipients: recipients,
        part: part,
        parts: parts);

SmsStatus rejected({int part = 0, int parts = 1}) =>
    SmsStatus('m1', 'sent', false, part: part, parts: parts);

void main() {
  late Directory dir;
  late File file;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('delivery');
    file = File('${dir.path}/deliveries.json');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  group('decodeDeliveryStatus', () {
    test('3GPP splits at 0x20 and 0x40', () {
      DeliveryOutcome d(int s) => decodeDeliveryStatus(s, '3gpp');
      expect(d(0x00), DeliveryOutcome.delivered);
      expect(d(0x1f), DeliveryOutcome.delivered);
      expect(d(0x20), DeliveryOutcome.pending);
      expect(d(0x3f), DeliveryOutcome.pending);
      expect(d(0x40), DeliveryOutcome.failed);
      expect(d(0x60), DeliveryOutcome.failed);
    });

    test('3GPP2 reads the error class in the top byte', () {
      DeliveryOutcome d(int s) => decodeDeliveryStatus(s, '3gpp2');
      expect(d(0x00020000), DeliveryOutcome.delivered);
      expect(d(0x02000000), DeliveryOutcome.pending);
      expect(d(0x03000000), DeliveryOutcome.failed);
      // Java hands back a negative int when no status was set at all.
      expect(d((0xffff << 16).toSigned(32)), DeliveryOutcome.delivered);
    });

    test('a report that could not be read counts as delivered', () {
      expect(decodeDeliveryStatus(null, null), DeliveryOutcome.delivered);
    });
  });

  group('DeliveryTracker', () {
    test('a single part is delivered on its own report', () async {
      final t = await DeliveryTracker.open(file);
      expect((await t.apply(delivered()))?.status, 'Delivered');
    });

    test('a failed status report is Failed, a pending one is nothing', () async {
      final t = await DeliveryTracker.open(file);
      expect(await t.apply(delivered(pdu: 0x30)), isNull);
      expect((await t.apply(delivered(pdu: 0x41)))?.status, 'Failed');
    });

    test('a successful send reports nothing by itself', () async {
      final t = await DeliveryTracker.open(file);
      expect(await t.apply(SmsStatus('m1', 'sent', true)), isNull);
    });

    test('multipart is delivered only with the last part, across a restart', () async {
      var t = await DeliveryTracker.open(file);
      expect(await t.apply(delivered(part: 0, parts: 3)), isNull);
      expect(await t.apply(delivered(part: 0, parts: 3)), isNull);
      expect(await t.apply(delivered(part: 2, parts: 3)), isNull);
      t = await DeliveryTracker.open(file);
      expect((await t.apply(delivered(part: 1, parts: 3)))?.status, 'Delivered');
    });

    test('one failed part fails the message and stays failed', () async {
      var t = await DeliveryTracker.open(file);
      expect((await t.apply(rejected(part: 0, parts: 2)))?.status, 'Failed');
      t = await DeliveryTracker.open(file);
      expect(t.hasFailed('m1'), isTrue);
      expect(await t.apply(delivered(part: 1, parts: 2)), isNull);
      expect(await t.apply(delivered(part: 0, parts: 2)), isNull);
    });

    test('a second failure repeats the first reason', () async {
      final t = await DeliveryTracker.open(file);
      final first = await t.apply(rejected(part: 0, parts: 2));
      final second = await t.apply(delivered(part: 1, parts: 2, pdu: 0x41));
      expect(second?.error, first?.error);
    });

    test('several recipients are all needed', () async {
      final t = await DeliveryTracker.open(file);
      expect(await t.apply(delivered(recipient: 0, recipients: 2)), isNull);
      expect((await t.apply(delivered(recipient: 1, recipients: 2)))?.status, 'Delivered');
    });

    test('is bounded and survives a corrupt file', () async {
      file.writeAsStringSync('{nope');
      final t = await DeliveryTracker.open(file, maxMessages: 2);
      await t.fail('a', 'x');
      await t.fail('b', 'x');
      await t.fail('c', 'x');
      expect(t.hasFailed('a'), isFalse);
      expect(t.hasFailed('c'), isTrue);
    });
  });
}
