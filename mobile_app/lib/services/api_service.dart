import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:mobile_app/services/local_geo_math.dart';

class NearestHaven {
  final String id;
  final String name;
  final double distanceM;
  final double latitude;
  final double longitude;
  final String? contactPhone;

  const NearestHaven({
    required this.id,
    required this.name,
    required this.distanceM,
    required this.latitude,
    required this.longitude,
    this.contactPhone,
  });

  factory NearestHaven.fromJson(Map<String, dynamic> json) {
    final rawPhone = json['contact_phone']?.toString().trim();
    return NearestHaven(
      id: json['id'] as String,
      name: json['name'] as String,
      distanceM: (json['distance_m'] as num).toDouble(),
      latitude: (json['latitude'] as num).toDouble(),
      longitude: (json['longitude'] as num).toDouble(),
      contactPhone:
          (rawPhone != null && rawPhone.isNotEmpty) ? rawPhone : null,
    );
  }
}

class SosTriggerResult {
  final String incidentId;
  final String status;
  final String visualOtpColor;
  final String visualOtpCode;
  final NearestHaven? nearestHaven;

  const SosTriggerResult({
    required this.incidentId,
    required this.status,
    required this.visualOtpColor,
    required this.visualOtpCode,
    this.nearestHaven,
  });

  factory SosTriggerResult.fromJson(Map<String, dynamic> json) {
    final havenJson = json['nearest_haven'] as Map<String, dynamic>?;
    return SosTriggerResult(
      incidentId: json['incident_id'] as String,
      status: json['status'] as String,
      visualOtpColor: json['visual_otp_color'] as String,
      visualOtpCode: json['visual_otp_code'] as String,
      nearestHaven:
          havenJson != null ? NearestHaven.fromJson(havenJson) : null,
    );
  }
}

class AudioUploadResult {
  final String status;
  final String incidentId;
  final int chunkIndex;
  final String audioUrl;
  final bool hashVerified;

  const AudioUploadResult({
    required this.status,
    required this.incidentId,
    required this.chunkIndex,
    required this.audioUrl,
    required this.hashVerified,
  });

  factory AudioUploadResult.fromJson(Map<String, dynamic> json) {
    return AudioUploadResult(
      status: json['status'] as String,
      incidentId: json['incident_id'] as String,
      chunkIndex: (json['chunk_index'] as num).toInt(),
      audioUrl: json['audio_url'] as String,
      hashVerified: json['hash_verified'] as bool,
    );
  }
}

class SosCancelResult {
  final String action;
  final String status;

  const SosCancelResult({
    required this.action,
    required this.status,
  });

  bool get isStopAll => action == 'STOP_ALL';
  bool get isDuressStealth => action == 'FAKE_CANCEL_CONTINUE_SILENTLY';

  factory SosCancelResult.fromJson(Map<String, dynamic> json) {
    return SosCancelResult(
      action: json['action'] as String,
      status: json['status'] as String,
    );
  }
}

class ApiService {
  static String normalizeBaseUrl(String rawUrl) {
    return rawUrl.trim().replaceAll(RegExp(r'/+$'), '');
  }

  /// Calls `GET <baseUrl>/health` to verify backend reachability.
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
      throw Exception('HTTP ${response.statusCode}');
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Calls `POST <baseUrl>/api/v1/sos/trigger` matching API_CONTRACT.md.
  static Future<SosTriggerResult> triggerSos({
    required String rawBaseUrl,
    required String userId,
    required double latitude,
    required double longitude,
    int batteryLevel = 85,
    bool isDuress = false,
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final httpClient = client ?? http.Client();

    try {
      final response = await httpClient
          .post(
            Uri.parse('$baseUrl/api/v1/sos/trigger'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'user_id': userId,
              'latitude': latitude,
              'longitude': longitude,
              'timestamp': DateTime.now().toUtc().toIso8601String(),
              'battery_level': batteryLevel,
              'is_duress': isDuress,
            }),
          )
          .timeout(const Duration(seconds: 10));

      if (response.statusCode == 201 || response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return SosTriggerResult.fromJson(data);
      }
      throw Exception('Server error (${response.statusCode}): ${response.body}');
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
    http.Client? client,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final uri = Uri.parse('$baseUrl/api/v1/sos/$incidentId/audio');
    final request = http.MultipartRequest('POST', uri)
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
      throw Exception('Audio upload failed (${response.statusCode}): ${response.body}');
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Calls `POST <baseUrl>/api/v1/sos/<incidentId>/cancel` with the user's PIN.
  static Future<SosCancelResult> cancelSos({
    required String baseUrl,
    required String incidentId,
    required String pin,
    String userId = 'STU_101',
    http.Client? client,
  }) async {
    final normalizedBase = normalizeBaseUrl(baseUrl);
    final httpClient = client ?? http.Client();

    try {
      final response = await httpClient
          .post(
            Uri.parse('$normalizedBase/api/v1/sos/$incidentId/cancel'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'user_id': userId,
              'pin': pin,
            }),
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return SosCancelResult.fromJson(data);
      }
      if (response.statusCode == 403 || response.statusCode == 400) {
        throw Exception('Invalid PIN');
      }
      throw Exception('Cancel failed (${response.statusCode}): ${response.body}');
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
    http.Client? client,
  }) async {
    final normalizedBase = normalizeBaseUrl(baseUrl);
    final httpClient = client ?? http.Client();

    try {
      final response = await httpClient
          .post(
            Uri.parse('$normalizedBase/api/v1/users/fcm-token'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'campus_reg_id': campusRegId,
              'fcm_token': fcmToken,
              'role': role,
            }),
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode != 200 && response.statusCode != 201) {
        throw Exception('FCM register failed (${response.statusCode}): ${response.body}');
      }
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }

  /// Fetches active Safe Havens from `GET <baseUrl>/api/v1/sanctuaries` for offline caching.
  static Future<List<CachedSanctuary>> fetchSanctuaries(
    String baseUrl, {
    http.Client? client,
  }) async {
    final normalizedBase = normalizeBaseUrl(baseUrl);
    final httpClient = client ?? http.Client();

    try {
      final response = await httpClient
          .get(Uri.parse('$normalizedBase/api/v1/sanctuaries'))
          .timeout(const Duration(seconds: 6));

      if (response.statusCode == 200) {
        final rawList = jsonDecode(response.body) as List<dynamic>;
        return rawList
            .map((e) => CachedSanctuary.fromJson(e as Map<String, dynamic>))
            .toList();
      }
      throw Exception('Sanctuaries fetch failed (${response.statusCode})');
    } finally {
      if (client == null) {
        httpClient.close();
      }
    }
  }
}
