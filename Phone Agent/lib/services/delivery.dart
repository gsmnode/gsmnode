import 'dart:convert';
import 'dart:io';

import 'durable.dart';
import 'sms_service.dart';

enum DeliveryOutcome { delivered, pending, failed }

/// Reads the status of a delivery report. Android answers RESULT_OK for every
/// report it receives, including those saying the message will never arrive,
/// so the status inside the PDU is the only real answer.
///
/// With no status to read, a report still means the network had something to
/// say about the message, and it counts as delivered.
DeliveryOutcome decodeDeliveryStatus(int? status, String? format) {
  if (status == null) return DeliveryOutcome.delivered;
  if (format == '3gpp2') {
    // The error class sits in the top byte: none, temporary, permanent, or
    // 0xff when the report carried no status.
    return switch ((status >> 24) & 0xff) {
      0x00 || 0xff => DeliveryOutcome.delivered,
      0x02 => DeliveryOutcome.pending,
      _ => DeliveryOutcome.failed,
    };
  }
  // TP-Status, 3GPP TS 23.040 9.2.3.15.
  final tp = status & 0xff;
  if (tp < 0x20) return DeliveryOutcome.delivered;
  if (tp < 0x40) return DeliveryOutcome.pending; // the network keeps trying
  return DeliveryOutcome.failed;
}

/// What to tell the server about a message.
class DeliveryReport {
  final String status;
  final String? error;
  const DeliveryReport(this.status, [this.error]);
}

/// Folds the reports of a message's recipients and SMS parts into one outcome:
/// Delivered once every one of them arrived, Failed as soon as any did not.
///
/// Progress is kept on disk, since reports can trickle in for hours. Applying
/// the same report twice gives the same answer.
class DeliveryTracker {
  DeliveryTracker._(this._file, this._maxMessages);

  final File _file;
  final int _maxMessages;
  final _writes = SerialQueue();
  final _progress = <String, _Progress>{};

  static Future<DeliveryTracker> open(File file, {int maxMessages = 500}) async {
    final t = DeliveryTracker._(file, maxMessages);
    if (await file.exists()) {
      try {
        final saved = jsonDecode(await file.readAsString()) as Map;
        for (final e in saved.entries) {
          t._progress[e.key as String] = _Progress.fromJson(e.value as Map);
        }
      } catch (_) {
        // Unreadable progress only costs the reports still outstanding.
        t._progress.clear();
      }
    }
    return t;
  }

  bool hasFailed(String id) => _progress[id]?.error != null;

  /// Marks the message failed for good. The first reason is the one kept, so
  /// repeats are identical and the server can recognise them.
  Future<DeliveryReport> fail(String id, String error) async {
    final p = _entry(id);
    if (p.error == null) {
      p.error = error;
      await _save();
    }
    return DeliveryReport('Failed', p.error);
  }

  /// Takes in one native report. Returns what it settles, or null.
  Future<DeliveryReport?> apply(SmsStatus s) async {
    final id = s.messageId;
    if (id == null || id.isEmpty) return null;

    if (s.kind == 'sent') {
      return s.success ? null : fail(id, 'radio rejected message');
    }
    if (s.kind != 'delivered') return null;

    final outcome = s.success
        ? decodeDeliveryStatus(s.pduStatus, s.format)
        : DeliveryOutcome.failed;
    if (outcome == DeliveryOutcome.failed) return fail(id, 'delivery failed');
    if (outcome == DeliveryOutcome.pending || hasFailed(id)) return null;

    final total = s.recipients * s.parts;
    if (total <= 1) return const DeliveryReport('Delivered');
    final p = _entry(id);
    if (p.delivered.add('${s.recipient}.${s.part}')) await _save();
    return p.delivered.length >= total ? const DeliveryReport('Delivered') : null;
  }

  _Progress _entry(String id) {
    final p = _progress.putIfAbsent(id, _Progress.new);
    while (_progress.length > _maxMessages) {
      _progress.remove(_progress.keys.first);
    }
    return p;
  }

  Future<void> _save() =>
      _writes.run(() => writeAtomically(_file, jsonEncode(_progress)));
}

class _Progress {
  final Set<String> delivered;
  String? error;

  _Progress() : delivered = {};
  _Progress.fromJson(Map<dynamic, dynamic> j)
      : delivered = {...(j['delivered'] as List).cast<String>()},
        error = j['error'] as String?;

  Map<String, dynamic> toJson() => {
        'delivered': delivered.toList(),
        if (error != null) 'error': error,
      };
}
