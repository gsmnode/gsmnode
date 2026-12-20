import 'dart:convert';

import 'package:flutter/services.dart';

import 'mms_notification.dart';

/// An incoming message delivered from the native side. [type] is 'sms', 'data',
/// or 'mms'. For data SMS, [dataPayload] holds base64 bytes on [dataPort]. For
/// MMS, [subject] and [attachments] carry the multimedia parts.
class IncomingSms {
  final String from;
  final String body;
  final DateTime timestamp;
  final String type; // 'sms' | 'data' | 'mms'

  /// 0-based physical SIM slot the message arrived on, or null if the device
  /// couldn't attribute it (single-SIM, or READ_PHONE_STATE not granted).
  final int? simSlot;

  // Data SMS.
  final String dataPayload; // base64
  final int? dataPort;

  // MMS.
  final String subject;
  final List<Map<String, dynamic>> attachments; // [{filename, content_type, data}]

  IncomingSms(
    this.from,
    this.body,
    this.timestamp, {
    this.type = 'sms',
    this.simSlot,
    this.dataPayload = '',
    this.dataPort,
    this.subject = '',
    this.attachments = const [],
  });

  /// Reads an 'incoming' event. Returns null for an MMS push that does not
  /// announce a message. An MMS arrives as its raw notification PDU.
  static IncomingSms? fromMap(Map<String, dynamic> map) {
    final type = map['type'] as String? ?? 'sms';
    var from = map['from'] as String? ?? '';
    var subject = '';
    if (type == 'mms') {
      final mms = parseMmsNotification(base64.decode(map['pdu'] as String));
      if (mms == null) return null;
      from = mms.from;
      subject = mms.subject;
    }
    return IncomingSms(
      _orUnknown(from),
      map['body'] as String? ?? '',
      _time(map),
      type: type,
      simSlot: _slot(map),
      dataPayload: map['dataPayload'] as String? ?? '',
      dataPort: (map['dataPort'] as num?)?.toInt(),
      subject: subject,
    );
  }
}

/// The server insists on a number, so a withheld one needs a name.
String _orUnknown(String number) =>
    number.trim().isEmpty ? 'unknown' : number;

DateTime _time(Map<String, dynamic> map) {
  final ts = (map['timestamp'] as num?)?.toInt();
  return ts != null ? DateTime.fromMillisecondsSinceEpoch(ts) : DateTime.now();
}

int? _slot(Map<String, dynamic> map) {
  final slot = (map['simSlot'] as num?)?.toInt();
  return (slot != null && slot >= 0) ? slot : null;
}

/// An incoming/outgoing call event surfaced by the native call receiver.
class IncomingCall {
  final String number;
  final String direction; // 'incoming' | 'outgoing'
  final String status; // ringing | missed | answered | completed | rejected
  final int? simSlot;
  final int? duration; // seconds, when known
  final DateTime timestamp;

  IncomingCall(
    this.number,
    this.direction,
    this.status,
    this.timestamp, {
    this.simSlot,
    this.duration,
  });

  factory IncomingCall.fromMap(Map<String, dynamic> map) => IncomingCall(
        _orUnknown(map['number'] as String? ?? ''),
        map['direction'] as String? ?? 'incoming',
        map['status'] as String? ?? 'ringing',
        _time(map),
        simSlot: _slot(map),
        duration: (map['duration'] as num?)?.toInt(),
      );
}

/// A SIM card active in the device, as enumerated by the native side.
class SimInfo {
  final int slot; // 0-based physical slot index
  final int subscriptionId;
  final String carrier;
  final String number;
  final String displayName;

  SimInfo({
    required this.slot,
    required this.subscriptionId,
    required this.carrier,
    required this.number,
    required this.displayName,
  });

  factory SimInfo.fromMap(Map<dynamic, dynamic> m) => SimInfo(
        slot: (m['slot'] as num?)?.toInt() ?? 0,
        subscriptionId: (m['subscription_id'] as num?)?.toInt() ?? 0,
        carrier: m['carrier'] as String? ?? '',
        number: m['number'] as String? ?? '',
        displayName: m['display_name'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
        'slot': slot,
        'subscription_id': subscriptionId,
        'carrier': carrier,
        'number': number,
        'display_name': displayName,
      };
}

/// A send/delivery status report for an outbound message.
class SmsStatus {
  final String? messageId;
  final String kind; // 'sent' or 'delivered'
  final bool success;

  /// Status of a delivery report's PDU and the [format] ('3gpp' or '3gpp2') it
  /// is encoded in. Null when the platform handed over no readable PDU.
  final int? pduStatus;
  final String? format;

  /// Which of the message's recipients and SMS parts this is about.
  final int recipient;
  final int recipients;
  final int part;
  final int parts;

