import 'dart:convert';
import 'package:asap_core/models.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

class ApiHttpException implements Exception {
  final int statusCode;
  final String message;

  const ApiHttpException(this.statusCode, this.message);

  @override
  String toString() => message;
}

class ApiUnauthorizedException extends ApiHttpException {
  const ApiUnauthorizedException([String message = 'Session expired (401)'])
      : super(401, message);
}

class ConflictException extends ApiHttpException {
  final String? conflictReason;
  final String? acknowledgedBy;
  final String? lifecycleState;
  final String? resolvedOutcome;
  final String? resolvedBy;

  const ConflictException(
    String message, {
    this.conflictReason,
    this.acknowledgedBy,
    this.lifecycleState,
    this.resolvedOutcome,
    this.resolvedBy,
  }) : super(409, message);

  bool get isStudentCancelled =>
      conflictReason == 'student_cancelled' ||
      resolvedOutcome == 'student_cancelled';

  bool get isTakenByOtherGuard =>
      conflictReason == 'already_acknowledged' &&
      acknowledgedBy != null &&
      acknowledgedBy!.isNotEmpty;

  String toGuardFriendlyMessage() {
    if (isStudentCancelled) {
      return 'Cancelled by student';
    }
    if (isTakenByOtherGuard) {
      return 'Taken by $acknowledgedBy';
    }
    if (conflictReason == 'already_resolved' || lifecycleState == 'resolved') {
      return 'Already resolved';
    }
    return message;
  }
}

class ApiService {
  static const String defaultBaseUrl = String.fromEnvironment(
    'ASAP_API_BASE_URL',
    defaultValue: 'https://asap-campus-sos.onrender.com',
  );

  /// Optional global Bearer token provider wired by the host application.
  static Future<String?> Function()? tokenProvider;

  /// Optional global callback invoked when any authenticated API endpoint returns 401.
  /// [source] identifies the call site (e.g. `'sos_trigger'`, `'audio_upload'`,
  /// `'campus_config'`) so callers can defer navigation during active emergencies.
  static void Function(String source)? onUnauthorized;

  static String normalizeBaseUrl(String rawUrl) {
    return rawUrl.trim().replaceAll(RegExp(r'/+$'), '');
  }

  static Future<Map<String, String>> _buildHeaders({
    String? authToken,
    Map<String, String>? extra,
  }) async {
    final headers = <String, String>{};
    if (extra != null) {
      headers.addAll(extra);
    }
    final resolvedToken =
        (authToken ?? await tokenProvider?.call())?.trim() ?? '';
    if (resolvedToken.isNotEmpty) {
      headers['Authorization'] = 'Bearer $resolvedToken';
    }
    return headers;
  }

