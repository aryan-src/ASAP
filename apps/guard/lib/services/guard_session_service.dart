import 'package:asap_core/asap_core.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Abstraction over key-value secure storage so session persistence can be
/// unit-tested cleanly without native MethodChannels.
abstract class GuardKeyValueStore {
  Future<Map<String, String>> readAll();
  Future<void> write({required String key, required String value});
  Future<void> delete({required String key});
}

class SecureStorageGuardStore implements GuardKeyValueStore {
  final FlutterSecureStorage storage;

  const SecureStorageGuardStore({
    this.storage = const FlutterSecureStorage(),
  });

  @override
  Future<Map<String, String>> readAll() => storage.readAll();

  @override
  Future<void> write({required String key, required String value}) =>
      storage.write(key: key, value: value);

  @override
  Future<void> delete({required String key}) => storage.delete(key: key);
}

/// Persists the authenticated guard's JWT, identity, and campus metadata in
/// `flutter_secure_storage`. Rejects `student` and `admin` roles strictly.
class GuardSessionService {
  static const String _keyAccessToken = 'asap_guard_access_token';
  static const String _keyUserId = 'asap_guard_user_id';
  static const String _keyRole = 'asap_guard_role';
  static const String _keyCampusId = 'asap_guard_campus_id';
  static const String _keyCampusName = 'asap_guard_campus_name';
  static const String _keyBaseUrl = 'asap_guard_api_base_url';

  final GuardKeyValueStore _store;

  String? _accessToken;
  String? _userId;
  String? _role;
  String? _campusId;
  String? _campusName;
  String? _savedBaseUrl;
  bool _loaded = false;

  GuardSessionService({GuardKeyValueStore? store})
      : _store = store ?? const SecureStorageGuardStore();

  String? get accessToken => _accessToken;
  String? get userId => _userId;
  String? get role => _role;
  String? get campusId => _campusId;
  String? get campusName => _campusName;
  bool get isLoaded => _loaded;

  String get baseUrl {
    final candidate = _savedBaseUrl?.trim() ?? '';
    return candidate.isNotEmpty ? candidate : ApiService.defaultBaseUrl;
  }

  bool get isAuthenticated =>
      (_accessToken?.isNotEmpty ?? false) &&
      (_userId?.isNotEmpty ?? false) &&
      _role == 'guard';

  static void validateGuardRole(String? role) {
    if (role == 'guard') return;
    if (role == 'student') {
      throw const ApiHttpException(
        403,
        'Student accounts cannot sign in to ASAP Guard.',
      );
    }
    throw const ApiHttpException(
      403,
      'Admin accounts belong on the Campus Security Web Console. '
      'Sign in with a guard account.',
    );
  }

  Future<void> load() async {
    try {
      final values = await _store.readAll();
      _accessToken = _nonEmptyOrNull(values[_keyAccessToken]);
      _userId = _nonEmptyOrNull(values[_keyUserId]);
      _role = _nonEmptyOrNull(values[_keyRole]);
      _campusId = _nonEmptyOrNull(values[_keyCampusId]);
      _campusName = _nonEmptyOrNull(values[_keyCampusName]);
      _savedBaseUrl = _nonEmptyOrNull(values[_keyBaseUrl]);

      if (_role != null && _role != 'guard') {
        await clearSession();
      }
    } catch (_) {
      _accessToken = null;
      _userId = null;
      _role = null;
      _campusId = null;
      _campusName = null;
    } finally {
      _loaded = true;
    }
  }

  Future<void> saveSession(AuthSession session, {String? baseUrl}) async {
    validateGuardRole(session.role);

    _accessToken = session.accessToken;
    _userId = session.userId;
    _role = session.role;
    _campusId = _nonEmptyOrNull(session.campusId);
    _campusName = _nonEmptyOrNull(session.campusName);

    if (baseUrl != null) {
      final normalized = ApiService.normalizeBaseUrl(baseUrl);
      if (normalized.isNotEmpty) {
        _savedBaseUrl = normalized;
        await _store.write(key: _keyBaseUrl, value: normalized);
      }
    }

    await _store.write(key: _keyAccessToken, value: session.accessToken);
    await _store.write(key: _keyUserId, value: session.userId);
    await _store.write(key: _keyRole, value: session.role);
    if (_campusId != null) {
      await _store.write(key: _keyCampusId, value: _campusId!);
    } else {
      await _store.delete(key: _keyCampusId);
    }
    if (_campusName != null) {
      await _store.write(key: _keyCampusName, value: _campusName!);
    } else {
      await _store.delete(key: _keyCampusName);
    }
    _loaded = true;
  }

  Future<void> saveCampusConfig(CampusConfig config) async {
    _campusId = config.campusId;
    _campusName = config.name;
    await _store.write(key: _keyCampusId, value: config.campusId);
    await _store.write(key: _keyCampusName, value: config.name);
  }

  Future<void> saveBaseUrl(String rawUrl) async {
    final normalized = ApiService.normalizeBaseUrl(rawUrl);
    if (normalized.isEmpty) return;
    _savedBaseUrl = normalized;
    await _store.write(key: _keyBaseUrl, value: normalized);
  }

  /// Synchronously clears in-memory session credentials so UI & guards react
  /// instantaneously on 401 expiry before async storage deletion completes.
  void clearInMemory() {
    _accessToken = null;
    _userId = null;
    _role = null;
    _campusId = null;
    _campusName = null;
  }

  /// Clears stored JWT and guard session metadata (on logout or 401 expiry).
  Future<void> clearSession() async {
    clearInMemory();
    await _store.delete(key: _keyAccessToken);
    await _store.delete(key: _keyUserId);
    await _store.delete(key: _keyRole);
    await _store.delete(key: _keyCampusId);
    await _store.delete(key: _keyCampusName);
  }

  static String? _nonEmptyOrNull(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }
}
