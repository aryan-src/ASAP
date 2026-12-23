import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:asap_core/asap_core.dart';
import 'package:crypto/crypto.dart';

class OfflinePinCheckResult {
  final String action; // 'STOP_ALL' | 'FAKE_CANCEL_CONTINUE_SILENTLY'
  final OfflineCancelProof proof;

  const OfflinePinCheckResult({
    required this.action,
    required this.proof,
  });

  bool get isStopAll => action == 'STOP_ALL';
  bool get isDuressStealth => action == 'FAKE_CANCEL_CONTINUE_SILENTLY';
}

/// Verifies student PINs purely offline against a salted PBKDF2-HMAC-SHA256
/// verifier bundle and mints incident-bound HMAC proofs without ever storing
/// plaintext PINs on disk.
class OfflinePinService {
  static final Random _secureRandom = Random.secure();

  /// Computes RFC 2898 PBKDF2-HMAC-SHA256 matching Python `hashlib.pbkdf2_hmac('sha256', ...)`.
  static Uint8List pbkdf2HmacSha256({
    required List<int> password,
    required List<int> salt,
    required int iterations,
    int keyLength = 64,
  }) {
    final hmac = Hmac(sha256, password);
    const hashLen = 32;
    final numBlocks = (keyLength + hashLen - 1) ~/ hashLen;
    final output = BytesBuilder(copy: false);

    for (int blockIndex = 1; blockIndex <= numBlocks; blockIndex++) {
      final blockSalt = Uint8List(salt.length + 4);
      blockSalt.setRange(0, salt.length, salt);
      blockSalt[salt.length] = (blockIndex >> 24) & 0xff;
      blockSalt[salt.length + 1] = (blockIndex >> 16) & 0xff;
      blockSalt[salt.length + 2] = (blockIndex >> 8) & 0xff;
      blockSalt[salt.length + 3] = blockIndex & 0xff;

      var u = Uint8List.fromList(hmac.convert(blockSalt).bytes);
      final t = Uint8List.fromList(u);

      for (int i = 1; i < iterations; i++) {
        u = Uint8List.fromList(hmac.convert(u).bytes);
        for (int j = 0; j < hashLen; j++) {
          t[j] ^= u[j];
        }
      }
      output.add(t);
    }

    final bytes = output.takeBytes();
    return Uint8List.sublistView(bytes, 0, keyLength);
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    int diff = 0;
    for (int i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static Uint8List _hexToBytes(String hex) {
    final clean = hex.trim();
    if (clean.length.isOdd) {
      throw const FormatException('Invalid hex length');
    }
    final result = Uint8List(clean.length ~/ 2);
    for (int i = 0; i < result.length; i++) {
      result[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return result;
  }

  static String _bytesToHex(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static Uint8List? _matchSlotAndUnwrapCap({
    required Map<String, dynamic>? slot,
    required List<int> pinBytes,
    required int iterations,
  }) {
    if (slot == null) return null;
    final saltHex = slot['salt']?.toString();
    final verifierHex = slot['verifier']?.toString();
    final wrappedHex = slot['wrapped_cap']?.toString();
    if (saltHex == null || verifierHex == null || wrappedHex == null) {
      return null;
    }

    final salt = _hexToBytes(saltHex);
    final expectedVerifier = _hexToBytes(verifierHex);
    final wrappedCap = _hexToBytes(wrappedHex);
    if (expectedVerifier.length != 32 || wrappedCap.length != 32) {
      return null;
    }

    final derived = pbkdf2HmacSha256(
      password: pinBytes,
      salt: salt,
      iterations: iterations,
      keyLength: 64,
    );
    final verifier = Uint8List.sublistView(derived, 0, 32);
    final wrapKey = Uint8List.sublistView(derived, 32, 64);

    if (!_constantTimeEquals(verifier, expectedVerifier)) {
      return null;
    }
    final cap = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      cap[i] = wrappedCap[i] ^ wrapKey[i];
    }
    return cap;
  }

  /// Evaluates [candidatePin] against both `real` and `duress` verifier slots
  /// without short-circuiting early. On match, unwraps the ephemeral capability
  /// key only long enough to sign an [OfflineCancelProof] scoped to [targetId].
  static OfflinePinCheckResult? verifyPinAndCreateProof({
    required String userId,
    required String targetId,
    required String candidatePin,
    required String bundleJson,
    DateTime? nowUtc,
  }) {
    try {
      final decoded = jsonDecode(bundleJson);
      if (decoded is! Map<String, dynamic>) return null;
      final iterRaw = (decoded['iter'] as num?)?.toInt() ?? 10000;
      final iterations = iterRaw.clamp(1, 500000);
      final pinBytes = utf8.encode(candidatePin);

      final realSlot = decoded['real'] as Map<String, dynamic>?;
      final duressSlot = decoded['duress'] as Map<String, dynamic>?;

      final realCap = _matchSlotAndUnwrapCap(
        slot: realSlot,
        pinBytes: pinBytes,
        iterations: iterations,
      );
      final duressCap = _matchSlotAndUnwrapCap(
        slot: duressSlot,
        pinBytes: pinBytes,
        iterations: iterations,
      );

      final Uint8List? matchedCap = realCap ?? duressCap;
      if (matchedCap == null) return null;

      final action =
          realCap != null ? 'STOP_ALL' : 'FAKE_CANCEL_CONTINUE_SILENTLY';
      final randomBytes = List<int>.generate(16, (_) => _secureRandom.nextInt(256));
      final nonce = _bytesToHex(randomBytes);
      final issuedAt = (nowUtc ?? DateTime.now().toUtc()).toIso8601String();
      final msg = utf8.encode('$userId|$targetId|$action|$nonce|$issuedAt');
      final signature = Hmac(sha256, matchedCap).convert(msg).toString();

      return OfflinePinCheckResult(
        action: action,
        proof: OfflineCancelProof(
          targetId: targetId,
          action: action,
          nonce: nonce,
          issuedAt: issuedAt,
          signature: signature,
        ),
      );
    } catch (_) {
      return null;
    }
  }
}