  SmsStatus(
    this.messageId,
    this.kind,
    this.success, {
    this.pduStatus,
    this.format,
    this.recipient = 0,
    this.recipients = 1,
    this.part = 0,
    this.parts = 1,
  });

  factory SmsStatus.fromMap(Map<String, dynamic> map) => SmsStatus(
        map['messageId'] as String?,
        map['status'] as String? ?? '',
        map['success'] == true,
        pduStatus: (map['pduStatus'] as num?)?.toInt(),
        format: map['format'] as String?,
        recipient: (map['recipient'] as num?)?.toInt() ?? 0,
        recipients: (map['recipients'] as num?)?.toInt() ?? 1,
        part: (map['part'] as num?)?.toInt() ?? 0,
        parts: (map['parts'] as num?)?.toInt() ?? 1,
      );
}

/// Bridges to the native Android side: SmsManager (text/data/MMS sending),
/// the foreground service, and the events recorded by the BroadcastReceivers
/// (incoming SMS/data/MMS, calls, send/delivery status). See android_overlay/.
class SmsService {
  static const _method = MethodChannel('app.gsmnode.phoneagent/sms');
  static const _events = EventChannel('app.gsmnode.phoneagent/events');

  /// Sends a text SMS via the device radio. [simSlot] is 0-based; null = default.
  /// [messageId] is echoed back in the status events for correlation, as are
  /// [recipient] and [recipients]: which of the message's numbers this is.
  Future<void> sendSms(String phoneNumber, String message,
      {int? simSlot,
      String? messageId,
      int recipient = 0,
      int recipients = 1}) async {
    await _method.invokeMethod('sendSms', {
      'phone': phoneNumber,
      'message': message,
      'simSlot': simSlot,
      'messageId': messageId,
      'recipient': recipient,
      'recipients': recipients,
    });
  }

  /// Sends a binary data SMS to [port]. [payloadBase64] is the base64-encoded
  /// bytes to transmit.
  Future<void> sendDataSms(String phoneNumber, String payloadBase64, int port,
      {int? simSlot,
      String? messageId,
      int recipient = 0,
      int recipients = 1}) async {
    await _method.invokeMethod('sendDataSms', {
      'phone': phoneNumber,
      'payload': payloadBase64,
      'port': port,
      'simSlot': simSlot,
      'messageId': messageId,
      'recipient': recipient,
      'recipients': recipients,
    });
  }

  /// Sends an MMS with an optional [subject]/[text] and [attachments]
  /// ([{filename, content_type, data(base64)}]). Best-effort: real delivery
  /// depends on the carrier's MMSC / APN configuration.
  Future<void> sendMms(String phoneNumber,
      {String subject = '',
      String text = '',
      List<Map<String, dynamic>> attachments = const [],
      int? simSlot,
      String? messageId}) async {
    await _method.invokeMethod('sendMms', {
      'phone': phoneNumber,
      'subject': subject,
      'text': text,
      'attachments': attachments,
      'simSlot': simSlot,
      'messageId': messageId,
    });
  }

  /// Enumerates the active SIMs on the device (empty if READ_PHONE_STATE isn't
  /// granted or the device has no telephony).
  Future<List<SimInfo>> getSims() async {
    final res = await _method.invokeMethod('getSims');
    final list = (res as List?) ?? const [];
    return list.map((e) => SimInfo.fromMap(e as Map)).toList(growable: false);
  }

  /// Places a phone call to [phoneNumber]. Requires the CALL_PHONE permission.
  ///
  /// [simSlot] dials through that SIM's calling account; null leaves the choice
  /// to the phone. A slot that can't be resolved falls back to the default
  /// account rather than failing the call — see SmsBridge.placeCall.
  Future<void> placeCall(String phoneNumber, {int? simSlot}) async {
    await _method
        .invokeMethod('placeCall', {'phone': phoneNumber, 'simSlot': simSlot});
  }

  Future<void> startBackgroundService() => _method.invokeMethod('startService');
  Future<void> stopBackgroundService() => _method.invokeMethod('stopService');

  /// Whether the foreground service is live — the notification the user sees.
  Future<bool> isServiceRunning() async =>
      (await _method.invokeMethod<bool>('isServiceRunning')) ?? false;

  /// Where the native side records its events, see EventStore.kt. The gateway
  /// keeps its own files there too.
  Future<String> dataDir() async =>
      (await _method.invokeMethod<String>('getDataDir'))!;

  /// Fires when the native side has recorded another event. Only a nudge: the
  /// event itself waits on disk, whether or not anybody is listening.
  Stream<void> events() => _events.receiveBroadcastStream();
}
