// Screens against a played server: answers that arrive out of order, encrypted
// lists that open row by row, and what the forms refuse before sending.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:phoneapp/main.dart';
import 'package:phoneapp/screens/calls_screen.dart';
import 'package:phoneapp/screens/devices_screen.dart';
import 'package:phoneapp/screens/inbox_screen.dart';
import 'package:phoneapp/screens/messages_screen.dart';
import 'package:phoneapp/screens/send_screen.dart';
import 'package:phoneapp/screens/webhooks_screen.dart';
import 'package:phoneapp/services/api_client.dart';
import 'package:phoneapp/services/crypto_service.dart';
import 'package:phoneapp/theme.dart';
import 'package:phoneapp/widgets/ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response items(List<Map<String, Object?>> rows) => http.Response(
      jsonEncode({'items': rows}),
      200,
      headers: {'content-type': 'application/json'},
    );

Future<void> serve(Future<http.Response> Function(http.Request) handler) async {
  SharedPreferences.setMockInitialValues({'jwt': 'token'});
  await bootstrapServices();
  apiClient = ApiClient(storage, client: MockClient(handler));
}

Future<void> show(WidgetTester tester, Widget screen) => tester.pumpWidget(
      MaterialApp(theme: gsmnodeLightTheme(), home: Scaffold(body: screen)),
    );

/// Opens a value only when the test says so.
class HeldCrypto extends CryptoService {
  HeldCrypto(super.storage);
  final held = <String, Completer<String>>{};

  @override
  Future<String> tryDecrypt(Object? value) =>
      (held['$value'] ??= Completer<String>()).future;
}

const sealed = 'gsmenc:v1:';

