import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:phoneagent/services/handled_messages.dart';

void main() {
  late Directory dir;
  late File file;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('handled');
    file = File('${dir.path}/handled.json');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('each message begins once, across restarts', () async {
    final h = await HandledMessages.open(file);
    expect(await Future.wait([h.begin('a'), h.begin('a'), h.begin('b')]),
        [true, false, true]);
    final again = await HandledMessages.open(file);
    expect(await again.begin('b'), isFalse);
    expect(await again.begin('c'), isTrue);
  });

  test('forgets the oldest first', () async {
    final h = await HandledMessages.open(file, max: 2);
    for (final id in ['a', 'b', 'c']) {
      await h.begin(id);
    }
    expect(await h.begin('c'), isFalse);
    expect(await h.begin('b'), isFalse);
    expect(await h.begin('a'), isTrue);
  });

  test('starts over when the file is unreadable', () async {
    for (final junk in ['{', '{"a":1}', '[1]']) {
      file.writeAsStringSync(junk);
      expect(await (await HandledMessages.open(file)).begin('a'), isTrue);
    }
  });
}
