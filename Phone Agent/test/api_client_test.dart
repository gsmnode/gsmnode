import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:phoneagent/services/api_client.dart';
import 'package:phoneagent/services/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<ApiClient> client(Future<http.Response> Function(http.Request) h) async {
    SharedPreferences.setMockInitialValues({'flutter.api_base': 'http://server'});
    return ApiClient(await Storage.create(), client: MockClient(h));
  }

  Future<Object?> errorFor(http.Response res) async {
    final api = await client((_) async => res);
    try {
      await api.send(ApiClient.messageReport('1', 'Sent'));
      return null;
    } catch (e) {
      return e;
    }
  }

  test('only a refusal by the API Server itself is final', () async {
    final own = await errorFor(http.Response('{"error":"not found"}', 404));
    expect((own as ApiException).retryable, isFalse);
    expect(own.message, 'not found');
    final proxy = await errorFor(http.Response('404 page not found', 404));
    expect((proxy as ApiException).retryable, isTrue);
  });

  test('a captive portal\'s 200 is not a success', () async {
    expect(await errorFor(http.Response('<html>log in</html>', 200)),
        isA<FormatException>());
    expect(await errorFor(http.Response('{}', 200)), isNull);
  });

  // testWidgets for its fake clock.
  testWidgets('a pull that never answers is given up, after the server has',
      (tester) async {
    final api = await client((_) => Completer<http.Response>().future);
    Object? error;
    unawaited(api.pullMessages().then<void>((_) {}, onError: (e) => error = e));
    await tester.pump(const Duration(seconds: 45));
    expect(error, isNull);
    await tester.pump(const Duration(seconds: 20));
    expect(error, isA<TimeoutException>());
  });
}
