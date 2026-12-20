import 'dart:convert';
import 'dart:io';

import 'delivery.dart';
import 'durable.dart';
import 'handled_messages.dart';
import 'outbox.dart';

/// Everything the gateway keeps on disk: events the native side has recorded,
/// requests still to be delivered, delivery progress, and which messages have
/// been sent.
class GatewayStore {
  final Directory _events;
  final Outbox outbox;
  final DeliveryTracker deliveries;
  final HandledMessages handled;
  GatewayStore._(this._events, this.outbox, this.deliveries, this.handled);

  /// [root] is the directory EventStore.kt writes under.
  static Future<GatewayStore> open(Directory root,
      {void Function(String)? onProblem}) async {
    final events = Directory('${root.path}/events');
    await events.create(recursive: true);
    final outbox =
        await Outbox.open(Directory('${root.path}/outbox'), onProblem: onProblem);
    final store = GatewayStore._(
        events,
        outbox,
        await DeliveryTracker.open(File('${root.path}/deliveries.json')),
        await HandledMessages.open(File('${root.path}/handled.json')));
    // A crash may have left an event behind after its entry was stored.
    for (final id in outbox.sources) {
      await store.removeEvent(id);
    }
    return store;
  }

  /// Ids of the recorded events, oldest first.
  Future<List<String>> eventIds() => jsonNames(_events);

  /// Throws a [FormatException] if the event cannot be read.
  Future<Map<String, dynamic>> readEvent(String id) async {
    final json = jsonDecode(await _event(id).readAsString());
    if (json is Map<String, dynamic>) return json;
    throw const FormatException('event is not an object');
  }

  Future<void> removeEvent(String id) => deleteIfExists(_event(id));

  File _event(String id) => File('${_events.path}/$id.json');
}
