import 'dart:convert';
import 'dart:io';

import 'durable.dart';

/// The messages this phone has begun to send, kept on disk.
///
/// The server repeats a message until it hears about it, because the answer that
/// carried it may have been lost. This is what keeps a repeat from going out as
/// a second SMS. A message is noted before it is sent, not after: if the app dies
/// in between, not sending it again is the better mistake, and the server marks
/// it failed once it has waited long enough.
class HandledMessages {
  HandledMessages._(this._file, this._max, this._ids);

  final File _file;
  final int _max;
  final Set<String> _ids; // in the order they were added
  final _writes = SerialQueue();

  /// [max] only has to exceed what the server can have waiting for a report.
  static Future<HandledMessages> open(File file, {int max = 2000}) async {
    var ids = <String>{};
    if (await file.exists()) {
      try {
        ids = {...(jsonDecode(await file.readAsString()) as List).cast<String>()};
      } on FormatException {
        // Written in one step, so this is disk trouble; start over.
      } on TypeError {
        // Likewise.
      }
    }
    return HandledMessages._(file, max, ids);
  }

  /// Notes that [id] is about to be sent. False if it already was.
  /// When this throws, nothing is noted and the message must not be sent.
  Future<bool> begin(String id) => _writes.run(() async {
        if (_ids.contains(id)) return false;
        final next = [..._ids, id];
        final kept = next.length > _max ? next.sublist(next.length - _max) : next;
        await writeAtomically(_file, jsonEncode(kept));
        _ids
          ..clear()
          ..addAll(kept);
        return true;
      });
}