  static String _extractDetail(String body, String fallback) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> && decoded['detail'] != null) {
        return decoded['detail'].toString();
      }
    } catch (_) {}
    return fallback;
  }

  static Never _throwForStatus(
    int statusCode,
    String body, {
    required String source,
    required String fallbackPrefix,
  }) {
    if (statusCode == 401) {
      onUnauthorized?.call(source);
      throw ApiUnauthorizedException(
        _extractDetail(body, 'Session expired (401)'),
      );
    }
    if (statusCode == 409) {
      Map<String, dynamic>? decoded;
      try {
        final raw = jsonDecode(body);
        if (raw is Map<String, dynamic>) decoded = raw;
      } catch (_) {}
      throw ConflictException(
        _extractDetail(body, '$fallbackPrefix (409)'),
        conflictReason: decoded?['conflict_reason']?.toString(),
        acknowledgedBy: decoded?['acknowledged_by']?.toString(),
        lifecycleState: decoded?['lifecycle_state']?.toString(),
        resolvedOutcome: decoded?['resolved_outcome']?.toString(),
        resolvedBy: decoded?['resolved_by']?.toString(),
      );
    }
    throw ApiHttpException(
      statusCode,
      _extractDetail(body, '$fallbackPrefix ($statusCode)'),
    );
  }

  /// Calls `GET <baseUrl>/health` to verify backend reachability (public).
  static Future<String> checkHealth(
    String rawBaseUrl, {
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    if (baseUrl.isEmpty) {
      throw Exception('Enter a backend URL first');
    }

    final httpClient = client ?? http.Client();
    try {
      final response = await httpClient
          .get(Uri.parse('$baseUrl/health'))
          .timeout(const Duration(seconds: 5));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return data['status']?.toString() ?? 'Connected';
      }
      throw ApiHttpException(
        response.statusCode,
        'HTTP ${response.statusCode}',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Calls `POST <baseUrl>/api/v1/auth/login` and returns an [AuthSession].
  static Future<AuthSession> login({
    required String rawBaseUrl,
    required String userId,
    required String password,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    if (baseUrl.isEmpty) {
      throw Exception('Enter a backend URL first');
    }

    final httpClient = client ?? http.Client();
    try {
      final response = await httpClient
          .post(
            Uri.parse('$baseUrl/api/v1/auth/login'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({
              'user_id': userId.trim(),
              'password': password,
            }),
          )
          .timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return AuthSession.fromJson(data);
      }
      throw ApiHttpException(
        response.statusCode,
        _extractDetail(
          response.body,
          'Login failed (${response.statusCode})',
        ),
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Calls `POST <baseUrl>/api/v1/auth/verify-pin` (student only) to verify PIN
  /// server-side without mutating an incident (used for offline/queued SOS cancel).
  static Future<PinVerifyResult> verifyPin({
    required String rawBaseUrl,
    required String pin,
    String? authToken,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final httpClient = client ?? http.Client();

    try {
      final headers = await _buildHeaders(
        authToken: authToken,
        extra: const {'Content-Type': 'application/json'},
      );
      final response = await httpClient
          .post(
            Uri.parse('$baseUrl/api/v1/auth/verify-pin'),
            headers: headers,
            body: jsonEncode({'pin': pin}),
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return PinVerifyResult.fromJson(data);
      }
      if (response.statusCode == 403 || response.statusCode == 400) {
        throw ApiHttpException(
          response.statusCode,
          _extractDetail(response.body, 'Invalid PIN'),
        );
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: 'verify_pin',
        fallbackPrefix: 'PIN verification failed',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Fetches `GET <baseUrl>/api/v1/campus/config` for the authenticated user's campus.
  static Future<CampusConfig> fetchCampusConfig(
    String rawBaseUrl, {
    String? campusId,
    String? authToken,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final httpClient = client ?? http.Client();

    try {
      final query = (campusId != null && campusId.trim().isNotEmpty)
          ? '?campus_id=${Uri.encodeQueryComponent(campusId.trim())}'
          : '';
      final headers = await _buildHeaders(authToken: authToken);
      final response = await httpClient
          .get(
            Uri.parse('$baseUrl/api/v1/campus/config$query'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return CampusConfig.fromJson(data);
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: 'campus_config',
        fallbackPrefix: 'Campus config fetch failed',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Calls `POST <baseUrl>/api/v1/sos/trigger` matching API_CONTRACT.md.
  /// Student identity comes from the Bearer JWT; `user_id` is not sent in the body.
  static Future<SosTriggerResult> triggerSos({
    required String rawBaseUrl,
    double? latitude,
    double? longitude,
    String locationSource = SosLocationFix.sourceLive,
    double? locationAccuracyM,
    int? locationAgeSeconds,
    int? batteryLevel,
    bool isDuress = false,
    String? timestamp,
    String? authToken,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final httpClient = client ?? http.Client();

    try {
      final headers = await _buildHeaders(
        authToken: authToken,
        extra: const {'Content-Type': 'application/json'},
      );
      final bool hasCoords = latitude != null &&
          longitude != null &&
          latitude.isFinite &&
          longitude.isFinite &&
          !(latitude == 0.0 && longitude == 0.0);
      final String resolvedSource =
          hasCoords ? locationSource : SosLocationFix.sourceUnavailable;

      final payload = <String, dynamic>{
        'location_source': resolvedSource,
        'timestamp': timestamp ?? DateTime.now().toUtc().toIso8601String(),
        'battery_level': batteryLevel,
        'is_duress': isDuress,
      };
      if (hasCoords) {
        payload['latitude'] = latitude;
        payload['longitude'] = longitude;
        if (locationAccuracyM != null) {
          payload['location_accuracy_m'] = locationAccuracyM;
        }
        if (locationAgeSeconds != null) {
          payload['location_age_seconds'] = locationAgeSeconds;
        }
      }

      final response = await httpClient
          .post(
            Uri.parse('$baseUrl/api/v1/sos/trigger'),
            headers: headers,
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 10));

      if (response.statusCode == 201 || response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return SosTriggerResult.fromJson(data);
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: 'sos_trigger',
        fallbackPrefix: 'Server error',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Uploads a 30s .m4a clip via multipart/form-data to `POST <baseUrl>/api/v1/sos/<incidentId>/audio`.
  static Future<AudioUploadResult> uploadAudioChunk({
    required String rawBaseUrl,
    required String incidentId,
    required String filePath,
    required int chunkIndex,
    required String sha256Hash,
    required String recordedAt,
    String? authToken,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final uri = Uri.parse('$baseUrl/api/v1/sos/$incidentId/audio');
    final headers = await _buildHeaders(authToken: authToken);
    final request = http.MultipartRequest('POST', uri)
      ..headers.addAll(headers)
      ..fields['chunk_index'] = chunkIndex.toString()
      ..fields['sha256_hash'] = sha256Hash
      ..fields['recorded_at'] = recordedAt
      ..files.add(
        await http.MultipartFile.fromPath(
          'file',
          filePath,
          contentType: MediaType('audio', 'mp4'),
        ),
      );

    final httpClient = client ?? http.Client();
    try {
      final streamed =
          await httpClient.send(request).timeout(const Duration(seconds: 20));
      final response = await http.Response.fromStream(streamed);

      if (response.statusCode == 200 || response.statusCode == 201) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return AudioUploadResult.fromJson(data);
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: 'audio_upload',
        fallbackPrefix: 'Audio upload failed',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Calls `POST <baseUrl>/api/v1/sos/<incidentId>/cancel` with the student's PIN.
  /// Student identity comes from the Bearer JWT; `user_id` is not sent in the body.
  static Future<SosCancelResult> cancelSos({
    required String baseUrl,
    required String incidentId,
    required String pin,
    String? authToken,
    http.Client? client,
  }) async {
    final normalizedBase = normalizeBaseUrl(baseUrl);
    final httpClient = client ?? http.Client();

    try {
      final headers = await _buildHeaders(
        authToken: authToken,
        extra: const {'Content-Type': 'application/json'},
      );
      final response = await httpClient
          .post(
            Uri.parse('$normalizedBase/api/v1/sos/$incidentId/cancel'),
            headers: headers,
            body: jsonEncode({
              'pin': pin,
            }),
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return SosCancelResult.fromJson(data);
      }
      if (response.statusCode == 403 || response.statusCode == 400) {
        throw ApiHttpException(
          response.statusCode,
          _extractDetail(response.body, 'Invalid PIN'),
        );
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: 'cancel_sos',
        fallbackPrefix: 'Cancel failed',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Registers this device's FCM token via `POST <baseUrl>/api/v1/users/fcm-token`.
  static Future<void> registerFcmToken({
    required String baseUrl,
    required String campusRegId,
    required String fcmToken,
    String role = 'guard',
    String? authToken,
    http.Client? client,
  }) async {
    final normalizedBase = normalizeBaseUrl(baseUrl);
    final httpClient = client ?? http.Client();

    try {
      final headers = await _buildHeaders(
        authToken: authToken,
        extra: const {'Content-Type': 'application/json'},
      );
      final response = await httpClient
          .post(
            Uri.parse('$normalizedBase/api/v1/users/fcm-token'),
            headers: headers,
            body: jsonEncode({
              'campus_reg_id': campusRegId,
              'fcm_token': fcmToken,
              'role': role,
            }),
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode != 200 && response.statusCode != 201) {
        _throwForStatus(
          response.statusCode,
          response.body,
          source: 'register_fcm',
          fallbackPrefix: 'FCM register failed',
        );
      }
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Unregisters the authenticated user's FCM token via `DELETE <baseUrl>/api/v1/users/fcm-token`.
  static Future<void> unregisterFcmToken({
    required String rawBaseUrl,
    String? campusRegId,
    String? authToken,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final httpClient = client ?? http.Client();

    try {
      final query = (campusRegId != null && campusRegId.trim().isNotEmpty)
          ? '?campus_reg_id=${Uri.encodeQueryComponent(campusRegId.trim())}'
          : '';
      final headers = await _buildHeaders(authToken: authToken);
      final response = await httpClient
          .delete(
            Uri.parse('$baseUrl/api/v1/users/fcm-token$query'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 6));

      if (response.statusCode != 200) {
        _throwForStatus(
          response.statusCode,
          response.body,
          source: 'unregister_fcm',
          fallbackPrefix: 'FCM unregister failed',
        );
      }
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Fetches active SOS incidents for the authenticated guard/admin via
  /// `GET <baseUrl>/api/v1/sos/active`.
  static Future<List<ActiveIncident>> fetchActiveIncidents(
    String rawBaseUrl, {
    String? authToken,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final httpClient = client ?? http.Client();

    try {
      final headers = await _buildHeaders(authToken: authToken);
      final response = await httpClient
          .get(
            Uri.parse('$baseUrl/api/v1/sos/active'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final rawList = jsonDecode(response.body) as List<dynamic>;
        return rawList
            .map((e) => ActiveIncident.fromJson(e as Map<String, dynamic>))
            .toList();
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: 'active_incidents',
        fallbackPrefix: 'Active incidents fetch failed',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Lists short-lived signed URLs for an incident's audio evidence via
  /// `GET <baseUrl>/api/v1/sos/<incidentId>/audio`.
  static Future<List<AudioSignedChunk>> fetchIncidentAudio(
    String rawBaseUrl, {
    required String incidentId,
    String? authToken,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final httpClient = client ?? http.Client();

    try {
      final headers = await _buildHeaders(authToken: authToken);
      final response = await httpClient
          .get(
            Uri.parse('$baseUrl/api/v1/sos/$incidentId/audio'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final nowUtc = DateTime.now().toUtc();
        final rawList = jsonDecode(response.body) as List<dynamic>;
        return rawList
            .map(
              (e) => AudioSignedChunk.fromJson(
                e as Map<String, dynamic>,
                fetchedAtUtc: nowUtc,
              ),
            )
            .toList();
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: 'incident_audio',
        fallbackPrefix: 'Audio evidence fetch failed',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Atomically acknowledges a `triggered` incident via
  /// `POST <baseUrl>/api/v1/sos/<incidentId>/acknowledge`.
  static Future<IncidentTransitionResult> acknowledgeIncident(
    String rawBaseUrl, {
    required String incidentId,
    String? authToken,
    http.Client? client,
  }) async {
    return _postTransition(
      rawBaseUrl: rawBaseUrl,
      path: '/api/v1/sos/$incidentId/acknowledge',
      source: 'acknowledge_sos',
      fallbackPrefix: 'Acknowledge failed',
      authToken: authToken,
      client: client,
    );
  }

  /// Marks an `acknowledged` incident as `responding` (`en-route`) via
  /// `POST <baseUrl>/api/v1/sos/<incidentId>/en-route`.
  static Future<IncidentTransitionResult> markIncidentEnRoute(
    String rawBaseUrl, {
    required String incidentId,
    String? authToken,
    http.Client? client,
  }) async {
    return _postTransition(
      rawBaseUrl: rawBaseUrl,
      path: '/api/v1/sos/$incidentId/en-route',
      source: 'en_route_sos',
      fallbackPrefix: 'En route update failed',
      authToken: authToken,
      client: client,
    );
  }

  /// Resolves a `responding` incident via `POST <baseUrl>/api/v1/sos/<incidentId>/resolve`.
  static Future<IncidentTransitionResult> resolveIncident(
    String rawBaseUrl, {
    required String incidentId,
    required IncidentResolveOutcome outcome,
    String? note,
    String? authToken,
    http.Client? client,
  }) async {
    final trimmedNote = note?.trim();
    return _postTransition(
      rawBaseUrl: rawBaseUrl,
      path: '/api/v1/sos/$incidentId/resolve',
      source: 'resolve_sos',
      fallbackPrefix: 'Resolve failed',
      body: {
        'outcome': outcome.apiValue,
        if (trimmedNote != null && trimmedNote.isNotEmpty) 'note': trimmedNote,
      },
      authToken: authToken,
      client: client,
    );
  }

  static Future<IncidentTransitionResult> _postTransition({
    required String rawBaseUrl,
    required String path,
    required String source,
    required String fallbackPrefix,
    Map<String, dynamic>? body,
    String? authToken,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final httpClient = client ?? http.Client();

    try {
      final headers = await _buildHeaders(
        authToken: authToken,
        extra: body != null
            ? const {'Content-Type': 'application/json'}
            : null,
      );
      final response = await httpClient
          .post(
            Uri.parse('$baseUrl$path'),
            headers: headers,
            body: body != null ? jsonEncode(body) : null,
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return IncidentTransitionResult.fromJson(data);
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: source,
        fallbackPrefix: fallbackPrefix,
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Fetches active Safe Havens from `GET <baseUrl>/api/v1/sanctuaries` for offline caching.
  static Future<List<CachedSanctuary>> fetchSanctuaries(
    String baseUrl, {
    String? campusId,
    String? authToken,
    http.Client? client,
  }) async {
    final normalizedBase = normalizeBaseUrl(baseUrl);
    final httpClient = client ?? http.Client();

    try {
      final query = (campusId != null && campusId.trim().isNotEmpty)
          ? '?campus_id=${Uri.encodeQueryComponent(campusId.trim())}'
          : '';
      final headers = await _buildHeaders(authToken: authToken);
      final response = await httpClient
          .get(
            Uri.parse('$normalizedBase/api/v1/sanctuaries$query'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 6));

      if (response.statusCode == 200) {
        final rawList = jsonDecode(response.body) as List<dynamic>;
        return rawList
            .map((e) => CachedSanctuary.fromJson(e as Map<String, dynamic>))
            .toList();
      }
      _throwForStatus(
        response.statusCode,
        response.body,
        source: 'sanctuaries',
        fallbackPrefix: 'Sanctuaries fetch failed',
      );
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }
}
