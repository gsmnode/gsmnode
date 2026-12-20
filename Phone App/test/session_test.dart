// The session's life after sign-in: what a rejected, refreshed or replaced
// token does to it, and what the API client makes of an error body.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:phoneapp/main.dart';
import 'package:phoneapp/screens/login_screen.dart';
import 'package:phoneapp/services/api_client.dart';
import 'package:phoneapp/services/auth_store.dart';
import 'package:phoneapp/services/biometric_service.dart';
import 'package:phoneapp/theme.dart';
import 'package:phoneapp/widgets/app_lock_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response json(Object body, [int status = 200]) => http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json'},
      reasonPhrase: status == 200 ? 'OK' : 'Bad Request',
    );

/// Stands the globals up signed in, against a server played by [handler].
Future<void> signedIn(
  Future<http.Response> Function(http.Request) handler, {
  bool lock = false,
}) async {
  SharedPreferences.setMockInitialValues({
    'jwt': 'old',
    'user': jsonEncode({'id': 'u1', 'email': 'me@example.com', 'role': 'user'}),
    'app_lock': lock,
  });
  await bootstrapServices();
  apiClient = ApiClient(storage, client: MockClient(handler));
  auth = AuthStore(apiClient, storage);
}

class RefusingBiometrics extends BiometricService {
  @override
  Future<bool> get supported async => true;
  @override
  Future<AuthOutcome> authenticate(String reason) async =>
      const AuthOutcome.failed();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final rejected = json({'error': 'invalid or expired token'}, 401);

  group('a rejected token', () {
    test('ends the session', () async {
      await signedIn((_) async => rejected);
      await expectLater(apiClient.get('/devices'), throwsA(isA<ApiException>()));
      expect(auth.isAuthenticated, isFalse);
      expect(auth.user, isNull);
      expect(auth.expired, isTrue);
    });

    test('is ignored once the session has moved on to another', () async {
      final answer = Completer<http.Response>();
      await signedIn((_) => answer.future);
      final late = apiClient.get('/devices');
      storage.jwt = 'new';
      answer.complete(rejected);
      await expectLater(late, throwsA(isA<ApiException>()));
      expect(storage.jwt, 'new');
      expect(auth.user, isNotNull);
    });

    test('is the only status that does', () async {
      await signedIn((_) async => json({'error': 'cannot reach PocketBase'}, 502));
      await expectLater(apiClient.get('/devices'), throwsA(isA<ApiException>()));
      expect(auth.isAuthenticated, isTrue);
    });

    test('is not what a failed login is', () async {
      await signedIn((_) async => json({'error': 'invalid credentials'}, 401));
      await auth.logout();
      await expectLater(
          auth.login('me@example.com', 'nope'), throwsA(isA<ApiException>()));
      expect(auth.expired, isFalse);
    });

    testWidgets('leaves the app lock closed', (tester) async {
      await signedIn((_) async => rejected, lock: true);
      biometrics = RefusingBiometrics();
      await tester.pumpWidget(MaterialApp(
        theme: gsmnodeLightTheme(),
        home: const AppLockGate(child: Scaffold(body: Text('the console'))),
      ));
      await tester.pumpAndSettle();
      final gate = tester.state<AppLockGateState>(find.byType(AppLockGate));
      expect(gate.locked, isTrue);

      await auth.renew();
      await tester.pumpAndSettle();
      expect(auth.isAuthenticated, isFalse);
      expect(gate.locked, isTrue);
    });

    testWidgets('is explained on the login screen', (tester) async {
      await signedIn((_) async => rejected);
      await auth.renew();
      await tester.pumpWidget(
        MaterialApp(theme: gsmnodeLightTheme(), home: const LoginScreen()),
      );
      expect(find.textContaining('session has expired'), findsOneWidget);
    });
  });

  group('renew', () {
    test('stores the fresh token and account', () async {
      late http.Request seen;
      await signedIn((r) async {
        seen = r;
        return json({
          'access_token': 'fresh',
          'user': {'id': 'u1', 'email': 'me@example.com', 'role': 'admin'},
        });
      });
      await auth.renew();
      expect(seen.url.path, '/api/auth/refresh');
      expect(seen.headers['Authorization'], 'Bearer old');
      expect(storage.jwt, 'fresh');
      expect(auth.user!.role, 'admin');
    });

    test('keeps the session when the server cannot answer', () async {
      await signedIn((_) async => json({'error': 'cannot reach PocketBase'}, 502));
      await auth.renew();
      expect(storage.jwt, 'old');

      await signedIn((_) async => throw http.ClientException('no route'));
      await auth.renew();
      expect(storage.jwt, 'old');
    });

    test('does not revive a session signed out meanwhile', () async {
      final answer = Completer<http.Response>();
      await signedIn((_) => answer.future);
      final renewing = auth.renew();
      await auth.logout();
      answer.complete(json({
        'access_token': 'fresh',
        'user': {'id': 'u1', 'email': 'me@example.com'},
      }));
      await renewing;
      expect(auth.isAuthenticated, isFalse);
      expect(auth.user, isNull);
    });

    test('asks nothing when nobody is signed in', () async {
      var calls = 0;
      await signedIn((_) async {
        calls++;
        return json({});
      });
      await auth.logout();
      await auth.renew();
      expect(calls, 0);
    });
  });

  group('changePassword', () {
    test('carries on with the token that replaces the revoked one', () async {
      await signedIn((_) async => json({'ok': true, 'access_token': 'fresh'}));
      await auth.changePassword('before', 'afterwards');
      expect(storage.jwt, 'fresh');
      expect(auth.user, isNotNull);
    });

    test('keeps the session on a wrong current password', () async {
      await signedIn(
          (_) async => json({'error': 'current password is incorrect'}, 400));
      await expectLater(auth.changePassword('wrong', 'afterwards'),
          throwsA(isA<ApiException>()));
      expect(storage.jwt, 'old');
    });
  });

  group('error text', () {
    Future<String> messageFor(Object body) async {
      await signedIn((_) async => json(body, 400));
      try {
        await apiClient.get('/users');
      } on ApiException catch (e) {
        return e.message;
      }
      return fail('expected an ApiException');
    }

    test("is the API Server's own", () async {
      expect(await messageFor({'error': 'no such thing'}), 'no such thing');
    });

    test('names the field PocketBase refused', () async {
      expect(
        await messageFor({
          'status': 400,
          'message': 'Failed to create record.',
          'data': {
            'email': {
              'code': 'validation_not_unique',
              'message': 'Value must be unique.',
            },
          },
        }),
        'email: Value must be unique.',
      );
    });

    test("falls back on PocketBase's summary, then the status", () async {
      expect(await messageFor({'message': 'Failed.', 'data': {}}), 'Failed.');
      expect(await messageFor({}), 'Bad Request');
    });
  });
}
