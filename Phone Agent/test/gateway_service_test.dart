import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:phoneagent/services/api_client.dart';
import 'package:phoneagent/services/gateway_service.dart';
import 'package:phoneagent/services/sms_service.dart';
import 'package:phoneagent/services/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The native side: records sends, and drops events where Kotlin would.
class FakeSms extends SmsService {
  FakeSms(this.root);
  final Directory root;
  final sent = <String>[];
  final signal = StreamController<void>.broadcast();
  Future<void> Function(String phone)? onSend;
  int _n = 0;

  void event(Map<String, dynamic> e, {bool announce = true}) {
    final dir = Directory('${root.path}/events')..createSync(recursive: true);
    File('${dir.path}/${'${_n++}'.padLeft(5, '0')}.json')
        .writeAsStringSync(jsonEncode(e));
    if (announce) signal.add(null);
  }

  @override
  Future<String> dataDir() async => root.path;
  @override
  Stream<void> events() => signal.stream;
  @override
  Future<void> sendSms(String phoneNumber, String message,
      {int? simSlot, String? messageId, int recipient = 0, int recipients = 1}) async {
    await onSend?.call(phoneNumber);
    sent.add('$phoneNumber:$message');
  }

  @override
  Future<List<SimInfo>> getSims() async => [];
  @override
  Future<void> startBackgroundService() async {}
  @override
  Future<void> stopBackgroundService() async {}
  @override
  Future<bool> isServiceRunning() async => true;
}

/// The API Server. [online] false makes every call a network error.
class FakeServer {
  bool online = true;
  List<Map<String, dynamic>> pending = [];
  final reports = <String>[];
  final inbox = <Map<String, dynamic>>[];
  final calls = <Map<String, dynamic>>[];
  final keys = <String?>[]; // Idempotency-Key of each inbox and call report
  http.Response? Function(http.Request)? intercept;

  Future<http.Response> handle(http.Request r) async {
    if (!online) throw const SocketException('offline');
    final special = intercept?.call(r);
    if (special != null) return special;
    http.Response json(Object o) => http.Response(jsonEncode(o), 200,
        headers: {'content-type': 'application/json'});
    final path = r.url.path.replaceFirst('/api/mobile/v1/', '');
    Map<String, dynamic> body() => jsonDecode(r.body) as Map<String, dynamic>;
    if (path == 'messages') {
      final items = pending;
      pending = [];
      return json({'items': items});
    }
    if (path.startsWith('messages/')) {
      final b = body();
      reports.add('${path.substring(9)} ${b['status']}'
          '${b['error'] != null ? ' ${b['error']}' : ''}');
    }
    if (path == 'inbox' || path == 'calls') keys.add(r.headers['Idempotency-Key']);
    if (path == 'inbox') inbox.add(body());
    if (path == 'calls') calls.add(body());
    return json({});
  }
}

Map<String, dynamic> message(String id, {List<String>? to}) => {
      'id': id,
      'type': 'sms',
      'phone_numbers': to ?? ['+$id'],
      'text_message': 'hi',
      'status': 'Processed',
    };

Map<String, dynamic> incoming(String from, String body) => {
      'kind': 'incoming',
      'type': 'sms',
      'from': from,
      'body': body,
      'timestamp': 1700000000000,
      'simSlot': 1,
    };

