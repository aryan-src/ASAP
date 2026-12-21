import 'dart:convert';

import 'package:asap_core/asap_core.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Persists background covert duress credentials for a single logged-out
/// student so multiple students on the same device retain isolated slots.
class CovertDuressSession {
  final String userId;
  final String incidentId;
  final String baseUrl;
  final String? accessToken;

  const CovertDuressSession({
    required this.userId,
    required this.incidentId,
    required this.baseUrl,
    this.accessToken,
  });

  CovertDuressSession copyWith({
    String? incidentId,
    String? baseUrl,
    String? accessToken,
  }) {
    return CovertDuressSession(
      userId: userId,
      incidentId: incidentId ?? this.incidentId,
      baseUrl: baseUrl ?? this.baseUrl,
      accessToken: accessToken ?? this.accessToken,
    );
  }

  Map<String, dynamic> toJson() => {
        'user_id': userId,
        'incident_id': incidentId,
        'base_url': baseUrl,
        if (accessToken != null && accessToken!.isNotEmpty)
          'access_token': accessToken,
      };

  factory CovertDuressSession.fromJson(Map<String, dynamic> json) {
    final rawToken = (json['access_token'] ?? '').toString().trim();
    return CovertDuressSession(
      userId: (json['user_id'] ?? '').toString().trim(),
      incidentId: (json['incident_id'] ?? '').toString().trim(),
      baseUrl: (json['base_url'] ?? '').toString().trim(),
      accessToken: rawToken.isEmpty ? null : rawToken,
    );
  }
}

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
  static const String _keyCovertAccessToken = 'asap_covert_access_token';
  static const String _keyCovertUserId = 'asap_covert_user_id';
  static const String _keyCovertIncidentId = 'asap_covert_incident_id';
  static const String _keyCovertBaseUrl = 'asap_covert_base_url';
  static const String _covertSessionPrefix = 'asap_covert_session_';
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
  final Map<String, CovertDuressSession> _covertSessions = {};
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
  List<CovertDuressSession> get covertSessions =>
      List<CovertDuressSession>.unmodifiable(_covertSessions.values);
  CovertDuressSession? getCovertSessionForUser(String? userId) {
    final uid = _nonEmptyOrNull(userId);
    if (uid == null) return null;
    return _covertSessions[uid];
  }
  bool hasCovertSessionForUser(String? userId) =>
      getCovertSessionForUser(userId) != null;
  String? get covertAccessToken =>
      _covertSessions.isEmpty ? null : _covertSessions.values.first.accessToken;
  String? get covertUserId =>
      _covertSessions.isEmpty ? null : _covertSessions.values.first.userId;
  String? get covertIncidentId =>
      _covertSessions.isEmpty ? null : _covertSessions.values.first.incidentId;
  String? get covertBaseUrl =>
      _covertSessions.isEmpty ? null : _covertSessions.values.first.baseUrl;
  bool get hasCovertSession => _covertSessions.isNotEmpty;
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

      _covertSessions.clear();
      _offlinePinBundles.clear();
      _offlinePinFailures.clear();
      values.forEach((key, value) {
        if (key.startsWith(_covertSessionPrefix)) {
          final uid = _nonEmptyOrNull(key.substring(_covertSessionPrefix.length));
          final cleaned = _nonEmptyOrNull(value);
          if (uid != null && cleaned != null) {
            try {
              final decoded = jsonDecode(cleaned);
              if (decoded is Map<String, dynamic>) {
                final parsed = CovertDuressSession.fromJson(decoded);
                if (parsed.userId.isNotEmpty && parsed.incidentId.isNotEmpty) {
                  _covertSessions[parsed.userId] = parsed;
                }
              }
            } catch (_) {}
          }
        } else if (key.startsWith(_offlinePinBundlePrefix)) {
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

      final legacyCovertUid = _nonEmptyOrNull(values[_keyCovertUserId]);
      final legacyCovertIncident = _nonEmptyOrNull(values[_keyCovertIncidentId]);
      if (legacyCovertUid != null &&
          legacyCovertIncident != null &&
          !_covertSessions.containsKey(legacyCovertUid)) {
        _covertSessions[legacyCovertUid] = CovertDuressSession(
          userId: legacyCovertUid,
          incidentId: legacyCovertIncident,
          baseUrl: _nonEmptyOrNull(values[_keyCovertBaseUrl]) ?? baseUrl,
          accessToken: _nonEmptyOrNull(values[_keyCovertAccessToken]),
        );
      }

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
  /// preserving [lastKnownUserId], cached campus info, covert duress credentials,
  /// offline PIN bundles, and any queued SQLite SOS rows.
  Future<void> clearActiveToken() async {
    _accessToken = null;
    _userId = null;
    _role = null;
    await _storage.delete(key: _keyAccessToken);
    await _storage.delete(key: _keyUserId);
    await _storage.delete(key: _keyRole);
  }

  /// Persists covert duress credentials per [userId] across decoy logouts or
  /// app restarts so multiple students keep isolated tokens/state until their
  /// respective explicit close signals arrive.
  Future<void> saveCovertDuressSession({
    required String userId,
    required String incidentId,
    required String baseUrl,
    String? accessToken,
  }) async {
    final cleanedUid = _nonEmptyOrNull(userId);
    final cleanedIncident = _nonEmptyOrNull(incidentId);
    if (cleanedUid == null || cleanedIncident == null) return;
    final normalizedBase = ApiService.normalizeBaseUrl(baseUrl);
    final effectiveBase = normalizedBase.isNotEmpty ? normalizedBase : this.baseUrl;
    final cleanedToken = _nonEmptyOrNull(accessToken);

    final entry = CovertDuressSession(
      userId: cleanedUid,
      incidentId: cleanedIncident,
      baseUrl: effectiveBase,
      accessToken: cleanedToken,
    );
    _covertSessions[cleanedUid] = entry;
    await _storage.write(
      key: '$_covertSessionPrefix$cleanedUid',
      value: jsonEncode(entry.toJson()),
    );
    // Clear legacy single-slot keys once written under per-user key.
    await _storage.delete(key: _keyCovertAccessToken);
    await _storage.delete(key: _keyCovertUserId);
    await _storage.delete(key: _keyCovertIncidentId);
    await _storage.delete(key: _keyCovertBaseUrl);
  }

  Future<void> updateCovertIncidentId(
    String incidentId, {
    String? userId,
  }) async {
    final cleaned = _nonEmptyOrNull(incidentId);
    if (cleaned == null) return;
    final targetUid = _nonEmptyOrNull(userId) ?? covertUserId;
    if (targetUid == null) return;
    final existing = _covertSessions[targetUid];
    if (existing == null) return;
    final updated = existing.copyWith(incidentId: cleaned);
    _covertSessions[targetUid] = updated;
    await _storage.write(
      key: '$_covertSessionPrefix$targetUid',
      value: jsonEncode(updated.toJson()),
    );
  }

  Future<void> clearCovertDuressSession({
    String? userId,
    bool clearOfflinePinDataIfLoggedOut = true,
  }) async {
    final targetUid = _nonEmptyOrNull(userId);
    if (targetUid != null) {
      _covertSessions.remove(targetUid);
      await _storage.delete(key: '$_covertSessionPrefix$targetUid');
      if (_covertSessions.isEmpty) {
        await _storage.delete(key: _keyCovertAccessToken);
        await _storage.delete(key: _keyCovertUserId);
        await _storage.delete(key: _keyCovertIncidentId);
        await _storage.delete(key: _keyCovertBaseUrl);
      }
      if (clearOfflinePinDataIfLoggedOut && targetUid != _userId) {
        await clearOfflinePinDataForUser(targetUid);
      }
      return;
    }

    final formerUids = _covertSessions.keys.toList();
    _covertSessions.clear();
    for (final uid in formerUids) {
      await _storage.delete(key: '$_covertSessionPrefix$uid');
    }
    await _storage.delete(key: _keyCovertAccessToken);
    await _storage.delete(key: _keyCovertUserId);
    await _storage.delete(key: _keyCovertIncidentId);
    await _storage.delete(key: _keyCovertBaseUrl);
    if (clearOfflinePinDataIfLoggedOut) {
      for (final uid in formerUids) {
        if (uid != _userId) {
          await clearOfflinePinDataForUser(uid);
        }
      }
    }
  }

  Future<void> clearOfflinePinDataForUser(String userId) async {
    final uid = _nonEmptyOrNull(userId);
    if (uid == null) return;
    _offlinePinBundles.remove(uid);
    _offlinePinFailures.remove(uid);
    await _storage.delete(key: '$_offlinePinBundlePrefix$uid');
    await _storage.delete(key: '$_offlinePinLockPrefix$uid');
  }

  /// Clears saved user session on explicit logout while keeping baseUrl and
  /// optionally keeping offline PIN data when a covert duress session remains alive.
  Future<void> clearSavedSession({
    bool preserveOfflinePinBundleForCovertUser = false,
  }) async {
    final previousUid = _userId ?? _lastKnownUserId;
    _accessToken = null;
    _userId = null;
    _role = null;
    _campusId = null;
    _campusName = null;
    _campusRadiusM = null;
    _lastKnownUserId = null;

    await _storage.delete(key: _keyAccessToken);
    await _storage.delete(key: _keyUserId);
    await _storage.delete(key: _keyRole);
    await _storage.delete(key: _keyCampusId);
    await _storage.delete(key: _keyCampusName);
    await _storage.delete(key: _keyCampusRadiusM);
    await _storage.delete(key: _keyLastKnownUserId);

    if (previousUid != null) {
      final keepForCovert =
          preserveOfflinePinBundleForCovertUser &&
          _covertSessions.containsKey(previousUid);
      if (!keepForCovert) {
        await clearOfflinePinDataForUser(previousUid);
      }
    }
  }

  static String? _nonEmptyOrNull(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }
}
