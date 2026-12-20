import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../config.dart';
import '../models/message.dart';
import 'api_client.dart';
import 'crypto_service.dart';
import 'gateway_store.dart';
import 'outbox.dart';
import 'sms_service.dart';

/// A single line in the on-screen activity log.
class LogEntry {
  final DateTime time;
  final String text;
  final bool error;
  LogEntry(this.text, {this.error = false}) : time = DateTime.now();
}

/// Orchestrates the gateway loop: polls the API Server for pending messages,
/// sends them over the radio, reports delivery state, forwards incoming SMS to
/// the inbox, and sends heartbeats.
///
/// Whatever the server has to be told goes through the outbox in
/// [GatewayStore] rather than straight out, so an outage delays it instead of
/// losing it.
///
/// This runs in the foreground while the app is open. Moving the loop to a
/// persistent background/foreground service (WorkManager) is a documented next
/// step — see README.
class GatewayService extends ChangeNotifier {
  final ApiClient api;
  final SmsService sms;

  GatewayService(this.api, this.sms);

  bool _running = false;
  bool get running => _running;

  final List<LogEntry> _log = [];
  List<LogEntry> get log => List.unmodifiable(_log);

  Timer? _pollTimer;
  Timer? _pingTimer;
  StreamSubscription<void>? _eventSub;
  bool _polling = false;
  bool _ingesting = false;
  bool _ingestAgain = false;
  Future<GatewayStore>? _opening;

  /// Messages pulled before their `schedule_at`, held until they come due.
  final List<GatewayMessage> _deferred = [];

  /// Rebuilt on each use so a passphrase change in Settings takes effect without
  /// restarting the gateway. Encryption is off when no passphrase is set.
  CryptoService get _crypto => CryptoService(api.storage.encPassphrase);

  void start() {
    if (_running) return;
    _running = true;
    api.storage.gatewayEnabled = true;
    _log0('Gateway started');

    // Keep the process alive while the screen is off / app backgrounded.
    sms.startBackgroundService().catchError(
        (e) => _log0('Foreground service failed to start: $e', error: true));

    _eventSub = sms.events().listen((_) => _ingest(), onError: (e) {
      _log0('Event stream error: $e', error: true);
    });

    _pollTimer = Timer.periodic(AppConfig.pollInterval, (_) {
      _poll();
      _ingest();
      _drain();
    });
    _ingest();
    _drain();
    _pingTimer = Timer.periodic(AppConfig.pingInterval, (_) => _ping());
    _poll();
    _ping();
    _logSims();
    notifyListeners();
  }

  /// Restores a gateway the user had left running, after a cold start.
  ///
  /// Normally the cached engine keeps this object alive across the app being
  /// closed, so there is nothing to restore. This covers the harder case: the
  /// system killed the process and START_STICKY brought the service back, so
  /// Dart starts from scratch while the notification still promises a running
  /// gateway. A lingering service with the preference unset means the flag
  /// predates this build — believe what the user can see.
  Future<void> resume() async {
    if (_running || !api.storage.isRegistered) return;
    var wanted = api.storage.gatewayEnabled;
    if (!wanted) {
      wanted = await sms.isServiceRunning().catchError((_) => false);
    }
    if (wanted) start();
  }

  /// Logs the detected SIMs once (best-effort; enumeration needs the phone
  /// permission, which may still be pending when the gateway first starts).
  Future<void> _logSims() async {
    try {
      final sims = await sms.getSims();
      if (sims.isEmpty) return;
      final desc = sims
          .map((s) => 'slot ${s.slot}: ${s.carrier.isEmpty ? "SIM" : s.carrier}')
          .join(', ');
      _log0('SIMs detected — $desc');
    } catch (_) {
      // SIM enumeration unsupported or permission not granted; ignore.
    }
  }

  void stop() {
    _running = false;
    api.storage.gatewayEnabled = false;
    _pollTimer?.cancel();
    _pingTimer?.cancel();
    _eventSub?.cancel();
    sms.stopBackgroundService().catchError((_) {});
    // Best-effort: tell the server we've gone quiet so the consoles don't show
    // this phone as online until the heartbeat times out. If it fails (no
    // network — the usual reason the gateway is stopping) the timeout still
    // catches it.
    api.reportOffline().catchError((_) {});
    _log0('Gateway stopped');
    notifyListeners();
  }

  /// The on-disk state, opened on first use. A failure is not remembered, so
  /// the next use tries again.
  Future<GatewayStore> _store() => _opening ??= () async {
        try {
          return await GatewayStore.open(Directory(await sms.dataDir()),
              onProblem: (p) => _log0(p, error: true));
        } catch (_) {
          _opening = null;
          rethrow;
        }
      }();

  /// Who queued requests belong to. A phone signed in elsewhere must not hand
  /// them to its new owner.
  String get _account => '${api.storage.apiBase}|${api.storage.userEmail}';

