import 'dart:convert';

import 'package:asap_core/asap_core.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Persists the student's JWT and campus metadata in hardware-backed / encrypted
/// storage (`flutter_secure_storage`), keeping [lastKnownUserId] and the salted
/// offline PIN verifier bundle across token expiries so queued offline SOS/cancel
/// flows stay attributable without ever storing plaintext PINs.
class AuthSessionService {
  static const String _keyAccessToken = 'asap_access_token';
  static const String _keyUserId = 'asap_user_id';
  static const String _keyRole = 'asap_role';
  static const String _keyCampusId = 'asap_campus_id';
  static const String _keyCampusName = 'asap_campus_name';
  static const String _keyCampusRadiusM = 'asap_campus_radius_m';
  static const String _keyLastKnownUserId = 'asap_last_known_user_id';
  static const String _keyBaseUrl = 'asap_api_base_url';
  static const String _offlinePinBundlePrefix = 'asap_offline_pin_bundle_';
  static const String _offlinePinLockPrefix = 'asap_offline_pin_lock_';
  static const int _maxOfflinePinAttempts = 5;
  static const int _offlinePinLockWindowSeconds = 600;

  final FlutterSecureStorage _storage;

  String? _accessToken;
  String? _userId;
  String? _role;
  String? _campusId;
  String? _campusName;
  double? _campusRadiusM;
  String? _lastKnownUserId;
  String? _savedBaseUrl;
  final Map<String, String> _offlinePinBundles = {};
  final Map<String, List<int>> _offlinePinFailures = {};
  bool _loaded = false;

