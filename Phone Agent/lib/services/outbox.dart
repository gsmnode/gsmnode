import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'api_client.dart';
import 'durable.dart';

/// One call to the API Server that has to arrive eventually. Requests sharing a
/// [lane] are never reordered, nor sent past one that is still waiting.
class OutboxRequest {
  final String method;
  final String path;
  final String lane;
  final Map<String, dynamic> body;

  /// Names what the request is about, the same on every attempt, so the server
  /// can tell a repeat. Null where repeating does no harm.
  final String? key;
  const OutboxRequest(this.method, this.path, this.lane, this.body, {this.key});
}

/// Requests waiting to be delivered, one file each, so that neither an outage
/// nor a crash loses them. Files rather than preferences: an MMS can run to
/// several megabytes.
///
/// Delivery is at least once. A request whose answer got lost is repeated, which
/// the server recognises by its [OutboxRequest.key].
class Outbox {
  Outbox._(this._dir, this._onProblem, this._now, this._maxEntries);

  static const _maxAge = Duration(days: 7);

  final Directory _dir;
  final void Function(String) _onProblem;
  final DateTime Function() _now;
  final int _maxEntries;

  final _writes = SerialQueue();
  final _items = <_Item>[];
  int _seq = 0;

  bool _draining = false;
  bool _drainAgain = false;
  int _failures = 0;
  DateTime? _pausedUntil;

  static Future<Outbox> open(
    Directory dir, {
    void Function(String)? onProblem,
    DateTime Function()? now,
    int maxEntries = 1000,
  }) async {
    final o = Outbox._(dir, onProblem ?? (_) {}, now ?? DateTime.now, maxEntries);
    await dir.create(recursive: true);
    await for (final f in dir.list()) {
      if (f is File && f.path.endsWith('.tmp')) await deleteIfExists(f);
    }
    for (final name in await jsonNames(dir)) {
      o._seq = max(o._seq, int.tryParse(name.split('~').first) ?? 0);
      final file = File('${dir.path}/$name.json');
      try {
        o._items.add(_Item.of(file, name, await _read(file)));
      } on FormatException {
        await deleteIfExists(file);
      } on TypeError {
        await deleteIfExists(file);
      }
    }
    return o;
  }

  int get length => _items.length;

  /// The native events entries were made from, see [enqueue].
  Iterable<String> get sources =>
      _items.map((i) => i.source).where((s) => s.isNotEmpty);

  /// Stores [r] for delivery under [account]; it is sent for no other.
  ///
  /// [onStored] runs once the entry is safely on disk but before it can be
  /// sent. Deleting the event named [source] there means a crash at any point
  /// leaves the event, the entry, or both — and [sources] tells which events to
  /// discard in the last case.
  Future<void> enqueue(
    OutboxRequest r, {
    required String account,
    String? source,
    Future<void> Function()? onStored,
  }) =>
      _writes.run(() async {
        final name = '${(++_seq).toString().padLeft(12, '0')}~${source ?? ''}';
        final file = File('${_dir.path}/$name.json');
        final json = {
          'method': r.method,
          'path': r.path,
          'lane': r.lane,
          'account': account,
          'created': _now().millisecondsSinceEpoch,
          'body': r.body,
          if (r.key != null) 'key': r.key,
        };
        await writeAtomically(file, jsonEncode(json));
        try {
          await onStored?.call();
        } finally {
          _items.add(_Item.of(file, name, json));
        }
        while (_items.length > _maxEntries) {
          final oldest = _items.first;
          await _remove(oldest);
          _onProblem('Dropped the oldest unsent report (${oldest.lane}): '
              'more than $_maxEntries are waiting');
        }
      });

  /// Sends everything that is due, until the outbox is empty or the server
  /// cannot be reached. A call made while another is running makes that one go
  /// round again instead of sending alongside it.
  Future<void> drain(
    Future<void> Function(OutboxRequest) send, {
    required String account,
    bool Function()? keepGoing,
  }) async {
    if (_draining) {
      _drainAgain = true;
      return;
    }
    _draining = true;
    try {
      do {
        _drainAgain = false;
        await _pass(send, account, keepGoing ?? () => true);
      } while (_drainAgain);
    } finally {
      _draining = false;
    }
  }

  Future<void> _pass(
    Future<void> Function(OutboxRequest) send,
    String account,
    bool Function() keepGoing,
  ) async {
    final blocked = <String>{};
    for (final item in List.of(_items)) {
      if (!keepGoing() || _waiting(_pausedUntil)) return;
      if (blocked.contains(item.lane) || !_items.contains(item)) continue;

      if (item.account != account) {
        await _remove(item);
        _onProblem('Dropped a report left over from another account');
        continue;
      }
      if (_now().difference(item.created) > _maxAge) {
        await _remove(item);
        _onProblem('Dropped ${item.lane}: undeliverable for ${_maxAge.inDays} days');
        continue;
      }
      if (_waiting(item.retryAt)) {
        blocked.add(item.lane);
        continue;
      }

      final OutboxRequest request;
      try {
        request = _request(await _read(item.file));
      } on PathNotFoundException {
        _items.remove(item);
        continue;
      }
      try {
        await send(request);
        _failures = 0;
        await _remove(item);
      } on ApiException catch (e) {
        if (!e.retryable) {
          await _remove(item);
          _onProblem('Dropped ${item.lane}, the server refused it: $e');
        } else if (e.status == 401 || e.status == 429) {
          _pause(e);
        } else {
          // Possibly just this one, so let the others through.
          item.retryAt = _now().add(_backoff(++item.failures));
          blocked.add(item.lane);
          if (item.failures == 1) _onProblem('Will retry ${item.lane}: $e');
        }
      } on TimeoutException catch (e) {
        _pause(e);
        // In case it is the size of this one, let another go first next time.
        item.retryAt = _now().add(_backoff(++item.failures) * 2);
      } catch (e) {
        _pause(e);
      }
    }
  }

  bool _waiting(DateTime? until) => until != null && until.isAfter(_now());

  void _pause(Object e) {
    _pausedUntil = _now().add(_backoff(++_failures));
    if (_failures == 1) {
      _onProblem('Server unreachable, ${_items.length} report(s) waiting: $e');
    }
  }

  static Duration _backoff(int failures) =>
      Duration(seconds: min(120, 5 << min(failures, 5)));

  Future<void> _remove(_Item item) async {
    _items.remove(item);
    await deleteIfExists(item.file);
  }

  static Future<Map<String, dynamic>> _read(File file) async =>
      jsonDecode(await file.readAsString()) as Map<String, dynamic>;

  static OutboxRequest _request(Map<String, dynamic> j) => OutboxRequest(
        j['method'] as String,
        j['path'] as String,
        j['lane'] as String,
        j['body'] as Map<String, dynamic>,
        key: j['key'] as String?,
      );
}

/// What is kept in memory about a stored request; the body stays on disk.
class _Item {
  final File file;
  final String source;
  final String lane;
  final String account;
  final DateTime created;
  int failures = 0;
  DateTime? retryAt;

  _Item.of(this.file, String name, Map<String, dynamic> j)
      : source = name.split('~').last,
        lane = j['lane'] as String,
        account = j['account'] as String,
        created = DateTime.fromMillisecondsSinceEpoch(j['created'] as int);
}
