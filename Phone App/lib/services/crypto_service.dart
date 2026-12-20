import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'storage.dart';

/// End-to-end encryption matching the Web App's `crypto.js` and the Phone
/// Agent's `crypto_service.dart`.
///
/// A shared passphrase (entered by the user, stored only on-device) derives an
/// AES-256-GCM key via PBKDF2-HMAC-SHA256. Outbound text and recipient numbers
/// are encrypted before they leave the phone; inbound items are decrypted for
/// display. The API Server and PocketBase only ever hold ciphertext.
///
/// Wire format of an encrypted value:  "gsmenc:v1:" + base64( salt || iv || ct )
///   salt = 16 bytes (PBKDF2)
///   iv   = 12 bytes (AES-GCM nonce)
///   ct   = AES-GCM ciphertext with the 16-byte tag appended
///
/// Deliberately *not* encrypted, matching the other two surfaces: the MMS
/// subject, data-SMS payloads and MMS attachments. Don't add encryption on one
/// end without the other.
///
/// Every value has its own salt, so every value costs a key derivation — on the
/// order of a second each in Dart. That work runs in background isolates, a few
/// at a time, and what has been opened once is remembered.
class CryptoService {
  static const _prefix = 'gsmenc:v1:';
  static const _iterations = 150000;

  /// The marker shown in place of text the passphrase can't open, so a viewer
  /// never displays a raw ciphertext blob.
  static const unreadable = '🔒 encrypted (wrong or missing passphrase)';

  /// Stands in for a value that is still being opened.
  static const opening = '🔒 decrypting…';

  /// Reads the passphrase from [Storage] on every call rather than caching it,
  /// so changing it in Settings takes effect on the next screen refresh.
  final Storage storage;
  CryptoService(this.storage);

  String get passphrase => storage.encPassphrase;
  bool get enabled => passphrase.isNotEmpty;

  static bool isEncrypted(Object? value) =>
      value is String && value.startsWith(_prefix);

  /// What to show for [value] until it has been opened.
  static String preview(Object? value) =>
      isEncrypted(value) ? opening : (value ?? '').toString();

  // Without the pauses the pure-Dart version takes by default, which are there
  // to keep an event loop going; an isolate has none to keep.
  static final _pbkdf2 = DartPbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: _iterations,
    bits: 256,
    pausePeriod: Duration.zero,
  );
  static final _aes = AesGcm.with256bits();

  static Future<SecretKey> _deriveKey(String pass, List<int> salt) =>
      _pbkdf2.deriveKey(
        secretKey: SecretKey(utf8.encode(pass)),
        nonce: salt,
      );

  /// Encrypts [plain] with the current passphrase. Empty strings and the
  /// no-passphrase case pass through unchanged.
  Future<String> encrypt(String plain) async {
    final pass = passphrase;
    if (pass.isEmpty || plain.isEmpty) return plain;
    return _inBackground(_seal, pass, plain);
  }

  static Future<String> _seal(String pass, String plain) async {
    final salt = _randomBytes(16);
    final iv = _randomBytes(12);
    final key = await _deriveKey(pass, salt);
    final box =
        await _aes.encrypt(utf8.encode(plain), secretKey: key, nonce: iv);
    // AES-GCM appends the 16-byte tag after the ciphertext in the wire format.
    final packed =
        Uint8List.fromList([...salt, ...iv, ...box.cipherText, ...box.mac.bytes]);
    return _prefix + base64.encode(packed);
  }

  /// Encrypts each element of a list (e.g. recipient phone numbers).
  Future<List<String>> encryptList(List<String> list) =>
      Future.wait(list.map(encrypt));

  /// Decrypts a value produced by [encrypt] (or by the Web App / Phone Agent).
  /// Non-encrypted values pass through unchanged; a wrong or missing passphrase
  /// throws.
  Future<String> decrypt(String value) async {
    if (!isEncrypted(value)) return value;
    final pass = passphrase;
    if (pass.isEmpty) {
      throw StateError('encrypted; set the passphrase in Settings');
    }
    final key = (pass, value);
    if (_opened.length >= _maxOpened) _opened.clear();
    try {
      // A failure is remembered too: the wrong passphrase stays wrong, and is
      // as slow to find out about as the right one.
      return await (_opened[key] ??= _inBackground(_open, pass, value));
    } on IsolateSpawnException {
      _opened.remove(key); // says nothing about the value
      rethrow;
    }
  }

  /// Values opened so far, by passphrase and ciphertext. Bounded only so that a
  /// session left running for weeks doesn't hold every message it ever showed.
  final _opened = <(String, String), Future<String>>{};
  static const _maxOpened = 1000;

  static Future<String> _open(String pass, String value) async {
    final packed = base64.decode(value.substring(_prefix.length));
    final salt = packed.sublist(0, 16);
    final iv = packed.sublist(16, 28);
    final rest = packed.sublist(28);
    final cipherText = rest.sublist(0, rest.length - 16);
    final mac = Mac(rest.sublist(rest.length - 16));
    final key = await _deriveKey(pass, salt);
    final clear = await _aes.decrypt(
      SecretBox(cipherText, nonce: iv, mac: mac),
      secretKey: key,
    );
    return utf8.decode(clear);
  }

  /// Best-effort decrypt for display: returns [unreadable] instead of throwing,
  /// so one bad item can't blank out a whole list.
  Future<String> tryDecrypt(Object? value) async {
    if (value == null) return '';
    if (!isEncrypted(value)) return value.toString();
    try {
      return await decrypt(value as String);
    } catch (_) {
      return unreadable;
    }
  }

  /// [tryDecrypt] over a list of values (e.g. a message's recipients).
  Future<List<String>> tryDecryptList(Iterable<Object?> values) =>
      Future.wait(values.map(tryDecrypt));

  /// How many derivations run at once. Leaves a core for the UI.
  static final _parallel = (Platform.numberOfProcessors - 1).clamp(2, 4);

  /// Runs [open] over [rows] in order, a few at a time, until [stopped]: a list
  /// nobody is looking at any more shouldn't keep the phone busy.
  static Future<void> openEach<T>(
    Iterable<T> rows,
    Future<void> Function(T row) open, {
    required bool Function() stopped,
  }) async {
    final next = rows.iterator;
    Future<void> worker() async {
      while (!stopped() && next.moveNext()) {
        await open(next.current);
      }
    }

    await Future.wait([for (var i = 0; i < _parallel; i++) worker()]);
  }

  static int _running = 0;
  static final _waiting = Queue<Completer<void>>();

  static Future<String> _inBackground(
    Future<String> Function(String pass, String value) work,
    String pass,
    String value,
  ) async {
    if (_running >= _parallel) {
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future; // whoever finishes hands its place over
    } else {
      _running++;
    }
    try {
      return await Isolate.run(() => work(pass, value));
    } finally {
      if (_waiting.isEmpty) {
        _running--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }

  static Uint8List _randomBytes(int n) =>
      Uint8List.fromList(SecretKeyData.random(length: n).bytes);
}