Map<String, Object?> message(String id, {bool encrypted = false}) => {
      'id': id,
      'type': 'sms',
      'phone_numbers': ['${encrypted ? sealed : ''}number-$id'],
      'text_message': '${encrypted ? sealed : ''}text-$id',
      'status': 'Sent',
      'encrypted': encrypted,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a slow answer does not replace a newer filter', (tester) async {
    final answers = <String, Completer<http.Response>>{};
    await serve((r) =>
        (answers[r.url.query] = Completer<http.Response>()).future);
    await show(tester, const MessagesScreen());
    await tester.pump();

    await tester.tap(find.text('All statuses'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Failed').last);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    answers['page=1&per_page=50&status=Failed']!.complete(items([message('failed')]));
    await tester.pump();
    await tester.pump();
    answers['page=1&per_page=50']!.complete(items([message('any')]));
    await tester.pump();
    await tester.pump();

    expect(find.text('text-failed'), findsOneWidget);
    expect(find.text('text-any'), findsNothing);
  });

  /// Serves [total] rows of [path] a page at a time, and records the queries.
  Future<List<Map<String, String>>> servePages(
      String path, int total, Map<String, Object?> Function(int) row,
      {bool Function(Map<String, String>)? fail}) async {
    final asked = <Map<String, String>>[];
    await serve((r) async {
      if (!r.url.path.endsWith(path)) return items([]);
      final q = r.url.queryParameters;
      asked.add(q);
      if (fail?.call(q) ?? false) return http.Response('{"error":"broken"}', 502);
      final per = int.parse(q['per_page']!);
      final from = (int.parse(q['page']!) - 1) * per;
      return http.Response(
          jsonEncode({
            'items': [
              for (var i = from; i < from + per && i < total; i++) row(i),
            ],
            'total': total,
          }),
          200);
    });
    return asked;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> toEnd(WidgetTester tester) async {
    await tester.scrollUntilVisible(find.text('Load more'), 2000,
        scrollable: find.byType(Scrollable).first, maxScrolls: 100);
    await settle(tester);
  }

  testWidgets('older messages load on request, until there are none',
      (tester) async {
    final asked = await servePages('/messages', 60, (i) => message('m$i'));
    await show(tester, const MessagesScreen());
    await settle(tester);
    await toEnd(tester);
    await tester.tap(find.text('Load more'));
    await settle(tester);
    await tester.scrollUntilVisible(find.text('text-m59'), 2000,
        scrollable: find.byType(Scrollable).first, maxScrolls: 100);
    expect(find.text('Load more'), findsNothing);
    expect(asked.map((q) => q['page']), ['1', '2']);
  });

  testWidgets('a page that fails says so by the button, and can be retried',
      (tester) async {
    var broken = true;
    await servePages('/messages', 60, (i) => message('m$i'),
        fail: (q) => broken && q['page'] == '2');
    await show(tester, const MessagesScreen());
    await settle(tester);
    await toEnd(tester);
    await tester.tap(find.text('Load more'));
    await settle(tester);
    expect(find.text('broken'), findsOneWidget);
    broken = false;
    await toEnd(tester);
    await tester.tap(find.text('Load more'));
    await settle(tester);
    expect(find.text('broken'), findsNothing);
  });

  testWidgets('the inbox tabs and call filter are applied by the server',
      (tester) async {
    final inbox = await servePages('/inbox', 60,
        (i) => {'id': 'i$i', 'phone_number': '+$i', 'message': 'in-$i'});
    await show(tester, const InboxScreen());
    await settle(tester);
    expect(find.text('60'), findsWidgets, reason: 'counts are of the server');
    inbox.clear();
    await tester.tap(find.text('SMS'));
    await settle(tester);
    expect(inbox.single, {'page': '1', 'per_page': '50', 'type': 'sms'});

    final calls = await servePages('/calls', 1,
        (i) => {'id': 'c$i', 'phone_number': '+1', 'direction': 'incoming'});
    await show(tester, const CallsScreen());
    await settle(tester);
    calls.clear();
    await tester.ensureVisible(find.text('Incoming'));
    await tester.tap(find.text('Incoming'));
    await settle(tester);
    expect(calls.single['direction'], 'incoming');
  });

  testWidgets('an empty inbox tab is named as on its chip', (tester) async {
    await servePages('/inbox', 0, (_) => {});
    await show(tester, const InboxScreen());
    await settle(tester);
    expect(find.text('No messages yet.'), findsOneWidget);
    for (final label in ['SMS', 'Data SMS', 'MMS']) {
      await tester.tap(find.text(label));
      await settle(tester);
      expect(find.text('No $label messages yet.'), findsOneWidget);
    }
  });

  testWidgets('a list that failed to load does not claim to be empty',
      (tester) async {
    await serve((_) async => http.Response('{"error":"broken"}', 502));
    for (final screen in const [
      MessagesScreen(), InboxScreen(), CallsScreen(), DevicesScreen(), WebhooksScreen(), //
    ]) {
      await show(tester, screen);
      await settle(tester);
      expect(find.text('broken'), findsOneWidget, reason: '$screen');
      expect(find.byType(EmptyState), findsNothing, reason: '$screen');
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('encrypted messages appear as they are opened', (tester) async {
    await serve((_) async => items([
          message('a', encrypted: true),
          message('b', encrypted: true),
          message('c'),
        ]));
    final held = HeldCrypto(storage);
    crypto = held;
    await show(tester, const MessagesScreen());
    await tester.pump();
    await tester.pump();

    // Nothing is open yet, and the list is already there.
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('text-c'), findsOneWidget);
    expect(find.text(CryptoService.opening), findsWidgets);
    expect(find.textContaining(sealed), findsNothing,
        reason: 'ciphertext is never shown');

    held.held['${sealed}number-b']!.complete('+48555');
    held.held['${sealed}text-b']!.complete('hello from b');
    await tester.pump();
    await tester.pump();
    expect(find.text('hello from b'), findsOneWidget);
    expect(find.text('+48555'), findsOneWidget);
  });

  testWidgets('plain text that looks encrypted is shown as it is',
      (tester) async {
    await serve((_) async => items([
          {...message('a'), 'text_message': '${sealed}not really'},
        ]));
    await show(tester, const MessagesScreen());
    await tester.pump();
    await tester.pump();
    expect(find.text('${sealed}not really'), findsOneWidget);
  });

  testWidgets('a webhook added during a load is not lost to it',
      (tester) async {
    final hook = {'id': 'h1', 'event': 'sms:sent', 'url': 'http://a.test/h'};
    final first = Completer<http.Response>();
    var gets = 0;
    await serve((r) async {
      if (r.method == 'POST') return http.Response(jsonEncode(hook), 201);
      return gets++ == 0 ? first.future : items([hook]);
    });
    await show(tester, const WebhooksScreen());
    await tester.enterText(find.byType(TextField), 'http://a.test/h');
    await tester.tap(find.text('Add webhook'));
    await tester.pump();
    await tester.pump();
    first.complete(items([])); // read before the webhook was added
    await tester.pump();
    await tester.pump();
    expect(find.text('http://a.test/h', skipOffstage: false), findsOneWidget);
  });

  testWidgets('a server slower than the poll still fills the device list',
      (tester) async {
    final answers = <Completer<http.Response>>[];
    await serve((_) {
      answers.add(Completer<http.Response>());
      return answers.last.future;
    });
    await show(tester, const DevicesScreen());
    await tester.pump(const Duration(seconds: 25));
    answers.first.complete(items([
      {'id': 'd1', 'device_id': 'pixel', 'name': 'Office', 'sims': []},
    ]));
    await tester.pump();
    await tester.pump();
    expect(find.text('Office'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('encrypted inbox items appear as they are opened',
      (tester) async {
    await serve((_) async => items([
          {
            'id': 'a',
            'phone_number': '${sealed}n',
            'message': '${sealed}m',
            'encrypted': true,
          },
        ]));
    final held = HeldCrypto(storage);
    crypto = held;
    await show(tester, const InboxScreen());
    await tester.pump();
    await tester.pump();
    expect(find.text(CryptoService.opening), findsWidgets);

    held.held['${sealed}n']!.complete('+48555');
    held.held['${sealed}m']!.complete('incoming');
    await tester.pump();
    await tester.pump();
    expect(find.text('incoming'), findsOneWidget);
  });

  testWidgets('blank device fields fall back', (tester) async {
    await serve((_) async => items([
          {
            'id': 'd1',
            'device_id': 'pixel',
            'name': '',
            'sims': [
              {'slot': 0, 'carrier': '', 'display_name': 'Work', 'number': ''},
            ],
          },
        ]));
    await show(tester, const DevicesScreen());
    await tester.pump();
    await tester.pump();
    expect(find.text('Slot 0 · Work'), findsOneWidget);

    await tester.tap(find.text('Remove'));
    await tester.pump();
    expect(find.text('Remove device "pixel"?'), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); // stops the poller
  });

  group('attachmentProblem', () {
    const mb = 1024 * 1024;

    test('lets through what the server takes', () {
      expect(attachmentProblem('a.jpg', 5 * mb, const []), isNull);
      expect(attachmentProblem('a.jpg', 3 * mb, const [5 * mb, 5 * mb]), isNull);
    });

    test('names a file that is too large', () {
      final problem = attachmentProblem('a.jpg', 5 * mb + 1, const []);
      expect(problem, contains('a.jpg'));
      expect(problem, contains('5 MB'));
    });

    test('stops at the total and the count', () {
      expect(
        attachmentProblem('a.jpg', 4 * mb, List.filled(4, 5 * mb)),
        contains('23 MB'),
      );
      expect(attachmentProblem('a.jpg', 1, List.filled(20, 1)), contains('20'));
    });
  });

  group('CryptoService', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await bootstrapServices();
      storage.encPassphrase = 'zażółć pass';
    });

    test('opens what the Web App sealed', () async {
      // Sealed by crypto.js, with the passphrase above.
      const fromWeb = 'gsmenc:v1:HOASxsrnGpx4RngZ9dwftnaD8gERwng1pTKmmeAXbY3Ztrh6ue2EdYGgCxCN2LYwv6lMW5lKcsKMfZU=';
      expect(await crypto.decrypt(fromWeb), 'hej ółć 🙂');
    });

    test('opens a value once, however often it is shown', () async {
      final sealed = await crypto.encrypt('hello');
      final first = Stopwatch()..start();
      await crypto.decrypt(sealed);
      first.stop();
      final again = Stopwatch()..start();
      for (var i = 0; i < 20; i++) {
        expect(await crypto.decrypt(sealed), 'hello');
      }
      expect(again.elapsed, lessThan(first.elapsed));
    });

    test('a corrected passphrase is tried afresh', () async {
      final sealed = await crypto.encrypt('hello');
      storage.encPassphrase = 'wrong';
      expect(await crypto.tryDecrypt(sealed), CryptoService.unreadable);
      storage.encPassphrase = 'zażółć pass';
      expect(await crypto.tryDecrypt(sealed), 'hello');
    });

    test('openEach stops when told to', () async {
      final seen = <int>[];
      await CryptoService.openEach(
        List.generate(100, (i) => i),
        (i) async => seen.add(i),
        stopped: () => seen.length >= 10,
      );
      expect(seen, hasLength(10));
    });
  });
}
