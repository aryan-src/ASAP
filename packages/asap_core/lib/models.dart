/// Fallback SMS gateway / dispatch number used ONLY when explicitly provided at
/// build/run time via `--dart-define=ASAP_FALLBACK_SMS_NUMBER=+91...`.
/// Defaults to empty so no personal or placeholder number ships in source.
const String kFallbackSmsGatewayNumber = String.fromEnvironment(
  'ASAP_FALLBACK_SMS_NUMBER',
  defaultValue: '',
);

class AuthSession {
  final String accessToken;
  final String role;
  final String userId;
  final String? campusId;
  final String? campusName;

  const AuthSession({
    required this.accessToken,
    required this.role,
    required this.userId,
    this.campusId,
    this.campusName,
  });

  factory AuthSession.fromJson(Map<String, dynamic> json) {
    return AuthSession(
      accessToken: json['access_token'] as String,
      role: json['role'] as String,
      userId: json['user_id'] as String,
      campusId: json['campus_id'] as String?,
      campusName: json['campus_name'] as String?,
    );
  }

  AuthSession copyWith({
    String? campusId,
    String? campusName,
  }) {
    return AuthSession(
      accessToken: accessToken,
      role: role,
      userId: userId,
      campusId: campusId ?? this.campusId,
      campusName: campusName ?? this.campusName,
    );
  }
}

class MapTileConfig {
  final String? tileUrl;
  final String attribution;
  final int maxZoom;

  const MapTileConfig({
    this.tileUrl,
    required this.attribution,
    required this.maxZoom,
  });

  factory MapTileConfig.fromJson(Map<String, dynamic> json) {
    return MapTileConfig(
      tileUrl: json['tile_url'] as String?,
      attribution: (json['attribution'] as String?) ?? '',
      maxZoom: (json['maxZoom'] as num?)?.toInt() ?? 19,
    );
  }
}

class CampusConfig {
  final String campusId;
  final String name;
  final double centerLat;
  final double centerLon;
  final double radiusM;
  final double minRadiusM;
  final List<CachedSanctuary> sanctuaries;
  final MapTileConfig? map;

  const CampusConfig({
    required this.campusId,
    required this.name,
    required this.centerLat,
    required this.centerLon,
    required this.radiusM,
    this.minRadiusM = 0.0,
    required this.sanctuaries,
    this.map,
  });

  factory CampusConfig.fromJson(Map<String, dynamic> json) {
    final rawSanctuaries =
        (json['sanctuaries'] as List<dynamic>?) ?? const <dynamic>[];
    final rawMap = json['map'] as Map<String, dynamic>?;
    return CampusConfig(
      campusId: json['campus_id'] as String,
      name: json['name'] as String,
      centerLat: (json['center_lat'] as num).toDouble(),
      centerLon: (json['center_lon'] as num).toDouble(),
      radiusM: (json['radius_m'] as num).toDouble(),
      minRadiusM: (json['min_radius_m'] as num?)?.toDouble() ?? 0.0,
      sanctuaries: rawSanctuaries
          .map((e) => CachedSanctuary.fromJson(e as Map<String, dynamic>))
          .toList(),
      map: rawMap != null ? MapTileConfig.fromJson(rawMap) : null,
    );
  }
}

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

class CachedSanctuary {
  static const String defaultSmsGatewayNumber = kFallbackSmsGatewayNumber;

  final String id;
  final String name;
  final String type;
  final double latitude;
  final double longitude;
  final String contactPhone;
  final bool isActive;

  const CachedSanctuary({
    required this.id,
    required this.name,
    required this.type,
    required this.latitude,
    required this.longitude,
    this.contactPhone = defaultSmsGatewayNumber,
    this.isActive = true,
  });

  static String _resolvePhone(dynamic raw) {
    final candidate = raw?.toString().trim() ?? '';
    return candidate.isNotEmpty ? candidate : defaultSmsGatewayNumber;
  }

  factory CachedSanctuary.fromJson(Map<String, dynamic> json) {
    return CachedSanctuary(
      id: json['id'] as String,
      name: json['name'] as String,
      type: (json['type'] as String?) ?? 'security_post',
      latitude: (json['latitude'] as num).toDouble(),
      longitude: (json['longitude'] as num).toDouble(),
      contactPhone: _resolvePhone(json['contact_phone']),
      isActive: (json['is_active'] as bool?) ?? true,
    );
  }

  factory CachedSanctuary.fromDbMap(Map<String, dynamic> row) {
    return CachedSanctuary(
      id: row['id'] as String,
      name: row['name'] as String,
      type: (row['type'] as String?) ?? 'security_post',
      latitude: (row['latitude'] as num).toDouble(),
      longitude: (row['longitude'] as num).toDouble(),
      contactPhone: _resolvePhone(row['contact_phone']),
      isActive: ((row['is_active'] as num?) ?? 1) == 1,
    );
  }

  Map<String, dynamic> toDbMap() => {
        'id': id,
        'name': name,
        'type': type,
        'latitude': latitude,
        'longitude': longitude,
        'contact_phone': contactPhone,
        'is_active': isActive ? 1 : 0,
      };
}

class SosLocationFix {
  static const String sourceLive = 'live';
  static const String sourceLastKnown = 'last_known';
  static const String sourceUnavailable = 'unavailable';

  final double? latitude;
  final double? longitude;
  final String source;
  final int? ageSeconds;
  final double? accuracyM;
  final String capturedAt;

  const SosLocationFix({
    this.latitude,
    this.longitude,
    required this.source,
    this.ageSeconds,
    this.accuracyM,
    required this.capturedAt,
  });

  bool get hasCoordinates =>
      latitude != null &&
      longitude != null &&
      latitude!.isFinite &&
      longitude!.isFinite &&
      !(latitude == 0.0 && longitude == 0.0);

  bool get isUnavailable =>
      source == sourceUnavailable || !hasCoordinates;
}

class SosTriggerResult {
  final String incidentId;
  final String status;
  final String visualOtpColor;
  final String visualOtpCode;
  final NearestHaven? nearestHaven;
  final String locationStatus;
  final int? locationAgeSeconds;

  const SosTriggerResult({
    required this.incidentId,
    required this.status,
    required this.visualOtpColor,
    required this.visualOtpCode,
    this.nearestHaven,
    this.locationStatus = 'live',
    this.locationAgeSeconds,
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
      locationStatus: (json['location_status'] as String?) ?? 'live',
      locationAgeSeconds: (json['location_age_seconds'] as num?)?.toInt(),
    );
  }
}

class AudioUploadResult {
  final String status;
  final String incidentId;
  final int chunkIndex;
  final String? storagePath;
  final bool hashVerified;

  const AudioUploadResult({
    required this.status,
    required this.incidentId,
    required this.chunkIndex,
    this.storagePath,
    required this.hashVerified,
  });

  factory AudioUploadResult.fromJson(Map<String, dynamic> json) {
    final rawPath = json['storage_path'];
    return AudioUploadResult(
      status: json['status'] as String,
      incidentId: json['incident_id'] as String,
      chunkIndex: (json['chunk_index'] as num).toInt(),
      storagePath: rawPath?.toString(),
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

class PinVerifyResult {
  final String action;

  const PinVerifyResult({required this.action});

  bool get isStopAll => action == 'STOP_ALL';
  bool get isDuressStealth => action == 'FAKE_CANCEL_CONTINUE_SILENTLY';

  factory PinVerifyResult.fromJson(Map<String, dynamic> json) {
    return PinVerifyResult(action: json['action'] as String);
  }
}