  /// Merges freshly pulled messages with any parked for a future `schedule_at`,
  /// returning those ready to send now and re-parking the rest.
  ///
  /// The server already withholds scheduled messages until they come due; this
  /// only catches one handed over early by an older server, which will not repeat
  /// it: if the app dies before it comes due the expiry sweeper fails it — which
  /// beats sending at the wrong time.
  List<GatewayMessage> _dueFrom(List<GatewayMessage> pulled) {
    final due = <GatewayMessage>[];
    for (final m in [..._deferred, ...pulled]) {
      if (m.isDue) {
        due.add(m);
      } else if (!_deferred.any((d) => d.id == m.id)) {
        _deferred.add(m);
        _log0('Holding ${m.id} until '
            '${m.scheduleAt!.toString().substring(0, 16)}');
      }
    }
    _deferred.removeWhere((m) => m.isDue);
    return due;
  }

  Future<void> _poll() async {
    if (_polling || !_running) return;
    _polling = true;
    try {
      // Opened before pulling: messages are claimed by the pull, and without
      // it their outcome could not be reported.
      final store = await _store();

      // A failed pull must not strand messages already parked for a schedule, so
      // it is logged here and the loop continues with whatever is in hand.
      var pulled = const <GatewayMessage>[];
      try {
        pulled = await api.pullMessages();
      } catch (e) {
        _log0('Poll error: $e', error: true);
      }

      for (final m in _dueFrom(pulled)) {
        // The server has already handed over the whole batch, so whatever goes
        // wrong with one message must not keep the rest from being sent.
        try {
          // It also repeats those it has not heard about yet.
          if (!await store.handled.begin(m.id)) continue;
          await _send(store, m);
        } catch (e) {
          _log0('${m.id} failed: $e', error: true);
        }
      }
    } catch (e) {
      _log0('Poll error: $e', error: true);
    } finally {
      _polling = false;
    }
  }

  Future<void> _send(GatewayStore store, GatewayMessage m) async {
    // Decrypt recipients + text when the message is end-to-end encrypted.
    // If we can't (no/wrong passphrase), fail the message rather than
    // sending ciphertext over the radio.
    List<String> recipients = m.phoneNumbers;
    String text = m.textMessage;
    if (m.encrypted) {
      try {
        recipients = [for (final p in m.phoneNumbers) await _crypto.decrypt(p)];
        text = await _crypto.decrypt(m.textMessage);
      } catch (e) {
        _log0('Decrypt failed for ${m.id}: $e', error: true);
        await _fail(store, m.id, 'decrypt failed (passphrase?): $e');
        return;
      }
    }

    for (final (i, phone) in recipients.indexed) {
      try {
        if (m.isCall) {
          await sms.placeCall(phone, simSlot: m.simNumber);
          final on = m.simNumber != null ? ' on SIM ${m.simNumber}' : '';
          _log0('Calling $phone$on');
        } else if (m.isData) {
          await sms.sendDataSms(phone, m.dataPayload, m.dataPort ?? 0,
              simSlot: m.simNumber,
              messageId: m.id,
              recipient: i,
              recipients: recipients.length);
          _log0('Sending data SMS to $phone (port ${m.dataPort ?? 0})');
        } else if (m.isMms) {
          await sms.sendMms(phone,
              subject: m.subject,
              text: text,
              attachments: m.attachments.map((a) => a.toJson()).toList(),
              simSlot: m.simNumber,
              messageId: m.id);
          _log0('Sending MMS to $phone (${m.attachments.length} attachment(s))');
        } else {
          await sms.sendSms(phone, text,
              simSlot: m.simNumber,
              messageId: m.id,
              recipient: i,
              recipients: recipients.length);
          _log0('Sending to $phone: "${_short(text)}"');
        }
      } catch (e) {
        _log0('${m.isCall ? "Call" : "Send"} to $phone failed: $e',
            error: true);
        await _fail(store, m.id, e.toString());
        return;
      }
    }
    // Report Sent once handed off. For SMS the native send/delivery
    // PendingIntents then refine this to Delivered (or Failed) via _onStatus;
    // a call has no delivery report, so it stays Sent. The radio may have
    // refused the message already, and then that is the last word.
    if (!store.deliveries.hasFailed(m.id)) {
      await _queue(store, ApiClient.messageReport(m.id, 'Sent'));
    }
  }

  Future<void> _fail(GatewayStore store, String id, String error) async {
    final r = await store.deliveries.fail(id, error);
    await _queue(store, ApiClient.messageReport(id, r.status, error: r.error));
  }

  /// Stores a request for delivery and sets the outbox going. [eventId] is the
  /// native event it was made from, which is done with once that is stored.
  Future<void> _queue(GatewayStore store, OutboxRequest r,
      {String? eventId}) async {
    await store.outbox.enqueue(r,
        account: _account,
        source: eventId,
        onStored: eventId == null ? null : () => store.removeEvent(eventId));
    unawaited(_drain());
  }

  Future<void> _drain() async {
    if (!_running) return;
    try {
      final store = await _store();
      await store.outbox
          .drain(api.send, account: _account, keepGoing: () => _running);
    } catch (e) {
      _log0('Reporting failed: $e', error: true);
    }
  }

