import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:phoneagent/services/api_client.dart';
import 'package:phoneagent/services/outbox.dart';

OutboxRequest req(String name, {String? lane}) =>
    OutboxRequest('POST', '/x', lane ?? name, {'n': name});

void main() {
  late Directory dir;
  late DateTime clock;
  late List<String> problems;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('outbox');
    clock = DateTime(2026);
    problems = [];
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<Outbox> open({int max = 1000}) => Outbox.open(dir,
      onProblem: problems.add, now: () => clock, maxEntries: max);
  Future<void> put(Outbox o, String n, {String? lane}) =>
      o.enqueue(req(n, lane: lane), account: 'a');

  /// Drains, failing the names in [errors]; returns the names attempted.
  Future<List<String>> drain(Outbox o,
      {Map<String, Object> errors = const {}, String account = 'a'}) async {
    final tried = <String>[];
    await o.drain((r) async {
      final n = r.body['n'] as String;
      tried.add(n);
      if (errors[n] != null) throw errors[n]!;
    }, account: account);
    return tried;
  }

  test('delivers in order, once', () async {
    final o = await open();
    await Future.wait([put(o, '1'), put(o, '2'), put(o, '3')]);
    expect(await drain(o), ['1', '2', '3']);
    expect(await drain(o), isEmpty);
    expect(dir.listSync(), isEmpty);
  });

  test('keeps entries across a restart, in order', () async {
    final o = await open();
    await put(o, '1');
    await put(o, '2');
    final again = await open();
    await put(again, '3');
    expect(await drain(again), ['1', '2', '3']);
  });

  test('a network error stops the pass and is retried after a pause', () async {
    final o = await open();
    await put(o, '1');
    await put(o, '2');
    expect(await drain(o, errors: {'1': const SocketException('down')}), ['1']);
    expect(await drain(o), isEmpty);
    clock = clock.add(const Duration(minutes: 3));
    expect(await drain(o), ['1', '2']);
  });

  test('a request that always times out does not hold up the rest', () async {
    final o = await open();
    await put(o, 'big');
    await put(o, 'small');
    final errors = {'big': TimeoutException('slow')};
    expect(await drain(o, errors: errors), ['big']);
    clock = clock.add(const Duration(seconds: 11));
    expect(await drain(o, errors: errors), ['small']);
  });

  test('retries what may pass later, drops what never will', () async {
    for (final s in [401, 403, 408, 429, 500, 502, 503]) {
      final o = await open();
      await put(o, 'x');
      await drain(o, errors: {'x': ApiException(s, 'no')});
      expect(o.length, 1, reason: '$s is kept');
      clock = clock.add(const Duration(minutes: 3));
      expect(await drain(o), ['x'], reason: '$s is retried');
    }
    for (final s in [400, 404, 413]) {
      final o = await open();
      await put(o, 'x');
      await drain(o, errors: {'x': ApiException(s, 'no')});
      expect(o.length, 0, reason: '$s is dropped');
    }
    expect(problems.where((p) => p.contains('Dropped')), hasLength(3));
  });

  test('an answer that is not from the API Server is never final', () async {
    final o = await open();
    await put(o, 'x');
    await drain(o, errors: {'x': ApiException(404, 'proxy', fromServer: false)});
    expect(o.length, 1);
  });

  test('a refused entry holds back only its own lane', () async {
    final o = await open();
    await put(o, 'm1-sent', lane: 'm1');
    await put(o, 'm2-sent', lane: 'm2');
    await put(o, 'm1-delivered', lane: 'm1');
    expect(await drain(o, errors: {'m1-sent': ApiException(403, 'no')}),
        ['m1-sent', 'm2-sent']);
    expect(await drain(o), isEmpty);
    clock = clock.add(const Duration(minutes: 3));
    expect(await drain(o), ['m1-sent', 'm1-delivered']);
  });

  test('entries added during a drain go out, and drains do not overlap', () async {
    final o = await open();
    await put(o, '1');
    final tried = <String>[];
    final gate = Completer<void>();
    Future<void> send(OutboxRequest r) async {
      tried.add(r.body['n'] as String);
      await gate.future;
    }

    final first = o.drain(send, account: 'a');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await put(o, '2');
    final second = o.drain(send, account: 'a');
    gate.complete();
    await Future.wait([first, second]);
    expect(tried, ['1', '2']);
  });

  test('is bounded, dropping the oldest', () async {
    final o = await open(max: 2);
    await put(o, '1');
    await put(o, '2');
    await put(o, '3');
    expect(await drain(o), ['2', '3']);
    expect(problems.single, contains('Dropped'));
  });

  test('gives up on an entry after a week', () async {
    final o = await open();
    await put(o, '1');
    clock = clock.add(const Duration(days: 8));
    expect(await drain(o), isEmpty);
    expect(o.length, 0);
  });

  test('never posts one account\'s entries as another', () async {
    final o = await open();
    await put(o, '1');
    expect(await drain(o, account: 'b'), isEmpty);
    expect(o.length, 0);
  });

  test('ignores half-written and corrupt files', () async {
    File('${dir.path}/000000000001~.json.tmp').writeAsStringSync('{"a":');
    File('${dir.path}/000000000002~.json').writeAsStringSync('garbage');
    final o = await open();
    await put(o, '1');
    expect(await drain(o), ['1']);
    expect(dir.listSync(), isEmpty);
  });

  test('onStored runs once the entry is on disk and before it can be sent', () async {
    final o = await open();
    var onDisk = 0;
    await o.enqueue(req('1'), account: 'a', source: 'ev', onStored: () async {
      onDisk = dir.listSync().length;
      expect(await drain(o), isEmpty);
    });
    expect(onDisk, 1);
    expect(await drain(o), ['1']);
  });
}
