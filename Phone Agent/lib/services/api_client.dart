import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

import '../models/message.dart';
import 'outbox.dart';
import 'storage.dart';

class ApiException implements Exception {
  final int status;
  final String message;

  /// False when the body was not the API Server's own error envelope, i.e. a
  /// proxy or captive portal answered in its place.
  final bool fromServer;
  ApiException(this.status, this.message, {this.fromServer = true});

  /// Whether the same request may succeed later.
  bool get retryable =>
      !fromServer || status >= 500 || const {401, 403, 408, 429}.contains(status);
  @override
  String toString() => 'ApiException($status): $message';
}

/// Client for the API Server. Uses the user JWT for login/registration and the
/// opaque device token for the mobile gateway endpoints.
class ApiClient {
  // Without a limit a connection that dies quietly (Wi-Fi to mobile, say) is
  // awaited forever, and the loop that awaits it stops with it.
  static const _timeout = Duration(seconds: 30);

  /// Longer than the server's own 30s limit on writing a response: the messages
  /// in it are already claimed, so giving up early would lose them.
  static const _pullTimeout = Duration(seconds: 60);

  /// An inbox post can carry megabytes of MMS over a slow uplink.
  static const _uploadTimeout = Duration(minutes: 3);

  final Storage storage;
  final http.Client _http;

  ApiClient(this.storage, {http.Client? client})
      : _http = client ?? http.Client();

  String get _base => (storage.apiBase ?? '').replaceAll(RegExp(r'/$'), '');

  Uri _uri(String path) => Uri.parse('$_base$path');

  Map<String, String> _headers(String? token) => {
        'Content-Type': 'application/json',
        if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
      };

  dynamic _decode(http.Response res) {
    dynamic parse() => res.body.isNotEmpty ? jsonDecode(res.body) : null;
    if (res.statusCode < 200 || res.statusCode >= 300) {
      dynamic body;
      try {
        body = parse();
      } on FormatException {
        // An error page from something in between; the status still counts.
      }
      final known = body is Map && body['error'] != null;
      throw ApiException(
          res.statusCode, known ? body['error'].toString() : 'HTTP ${res.statusCode}',
          fromServer: known);
    }
    return parse();
  }

  /// Authenticates a user and stores the JWT. Returns the user email.
  Future<String> login(String email, String password) async {
    final res = await _http.post(
      _uri('/api/auth/login'),
      headers: _headers(null),
      body: jsonEncode({'email': email, 'password': password}),
    ).timeout(_timeout);
    final data = _decode(res) as Map<String, dynamic>;
    storage.jwt = data['access_token'] as String?;
    final user = data['user'] as Map<String, dynamic>?;
    storage.userEmail = user?['email'] as String?;
    return storage.userEmail ?? email;
  }

  /// Registers this device and stores the returned device token. [appVersion]
  /// defaults to the running build's version, so the server's device list can't
  /// drift from what is actually installed.
  Future<void> registerDevice({
    required String deviceId,
    required String name,
    String platform = 'android',
    String? appVersion,
    String? pushToken,
  }) async {
    appVersion ??= await _appVersion();
    final res = await _http.post(
      _uri('/api/mobile/v1/device'),
      headers: _headers(storage.jwt),
      body: jsonEncode({
        'device_id': deviceId,
        'name': name,
        'platform': platform,
        'app_version': appVersion,
        if (pushToken != null) 'push_token': pushToken,
      }),
    ).timeout(_timeout);
    final data = _decode(res) as Map<String, dynamic>;
    storage.deviceId = deviceId;
    storage.deviceName = name;
    storage.deviceToken = data['auth_token'] as String?;
  }