  AuthSessionService({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  String? get accessToken => _accessToken;
  String? get userId => _userId;
  String? get role => _role;
  String? get campusId => _campusId;
  String? get campusName => _campusName;
  double? get campusRadiusM => _campusRadiusM;
  String? get lastKnownUserId => _lastKnownUserId;
  bool get isLoaded => _loaded;

  String get baseUrl {
    final candidate = _savedBaseUrl?.trim() ?? '';
    return candidate.isNotEmpty ? candidate : ApiService.defaultBaseUrl;
  }

  bool get isAuthenticated =>
      (_accessToken?.isNotEmpty ?? false) &&
      (_userId?.isNotEmpty ?? false) &&
      _role == 'student';

  Future<void> load() async {
    try {
      final values = await _storage.readAll();
      _accessToken = _nonEmptyOrNull(values[_keyAccessToken]);
      _userId = _nonEmptyOrNull(values[_keyUserId]);
      _role = _nonEmptyOrNull(values[_keyRole]);
      _campusId = _nonEmptyOrNull(values[_keyCampusId]);
      _campusName = _nonEmptyOrNull(values[_keyCampusName]);
      final rawRadius = _nonEmptyOrNull(values[_keyCampusRadiusM]);
      _campusRadiusM = rawRadius != null ? double.tryParse(rawRadius) : null;
      _lastKnownUserId = _nonEmptyOrNull(values[_keyLastKnownUserId]);
      _savedBaseUrl = _nonEmptyOrNull(values[_keyBaseUrl]);

      _offlinePinBundles.clear();
      _offlinePinFailures.clear();
      values.forEach((key, value) {
        if (key.startsWith(_offlinePinBundlePrefix)) {
          final uid = key.substring(_offlinePinBundlePrefix.length);
          final cleaned = _nonEmptyOrNull(value);
          if (uid.isNotEmpty && cleaned != null) {
            _offlinePinBundles[uid] = cleaned;
          }
        } else if (key.startsWith(_offlinePinLockPrefix)) {
          final uid = key.substring(_offlinePinLockPrefix.length);
          if (uid.isNotEmpty) {
            try {
              final decoded = jsonDecode(value);
              if (decoded is List) {
                _offlinePinFailures[uid] =
                    decoded.map((e) => (e as num).toInt()).toList();
              }
            } catch (_) {}
          }
        }
      });

      // Reject stale non-student sessions loaded from prior builds cleanly.
      if (_role != null && _role != 'student') {
        await clearActiveToken();
      }
    } catch (_) {
      _accessToken = null;
      _userId = null;
      _role = null;
    } finally {
      _loaded = true;
    }
  }

  Future<void> saveSession(AuthSession session, {String? baseUrl}) async {
    if (session.role != 'student') {
      throw const ApiHttpException(
        403,
        'Only student accounts can sign in to ASAP Student.',
      );
    }

    _accessToken = session.accessToken;
    _userId = session.userId;
    _role = session.role;
    _lastKnownUserId = session.userId;
    if (session.campusId != null && session.campusId!.isNotEmpty) {
      _campusId = session.campusId;
    }
    if (session.campusName != null && session.campusName!.isNotEmpty) {
      _campusName = session.campusName;
    }
    if (baseUrl != null) {
      final normalized = ApiService.normalizeBaseUrl(baseUrl);
      if (normalized.isNotEmpty) {
        _savedBaseUrl = normalized;
        await _storage.write(key: _keyBaseUrl, value: normalized);
      }
    }

    await _storage.write(key: _keyAccessToken, value: session.accessToken);
    await _storage.write(key: _keyUserId, value: session.userId);
    await _storage.write(key: _keyRole, value: session.role);
    await _storage.write(key: _keyLastKnownUserId, value: session.userId);

    if (_campusId != null) {
      await _storage.write(key: _keyCampusId, value: _campusId!);
    }
    if (_campusName != null) {
      await _storage.write(key: _keyCampusName, value: _campusName!);
    }
    final offlineBundle = _nonEmptyOrNull(session.offlinePinBundle);
    if (offlineBundle != null) {
      await saveOfflinePinBundle(session.userId, offlineBundle);
    }
    _loaded = true;
  }

  String? getOfflinePinBundle(String? userId) {
    final uid = _nonEmptyOrNull(userId) ?? _nonEmptyOrNull(_userId) ?? _lastKnownUserId;
    if (uid == null) return null;
    return _offlinePinBundles[uid];
  }

  Future<void> saveOfflinePinBundle(String userId, String bundleJson) async {
    final uid = _nonEmptyOrNull(userId);
    final cleaned = _nonEmptyOrNull(bundleJson);
    if (uid == null || cleaned == null) return;
    _offlinePinBundles[uid] = cleaned;
    await _storage.write(
      key: '$_offlinePinBundlePrefix$uid',
      value: cleaned,
    );
  }

  bool isOfflinePinLockedOut(String userId, {DateTime? nowUtc}) {
    final uid = _nonEmptyOrNull(userId);
    if (uid == null) return false;
    final cutoff = ((nowUtc ?? DateTime.now().toUtc()).millisecondsSinceEpoch ~/
            1000) -
        _offlinePinLockWindowSeconds;
    final recent = (_offlinePinFailures[uid] ?? const <int>[])
        .where((ts) => ts >= cutoff)
        .toList();
    _offlinePinFailures[uid] = recent;
    return recent.length >= _maxOfflinePinAttempts;
  }

  Future<bool> recordOfflinePinFailure(String userId, {DateTime? nowUtc}) async {
    final uid = _nonEmptyOrNull(userId);
    if (uid == null) return false;
    final nowSec =
        (nowUtc ?? DateTime.now().toUtc()).millisecondsSinceEpoch ~/ 1000;
    final cutoff = nowSec - _offlinePinLockWindowSeconds;
    final updated = (_offlinePinFailures[uid] ?? const <int>[])
        .where((ts) => ts >= cutoff)
        .toList()
      ..add(nowSec);
    _offlinePinFailures[uid] = updated;
    await _storage.write(
      key: '$_offlinePinLockPrefix$uid',
      value: jsonEncode(updated),
    );
    return updated.length >= _maxOfflinePinAttempts;
  }

  Future<void> resetOfflinePinFailures(String userId) async {
    final uid = _nonEmptyOrNull(userId);
    if (uid == null) return;
    _offlinePinFailures.remove(uid);
    await _storage.delete(key: '$_offlinePinLockPrefix$uid');
  }

  Future<void> saveCampusConfig(CampusConfig config) async {
    _campusId = config.campusId;
    _campusName = config.name;
    _campusRadiusM = config.radiusM;
    await _storage.write(key: _keyCampusId, value: config.campusId);
    await _storage.write(key: _keyCampusName, value: config.name);
    await _storage.write(
      key: _keyCampusRadiusM,
      value: config.radiusM.toString(),
    );
  }

  Future<void> saveBaseUrl(String rawUrl) async {
    final normalized = ApiService.normalizeBaseUrl(rawUrl);
    if (normalized.isEmpty) return;
    _savedBaseUrl = normalized;
    await _storage.write(key: _keyBaseUrl, value: normalized);
  }

  /// Clears only the active Bearer JWT (`access_token`, `user_id`, `role`), while
  /// preserving [lastKnownUserId], cached campus info, and any queued SQLite SOS rows.
  Future<void> clearActiveToken() async {
    _accessToken = null;
    _userId = null;
    _role = null;
    await _storage.delete(key: _keyAccessToken);
    await _storage.delete(key: _keyUserId);
    await _storage.delete(key: _keyRole);
  }

  static String? _nonEmptyOrNull(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }
}
