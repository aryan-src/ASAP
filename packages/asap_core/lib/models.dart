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
  static const String defaultSmsGatewayNumber = '+919999000112';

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
