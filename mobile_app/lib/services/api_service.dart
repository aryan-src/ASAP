import 'dart:convert';
import 'package:http/http.dart' as http;

class NearestHaven {
  final String id;
  final String name;
  final double distanceM;
  final double latitude;
  final double longitude;

  const NearestHaven({
    required this.id,
    required this.name,
    required this.distanceM,
    required this.latitude,
    required this.longitude,
  });

  factory NearestHaven.fromJson(Map<String, dynamic> json) {
    return NearestHaven(
      id: json['id'] as String,
      name: json['name'] as String,
      distanceM: (json['distance_m'] as num).toDouble(),
      latitude: (json['latitude'] as num).toDouble(),
      longitude: (json['longitude'] as num).toDouble(),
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
}