void main() {
  late Directory root;
  late FakeSms sms;
  late FakeServer server;
  late Storage storage;
  final running = <GatewayService>[];

  setUp(() async {
    root = Directory.systemTemp.createTempSync('gateway');
    sms = FakeSms(root);
    server = FakeServer();
    SharedPreferences.setMockInitialValues({
      'flutter.api_base': 'http://server',
      'flutter.device_token': 't',
      'flutter.user_email': 'me@x',
    });
    storage = await Storage.create();
  });
  tearDown(() async {
    for (final g in running) {
      g.stop();
    }
    running.clear();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    root.deleteSync(recursive: true);
  });

  GatewayService gateway() {
    final g = GatewayService(
        ApiClient(storage, client: MockClient(server.handle)), sms);
    running.add(g);
    return g;
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue, reason: '${server.reports} ${server.inbox}');
  }

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 150));

  test('sends the whole batch when reporting fails, and reports later', () async {
    server.pending = [message('1'), message('2'), message('3')];
    server.intercept = (r) => r.method == 'PATCH'
        ? http.Response('{"error":"upstream error"}', 502)
        : null;
    final g = gateway()..start();
    await until(() => sms.sent.length == 3);
    await settle();
    expect(server.reports, isEmpty);
    g.stop();
    await settle();

    server.intercept = null;
    gateway().start(); // the process was restarted
    await until(() => server.reports.length == 3);
    expect(server.reports, ['1 Sent', '2 Sent', '3 Sent']);
    expect(sms.sent, hasLength(3));
  });

  test('a send that fails does not stop the next message', () async {
    server.pending = [message('1'), message('2')];
    sms.onSend = (p) async => p == '+1' ? throw StateError('no SIM') : null;
    gateway().start();
    await until(() => server.reports.length == 2);
    expect(server.reports[0], startsWith('1 Failed'));
    expect(server.reports[1], '2 Sent');
  });

  test('a radio failure that beats the Sent report is not followed by it', () async {
    server.pending = [message('1')];
    sms.onSend = (_) async {
      sms.event({'kind': 'status', 'messageId': '1', 'status': 'sent', 'success': false});
      await settle();
    };
    gateway().start();
    await until(() => server.reports.isNotEmpty);
    await settle();
    expect(server.reports, ['1 Failed radio rejected message']);
  });

  test('a multipart message is delivered once, with its last part', () async {
    Map<String, dynamic> part(int i) => {
          'kind': 'status', 'messageId': '1', 'status': 'delivered', 'success': true, //
          'pduStatus': 0, 'format': '3gpp', 'part': i, 'parts': 2,
        };
    gateway().start();
    await settle();
    sms.event(part(0));
    await settle();
    expect(server.reports, isEmpty);
    sms.event(part(1));
    await until(() => server.reports.isNotEmpty);
    expect(server.reports, ['1 Delivered']);
  });

  test('an SMS that arrived before Dart was listening is forwarded once', () async {
    sms.event(incoming('+48123', 'early'), announce: false);
    final g = gateway()..start();
    await until(() => server.inbox.isNotEmpty);
    g.stop();
    await settle();
    gateway().start();
    await settle();
    expect(server.inbox, hasLength(1));
    expect(server.inbox.single, {
      'type': 'sms', 'phone_number': '+48123', 'message': 'early', //
      'encrypted': false, 'received_at': '2023-11-14T22:13:20.000Z', 'sim_slot': 1,
    });
    expect(Directory('${root.path}/events').listSync(), isEmpty);
  });

  test('an SMS received offline survives a restart', () async {
    final g = gateway()..start();
    await settle();
    server.online = false;
    sms.event(incoming('+48123', 'offline'));
    await settle();
    expect(server.inbox, isEmpty);
    g.stop();
    await settle();
    server.online = true;
    gateway().start();
    await until(() => server.inbox.isNotEmpty);
    await settle();
    expect(server.inbox, hasLength(1));
  });

  test('a crash between storing an entry and deleting its event sends once', () async {
    sms.event(incoming('+48123', 'x'), announce: false);
    final event = Directory('${root.path}/events').listSync().single as File;
    final copy = event.readAsStringSync();
    server.online = false;
    final g = gateway()..start();
    await until(() => !event.existsSync());
    g.stop();
    await settle();
    event.writeAsStringSync(copy);
    server.online = true;
    gateway().start();
    await until(() => server.inbox.isNotEmpty);
    await settle();
    expect(server.inbox, hasLength(1));
  });

  test('a repeated report carries the key of the first', () async {
    final tried = <String?>[];
    server.intercept = (r) {
      if (!r.url.path.endsWith('/inbox')) return null;
      tried.add(r.headers['Idempotency-Key']);
      throw const SocketException('answer lost');
    };
    final g = gateway()..start();
    await settle();
    sms.event(incoming('+48123', 'a'));
    await until(() => tried.isNotEmpty);
    g.stop();
    await settle();
    server.intercept = null;
    sms.event(incoming('+48123', 'a'), announce: false);
    gateway().start();
    await until(() => server.inbox.length == 2);
    expect(tried.first, isNotNull);
    expect(server.keys.first, tried.first);
    expect(server.keys.toSet(), hasLength(2), reason: 'one key per event');
  });

  test('a message handed over again is not sent again', () async {
    server.pending = [message('1')];
    final g = gateway()..start();
    await until(() => sms.sent.isNotEmpty);
    g.stop();
    await settle();
    server.pending = [message('1'), message('2')]; // the first in doubt
    gateway().start();
    await until(() => sms.sent.length == 2);
    await settle();
    expect(sms.sent, ['+1:hi', '+2:hi']);
  });

  test('a message whose send the app died in is not sent again', () async {
    server.pending = [message('1')];
    final started = Completer<void>();
    sms.onSend = (_) {
      started.complete();
      return Completer<void>().future; // never comes back
    };
    final g = gateway()..start();
    await started.future;
    g.stop();
    sms.onSend = null;
    server.pending = [message('1'), message('2')];
    gateway().start();
    await until(() => sms.sent.isNotEmpty);
    expect(sms.sent, ['+2:hi']);
  });

  test('the pull asks for messages it may have missed', () async {
    final pulls = <Uri>[];
    server.intercept = (r) {
      if (r.url.path.endsWith('/messages')) pulls.add(r.url);
      return null;
    };
    gateway().start();
    await until(() => pulls.isNotEmpty);
    expect(pulls.first.queryParameters['redeliver'], '1');
  });

  test('a stopped gateway forwards nothing', () async {
    final g = gateway()..start();
    await settle();
    g.stop();
    sms.event(incoming('+48123', 'x'));
    await settle();
    expect(server.inbox, isEmpty);
  });

  test('withheld callers and nameless MMS are reported as unknown', () async {
    gateway().start();
    await settle();
    sms.event({
      'kind': 'call', 'number': '', 'direction': 'incoming', 'status': 'missed', //
      'timestamp': 1700000000000,
    });
    sms.event({
      'kind': 'incoming', 'type': 'mms', 'timestamp': 1700000000000, //
      'pdu': base64.encode([0x8C, 0x82, 0x96, ...utf8.encode('Hi'), 0]),
    });
    sms.event({ // a delivery report, not a message
      'kind': 'incoming', 'type': 'mms', 'timestamp': 1700000000000,
      'pdu': base64.encode([0x8C, 0x86]),
    });
    await until(() => server.calls.isNotEmpty && server.inbox.isNotEmpty);
    await settle();
    expect(server.calls.single['phone_number'], 'unknown');
    expect(server.inbox.single['phone_number'], 'unknown');
    expect(server.inbox.single['subject'], 'Hi');
  });

  test('an unreadable event does not block the ones behind it', () async {
    Directory('${root.path}/events').createSync();
    File('${root.path}/events/00000-bad.json').writeAsStringSync('garbage');
    sms.event(incoming('+48123', 'x'), announce: false);
    gateway().start();
    await until(() => server.inbox.isNotEmpty);
    expect(Directory('${root.path}/events').listSync(), isEmpty);
  });
}