  /// Pulls pending messages for this device (the server marks them Processed).
  Future<List<GatewayMessage>> pullMessages() async {
    final res = await _http.get(
      _uri('/api/mobile/v1/messages?redeliver=1'),
      headers: _headers(storage.deviceToken),
    ).timeout(_pullTimeout);
    final data = _decode(res) as Map<String, dynamic>;
    final items = (data['items'] as List<dynamic>? ?? []);
    return items
        .map((e) => GatewayMessage.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// Delivers one request from the outbox.
  Future<void> send(OutboxRequest r) async {
    final req = http.Request(r.method, _uri(r.path))
      ..headers.addAll(_headers(storage.deviceToken))
      ..body = jsonEncode(r.body);
    if (r.key != null) req.headers['Idempotency-Key'] = r.key!;
    final res = await _http
        .send(req)
        .then(http.Response.fromStream)
        .timeout(r.path.endsWith('/inbox') ? _uploadTimeout : _timeout);
    _decode(res);
  }

  /// A message's delivery state, for the outbox.
  static OutboxRequest messageReport(String id, String status, {String? error}) =>
      OutboxRequest('PATCH', '/api/mobile/v1/messages/$id', 'message $id',
          {'status': status, if (error != null) 'error': error});

  /// An incoming SMS, data SMS, or MMS for the server's inbox. [type] is 'sms'
  /// (default), 'data', or 'mms'. [simSlot] is the 0-based slot the message
  /// arrived on. When [encrypted] is true, phone_number + message are already
  /// ciphertext. [eventId] is the native event this came from. Inbox posts need
  /// no order, so each has a lane to itself.
  static OutboxRequest inboxPost(
          String eventId, String phoneNumber, String message,
          {String type = 'sms',
          DateTime? receivedAt,
          int? simSlot,
          bool encrypted = false,
          String? dataPayload,
          int? dataPort,
          String? subject,
          List<Map<String, dynamic>>? attachments}) =>
      OutboxRequest('POST', '/api/mobile/v1/inbox', 'inbox $eventId', key: eventId, {
        'type': type,
        'phone_number': phoneNumber,
        'message': message,
        'encrypted': encrypted,
        if (receivedAt != null)
          'received_at': receivedAt.toUtc().toIso8601String(),
        if (simSlot != null) 'sim_slot': simSlot,
        if (dataPayload != null) 'data_payload': dataPayload,
        if (dataPort != null) 'data_port': dataPort,
        if (subject != null) 'subject': subject,
        if (attachments != null) 'attachments': attachments,
      });

  /// An incoming/outgoing call event for the server's call log. [eventId] is the
  /// native event this came from.
  static OutboxRequest callReport(String eventId, String phoneNumber,
          {required String direction,
          required String status,
          int? simSlot,
          int? duration,
          DateTime? startedAt}) =>
      OutboxRequest('POST', '/api/mobile/v1/calls', 'calls', key: eventId, {
        'phone_number': phoneNumber,
        'direction': direction,
        'status': status,
        if (simSlot != null) 'sim_slot': simSlot,
        if (duration != null) 'duration': duration,
        if (startedAt != null) 'started_at': startedAt.toUtc().toIso8601String(),
      });

  /// The running build's `version+build` string. Registration is not worth
  /// failing over a missing platform channel, so this falls back to the version
  /// declared in pubspec.yaml.
  Future<String> _appVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      return info.buildNumber.isEmpty
          ? info.version
          : '${info.version}+${info.buildNumber}';
    } catch (_) {
      return '1.0.0';
    }
  }

  /// Sends a heartbeat ping. When [sims] is provided it is reported to the
  /// server so it can advertise the device's available SIM slots.
  Future<void> ping({List<Map<String, dynamic>>? sims}) async {
    final res = await _http.post(
      _uri('/api/mobile/v1/ping'),
      headers: _headers(storage.deviceToken),
      body: sims != null ? jsonEncode({'sims': sims}) : null,
    ).timeout(_timeout);
    _decode(res);
  }

  /// Tells the server this device has stopped routing, so the panel and Web App
  /// show it offline at once instead of waiting out the heartbeat timeout.
  Future<void> reportOffline() async {
    final res = await _http.post(
      _uri('/api/mobile/v1/offline'),
      headers: _headers(storage.deviceToken),
    ).timeout(_timeout);
    _decode(res);
  }
}