  /// Works through the events the native side has recorded. One pass at a time,
  /// so that none is handled twice.
  Future<void> _ingest() async {
    if (!_running) return;
    if (_ingesting) {
      _ingestAgain = true;
      return;
    }
    _ingesting = true;
    try {
      final store = await _store();
      do {
        _ingestAgain = false;
        for (final id in await store.eventIds()) {
          if (!_running) return;
          try {
            await _onEvent(store, id, await store.readEvent(id));
          } on FormatException catch (e) {
            _log0('Discarded an unreadable event: $e', error: true);
            await store.removeEvent(id);
          } on TypeError catch (e) {
            _log0('Discarded an unreadable event: $e', error: true);
            await store.removeEvent(id);
          } catch (e) {
            // It stays on disk, and the next pass tries again.
            _log0('Handling an event failed: $e', error: true);
          }
        }
      } while (_ingestAgain);
    } catch (e) {
      _log0('Reading events failed: $e', error: true);
    } finally {
      _ingesting = false;
    }
  }

  Future<void> _onEvent(
      GatewayStore store, String id, Map<String, dynamic> event) async {
    final request = switch (event['kind']) {
      'incoming' => await _onIncoming(id, IncomingSms.fromMap(event)),
      'status' => await _onStatus(store, SmsStatus.fromMap(event)),
      'call' => _onIncomingCall(id, IncomingCall.fromMap(event)),
      _ => null,
    };
    if (request == null) {
      await store.removeEvent(id);
    } else {
      await _queue(store, request, eventId: id);
    }
  }

  Future<void> _ping() async {
    if (!_running) return;
    await _ensureService();
    try {
      // Report the current SIMs alongside the heartbeat so the server can
      // advertise real slot choices. Only send when we actually have them, so a
      // pending permission doesn't clobber a previously reported list.
      List<Map<String, dynamic>>? sims;
      try {
        final list = await sms.getSims();
        if (list.isNotEmpty) {
          sims = list.map((s) => s.toJson()).toList(growable: false);
        }
      } catch (_) {
        // SIM enumeration unsupported or permission not granted; skip.
      }
      await api.ping(sims: sims);
    } catch (e) {
      _log0('Ping failed: $e', error: true);
    }
  }

  /// Brings the foreground service back if Android stopped it or would not let
  /// it start from the background. Quiet on failure: start() has said so once,
  /// and this is tried every minute until the app is next in front.
  Future<void> _ensureService() async {
    try {
      if (!await sms.isServiceRunning() && _running) {
        await sms.startBackgroundService();
      }
    } catch (_) {
      // Not now, then.
    }
  }

  Future<OutboxRequest?> _onStatus(GatewayStore store, SmsStatus s) async {
    final report = await store.deliveries.apply(s);
    if (report == null) return null;
    final id = s.messageId!;
    if (report.error != null) {
      _log0('$id: ${report.error}', error: true);
    } else {
      _log0('Delivered: $id');
    }
    return ApiClient.messageReport(id, report.status, error: report.error);
  }

  Future<OutboxRequest?> _onIncoming(String eventId, IncomingSms? msg) async {
    if (msg == null) return null;
    final on = msg.simSlot != null ? ' on SIM ${msg.simSlot}' : '';
    final label = msg.type == 'sms' ? '' : ' [${msg.type}]';
    _log0('Received$label from ${msg.from}$on: "${_short(msg.body)}"');
    // Encrypt sender + body when a passphrase is set, so the server only ever
    // stores ciphertext. Data payloads / MMS attachments are left as-is.
    final crypto = _crypto;
    final enc = crypto.enabled && msg.type != 'data';
    final from = enc ? await crypto.encrypt(msg.from) : msg.from;
    final body = enc ? await crypto.encrypt(msg.body) : msg.body;
    return ApiClient.inboxPost(
      eventId,
      from,
      body,
      type: msg.type,
      receivedAt: msg.timestamp,
      simSlot: msg.simSlot,
      encrypted: enc,
      dataPayload: msg.type == 'data' ? msg.dataPayload : null,
      dataPort: msg.type == 'data' ? msg.dataPort : null,
      subject: msg.type == 'mms' ? msg.subject : null,
      attachments: msg.type == 'mms' ? msg.attachments : null,
    );
  }

  OutboxRequest _onIncomingCall(String eventId, IncomingCall call) {
    final on = call.simSlot != null ? ' on SIM ${call.simSlot}' : '';
    _log0('${call.direction == "outgoing" ? "Outgoing" : "Incoming"} call '
        '${call.number}$on — ${call.status}');
    return ApiClient.callReport(
      eventId,
      call.number,
      direction: call.direction,
      status: call.status,
      simSlot: call.simSlot,
      duration: call.duration,
      startedAt: call.timestamp,
    );
  }

  void _log0(String text, {bool error = false}) {
    _log.insert(0, LogEntry(text, error: error));
    if (_log.length > 100) _log.removeLast();
    notifyListeners();
  }

  String _short(String s) => s.length > 40 ? '${s.substring(0, 40)}…' : s;

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}
