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
  final String? offlinePinBundle;

  const AuthSession({
    required this.accessToken,
    required this.role,
    required this.userId,
    this.campusId,
    this.campusName,
    this.offlinePinBundle,
  });

  factory AuthSession.fromJson(Map<String, dynamic> json) {
    return AuthSession(
      accessToken: json['access_token'] as String,
      role: json['role'] as String,
      userId: json['user_id'] as String,
      campusId: json['campus_id'] as String?,
      campusName: json['campus_name'] as String?,
      offlinePinBundle: json['offline_pin_bundle'] as String?,
    );
  }

  AuthSession copyWith({
    String? campusId,
    String? campusName,
    String? offlinePinBundle,
  }) {
    return AuthSession(
      accessToken: accessToken,
      role: role,
      userId: userId,
      campusId: campusId ?? this.campusId,
      campusName: campusName ?? this.campusName,
      offlinePinBundle: offlinePinBundle ?? this.offlinePinBundle,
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
  final bool incidentClosed;

  const AudioUploadResult({
    required this.status,
    required this.incidentId,
    required this.chunkIndex,
    this.storagePath,
    required this.hashVerified,
    this.incidentClosed = false,
  });

  factory AudioUploadResult.fromJson(Map<String, dynamic> json) {
    final rawPath = json['storage_path'];
    return AudioUploadResult(
      status: json['status'] as String,
      incidentId: json['incident_id'] as String,
      chunkIndex: (json['chunk_index'] as num).toInt(),
      storagePath: rawPath?.toString(),
      hashVerified: json['hash_verified'] as bool,
      incidentClosed: (json['incident_closed'] as bool?) ?? false,
    );
  }
}

class OfflineCancelProof {
  final String targetId;
  final String action;
  final String nonce;
  final String issuedAt;
  final String signature;

  const OfflineCancelProof({
    required this.targetId,
    required this.action,
    required this.nonce,
    required this.issuedAt,
    required this.signature,
  });

  Map<String, dynamic> toJson() => {
        'target_id': targetId,
        'action': action,
        'nonce': nonce,
        'issued_at': issuedAt,
        'signature': signature,
      };
}

class SosCancelResult {
  final String action;
  final String status;
  final String? incidentId;
  final String? enrolledOfflinePinBundle;

  const SosCancelResult({
    required this.action,
    required this.status,
    this.incidentId,
    this.enrolledOfflinePinBundle,
  });

  bool get isStopAll => action == 'STOP_ALL';
  bool get isDuressStealth => action == 'FAKE_CANCEL_CONTINUE_SILENTLY';

  factory SosCancelResult.fromJson(
    Map<String, dynamic> json, {
    String? enrolledOfflinePinBundle,
  }) {
    return SosCancelResult(
      action: json['action'] as String,
      status: json['status'] as String,
      incidentId: json['incident_id'] as String?,
      enrolledOfflinePinBundle: enrolledOfflinePinBundle,
    );
  }
}

class PinVerifyResult {
  final String action;
  final String? enrolledOfflinePinBundle;

  const PinVerifyResult({
    required this.action,
    this.enrolledOfflinePinBundle,
  });

  bool get isStopAll => action == 'STOP_ALL';
  bool get isDuressStealth => action == 'FAKE_CANCEL_CONTINUE_SILENTLY';

  factory PinVerifyResult.fromJson(
    Map<String, dynamic> json, {
    String? enrolledOfflinePinBundle,
  }) {
    return PinVerifyResult(
      action: json['action'] as String,
      enrolledOfflinePinBundle: enrolledOfflinePinBundle,
    );
  }
}

/// Formats location staleness consistently across Guard UI and alerts without
/// ever exposing raw latitude/longitude coordinates.
String formatLocationStatusSummary({
  required String locationStatus,
  int? locationAgeSeconds,
}) {
  if (locationStatus == SosLocationFix.sourceUnavailable) {
    return 'GPS unavailable';
  }
  if (locationStatus == 'stale') {
    if (locationAgeSeconds == null || locationAgeSeconds < 0) {
      return 'Stale GPS';
    }
    if (locationAgeSeconds < 60) {
      return 'Stale GPS (${locationAgeSeconds}s old)';
    }
    if (locationAgeSeconds < 3600) {
      final mins = (locationAgeSeconds / 60).round().clamp(1, 59);
      return 'Stale GPS (${mins}m old)';
    }
    final hours = (locationAgeSeconds / 3600).floor();
    return 'Stale GPS (${hours}h old)';
  }
  return 'Live GPS';
}

class IncidentAudioEvidenceItem {
  final int chunkIndex;
  final String storagePath;
  final String sha256Hash;
  final bool hashVerified;
  final String recordedAt;

  const IncidentAudioEvidenceItem({
    required this.chunkIndex,
    required this.storagePath,
    required this.sha256Hash,
    required this.hashVerified,
    required this.recordedAt,
  });

  factory IncidentAudioEvidenceItem.fromJson(Map<String, dynamic> json) {
    return IncidentAudioEvidenceItem(
      chunkIndex: (json['chunk_index'] as num).toInt(),
      storagePath: (json['storage_path'] as String?) ?? '',
      sha256Hash: (json['sha256_hash'] as String?) ?? '',
      hashVerified: (json['hash_verified'] as bool?) ?? false,
      recordedAt: (json['recorded_at'] as String?) ?? '',
    );
  }
}

class AudioSignedChunk {
  final int chunkIndex;
  final String storagePath;
  final String signedUrl;
  final int expiresIn;
  final String sha256Hash;
  final bool hashVerified;
  final String recordedAt;
  final DateTime fetchedAtUtc;

  const AudioSignedChunk({
    required this.chunkIndex,
    required this.storagePath,
    required this.signedUrl,
    required this.expiresIn,
    required this.sha256Hash,
    required this.hashVerified,
    required this.recordedAt,
    required this.fetchedAtUtc,
  });

  factory AudioSignedChunk.fromJson(
    Map<String, dynamic> json, {
    DateTime? fetchedAtUtc,
  }) {
    return AudioSignedChunk(
      chunkIndex: (json['chunk_index'] as num).toInt(),
      storagePath: (json['storage_path'] as String?) ?? '',
      signedUrl: (json['signed_url'] as String?) ?? '',
      expiresIn: (json['expires_in'] as num?)?.toInt() ?? 600,
      sha256Hash: (json['sha256_hash'] as String?) ?? '',
      hashVerified: (json['hash_verified'] as bool?) ?? false,
      recordedAt: (json['recorded_at'] as String?) ?? '',
      fetchedAtUtc: (fetchedAtUtc ?? DateTime.now().toUtc()),
    );
  }

  bool isExpiredOrExpiring({
    DateTime? nowUtc,
    Duration safetyMargin = const Duration(seconds: 60),
  }) {
    if (signedUrl.trim().isEmpty) return true;
    final now = (nowUtc ?? DateTime.now()).toUtc();
    final ttlSeconds = expiresIn > 0 ? expiresIn : 600;
    final effectiveMargin =
        safetyMargin.inSeconds >= ttlSeconds ? Duration.zero : safetyMargin;
    return now.difference(fetchedAtUtc) >=
        Duration(seconds: ttlSeconds) - effectiveMargin;
  }

  AudioSignedChunk copyWith({
    DateTime? fetchedAtUtc,
  }) {
    return AudioSignedChunk(
      chunkIndex: chunkIndex,
      storagePath: storagePath,
      signedUrl: signedUrl,
      expiresIn: expiresIn,
      sha256Hash: sha256Hash,
      hashVerified: hashVerified,
      recordedAt: recordedAt,
      fetchedAtUtc: fetchedAtUtc ?? this.fetchedAtUtc,
    );
  }
}

enum IncidentResolveOutcome {
  handled('handled', 'Handled'),
  falseAlarm('false_alarm', 'False alarm'),
  referred112('referred_112', 'Referred to 112'),
  other('other', 'Other');

  final String apiValue;
  final String label;
  const IncidentResolveOutcome(this.apiValue, this.label);
}

class IncidentTransitionResult {
  final String incidentId;
  final String status;
  final String lifecycleState;
  final String actorId;
  final bool isOriginalHandler;
  final String? acknowledgedBy;
  final String? acknowledgedAt;
  final String? respondingBy;
  final String? respondingAt;
  final String? resolvedBy;
  final String? resolvedAt;
  final String? resolvedOutcome;
  final String? resolvedNote;
  final String resolveRequestStatus;
  final String? resolveRequestedBy;
  final String? resolveRequestedAt;
  final String? resolveRequestExpiresAt;
  final String? resolveRequestedOutcome;
  final String? resolveRequestedNote;
  final String? resolveRespondedAt;
  final bool needsAdminReview;
  final String? needsAdminReviewReason;
  final String? needsAdminReviewAt;
  final String? adminClosedBy;
  final String? adminClosedAt;
  final String? adminCloseReason;

  const IncidentTransitionResult({
    required this.incidentId,
    required this.status,
    required this.lifecycleState,
    required this.actorId,
    required this.isOriginalHandler,
    this.acknowledgedBy,
    this.acknowledgedAt,
    this.respondingBy,
    this.respondingAt,
    this.resolvedBy,
    this.resolvedAt,
    this.resolvedOutcome,
    this.resolvedNote,
    this.resolveRequestStatus = 'none',
    this.resolveRequestedBy,
    this.resolveRequestedAt,
    this.resolveRequestExpiresAt,
    this.resolveRequestedOutcome,
    this.resolveRequestedNote,
    this.resolveRespondedAt,
    this.needsAdminReview = false,
    this.needsAdminReviewReason,
    this.needsAdminReviewAt,
    this.adminClosedBy,
    this.adminClosedAt,
    this.adminCloseReason,
  });

  factory IncidentTransitionResult.fromJson(Map<String, dynamic> json) {
    return IncidentTransitionResult(
      incidentId: json['incident_id'] as String,
      status: json['status'] as String,
      lifecycleState: json['lifecycle_state'] as String,
      actorId: json['actor_id'] as String,
      isOriginalHandler: (json['is_original_handler'] as bool?) ?? false,
      acknowledgedBy: json['acknowledged_by'] as String?,
      acknowledgedAt: json['acknowledged_at'] as String?,
      respondingBy: json['responding_by'] as String?,
      respondingAt: json['responding_at'] as String?,
      resolvedBy: json['resolved_by'] as String?,
      resolvedAt: json['resolved_at'] as String?,
      resolvedOutcome: json['resolved_outcome'] as String?,
      resolvedNote: json['resolved_note'] as String?,
      resolveRequestStatus:
          (json['resolve_request_status'] as String?) ?? 'none',
      resolveRequestedBy: json['resolve_requested_by'] as String?,
      resolveRequestedAt: json['resolve_requested_at'] as String?,
      resolveRequestExpiresAt: json['resolve_request_expires_at'] as String?,
      resolveRequestedOutcome: json['resolve_requested_outcome'] as String?,
      resolveRequestedNote: json['resolve_requested_note'] as String?,
      resolveRespondedAt: json['resolve_responded_at'] as String?,
      needsAdminReview: (json['needs_admin_review'] as bool?) ?? false,
      needsAdminReviewReason: json['needs_admin_review_reason'] as String?,
      needsAdminReviewAt: json['needs_admin_review_at'] as String?,
      adminClosedBy: json['admin_closed_by'] as String?,
      adminClosedAt: json['admin_closed_at'] as String?,
      adminCloseReason: json['admin_close_reason'] as String?,
    );
  }
}

class StudentResolveRequest {
  final String status;
  final String? requestedAt;
  final String? expiresAt;
  final int? remainingSeconds;

  const StudentResolveRequest({
    this.status = 'none',
    this.requestedAt,
    this.expiresAt,
    this.remainingSeconds,
  });

  bool get isPending => status == 'pending';

  factory StudentResolveRequest.fromJson(Map<String, dynamic> json) {
    return StudentResolveRequest(
      status: (json['status'] as String?) ?? 'none',
      requestedAt: json['requested_at'] as String?,
      expiresAt: json['expires_at'] as String?,
      remainingSeconds: (json['remaining_seconds'] as num?)?.toInt(),
    );
  }
}

/// Maps server-confirmed non-duress lifecycle states to user-facing student copy.
/// Returns `null` when the incident has not yet been confirmed by the server
/// (e.g. `OFFLINE_` local queue IDs).
String? studentStatusMessageForLifecycle(
  String? lifecycleState, {
  String? incidentId,
}) {
  final cleanedId = incidentId?.trim() ?? '';
  if (cleanedId.isEmpty || cleanedId.startsWith('OFFLINE_')) {
    return null;
  }
  switch (lifecycleState?.trim().toLowerCase()) {
    case 'triggered':
      return 'Alert sent';
    case 'acknowledged':
      return 'Guard has seen your alert';
    case 'responding':
      return 'Guard is on the way';
    case 'resolved':
      return 'Resolved';
    default:
      return null;
  }
}

class StudentMyActiveSos {
  final bool hasActiveIncident;
  final bool explicitlyClosed;
  final String? closedIncidentId;
  final String? incidentId;
  final String? clientSosId;
  final String? status;
  final String? lifecycleState;
  final String? acknowledgedAt;
  final String? respondingAt;
  final String? visualOtpColor;
  final String? visualOtpCode;
  final NearestHaven? nearestHaven;
  final String? createdAt;
  final StudentResolveRequest? resolveRequest;

  const StudentMyActiveSos({
    required this.hasActiveIncident,
    this.explicitlyClosed = false,
    this.closedIncidentId,
    this.incidentId,
    this.clientSosId,
    this.status,
    this.lifecycleState,
    this.acknowledgedAt,
    this.respondingAt,
    this.visualOtpColor,
    this.visualOtpCode,
    this.nearestHaven,
    this.createdAt,
    this.resolveRequest,
  });

  factory StudentMyActiveSos.fromJson(Map<String, dynamic> json) {
    final havenJson = json['nearest_haven'] as Map<String, dynamic>?;
    final reqJson = json['resolve_request'] as Map<String, dynamic>?;
    return StudentMyActiveSos(
      hasActiveIncident: (json['has_active_incident'] as bool?) ?? false,
      explicitlyClosed: (json['explicitly_closed'] as bool?) ?? false,
      closedIncidentId: json['closed_incident_id'] as String?,
      incidentId: json['incident_id'] as String?,
      clientSosId: json['client_sos_id'] as String?,
      status: json['status'] as String?,
      lifecycleState: json['lifecycle_state'] as String?,
      acknowledgedAt: json['acknowledged_at'] as String?,
      respondingAt: json['responding_at'] as String?,
      visualOtpColor: json['visual_otp_color'] as String?,
      visualOtpCode: json['visual_otp_code'] as String?,
      nearestHaven:
          havenJson != null ? NearestHaven.fromJson(havenJson) : null,
      createdAt: json['created_at'] as String?,
      resolveRequest:
          reqJson != null ? StudentResolveRequest.fromJson(reqJson) : null,
    );
  }
}

class ResolveRespondResult {
  final String decision;
  final String action;
  final String status;
  final String incidentId;
  final String? enrolledOfflinePinBundle;

  const ResolveRespondResult({
    required this.decision,
    required this.action,
    required this.status,
    required this.incidentId,
    this.enrolledOfflinePinBundle,
  });

  bool get isStopAll => action == 'STOP_ALL';
  bool get isDuressStealth => action == 'FAKE_CANCEL_CONTINUE_SILENTLY';
  bool get isRejected => action == 'REJECTED';

  factory ResolveRespondResult.fromJson(
    Map<String, dynamic> json, {
    String? enrolledOfflinePinBundle,
  }) {
    return ResolveRespondResult(
      decision: (json['decision'] as String?) ?? 'confirm',
      action: json['action'] as String,
      status: json['status'] as String,
      incidentId: json['incident_id'] as String,
      enrolledOfflinePinBundle: enrolledOfflinePinBundle,
    );
  }
}

class ActiveIncident {
  final String incidentId;
  final String userId;
  final String? userName;
  final String? campusId;
  final double? latitude;
  final double? longitude;
  final String locationStatus;
  final String? locationSource;
  final int? locationAgeSeconds;
  final double? locationAccuracyM;
  final int? batteryLevel;
  final String status;
  final String lifecycleState;
  final String? acknowledgedBy;
  final String? acknowledgedAt;
  final String? respondingBy;
  final String? respondingAt;
  final String? resolvedBy;
  final String? resolvedAt;
  final String? resolvedOutcome;
  final String? resolvedNote;
  final String resolveRequestStatus;
  final String? resolveRequestedBy;
  final String? resolveRequestedAt;
  final String? resolveRequestExpiresAt;
  final String? resolveRequestedOutcome;
  final String? resolveRequestedNote;
  final String? resolveRespondedAt;
  final bool needsAdminReview;
  final String? needsAdminReviewReason;
  final String? needsAdminReviewAt;
  final String? adminClosedBy;
  final String? adminClosedAt;
  final String? adminCloseReason;
  final bool isDuress;
  final String visualOtpColor;
  final String visualOtpCode;
  final NearestHaven? nearestHaven;
  final String createdAt;
  final List<IncidentAudioEvidenceItem> audioEvidence;

  const ActiveIncident({
    required this.incidentId,
    required this.userId,
    this.userName,
    this.campusId,
    this.latitude,
    this.longitude,
    this.locationStatus = SosLocationFix.sourceLive,
    this.locationSource,
    this.locationAgeSeconds,
    this.locationAccuracyM,
    this.batteryLevel,
    required this.status,
    this.lifecycleState = 'triggered',
    this.acknowledgedBy,
    this.acknowledgedAt,
    this.respondingBy,
    this.respondingAt,
    this.resolvedBy,
    this.resolvedAt,
    this.resolvedOutcome,
    this.resolvedNote,
    this.resolveRequestStatus = 'none',
    this.resolveRequestedBy,
    this.resolveRequestedAt,
    this.resolveRequestExpiresAt,
    this.resolveRequestedOutcome,
    this.resolveRequestedNote,
    this.resolveRespondedAt,
    this.needsAdminReview = false,
    this.needsAdminReviewReason,
    this.needsAdminReviewAt,
    this.adminClosedBy,
    this.adminClosedAt,
    this.adminCloseReason,
    required this.isDuress,
    required this.visualOtpColor,
    required this.visualOtpCode,
    this.nearestHaven,
    required this.createdAt,
    this.audioEvidence = const <IncidentAudioEvidenceItem>[],
  });

  bool get isTriggered => lifecycleState == 'triggered';
  bool get isAcknowledged => lifecycleState == 'acknowledged';
  bool get isResponding => lifecycleState == 'responding';
  bool get isResolved => lifecycleState == 'resolved';
  bool get isResolvePending => resolveRequestStatus == 'pending';
  bool get isResolveRejected => resolveRequestStatus == 'rejected';
  bool get isResolveTimedOut => resolveRequestStatus == 'timed_out';
  bool get isBlockingAdminReview =>
      needsAdminReview && needsAdminReviewReason != 'unacknowledged_timeout';
  bool get canRequestResolve =>
      !isDuress &&
      status == 'ACTIVE' &&
      (isAcknowledged || isResponding) &&
      resolveRequestStatus == 'none' &&
      !isBlockingAdminReview;
  bool get hasHandoffHandler =>
      respondingBy != null &&
      acknowledgedBy != null &&
      respondingBy != acknowledgedBy;

  bool get hasUsableCoordinates =>
      locationStatus != SosLocationFix.sourceUnavailable &&
      latitude != null &&
      longitude != null &&
      latitude!.isFinite &&
      longitude!.isFinite &&
      !(latitude == 0.0 && longitude == 0.0);

  String get locationSummaryText => formatLocationStatusSummary(
        locationStatus: locationStatus,
        locationAgeSeconds: locationAgeSeconds,
      );

  factory ActiveIncident.fromJson(Map<String, dynamic> json) {
    final havenJson = json['nearest_haven'] as Map<String, dynamic>?;
    final rawAudio =
        (json['audio_evidence'] as List<dynamic>?) ?? const <dynamic>[];
    final rawStatus = (json['location_status'] as String?) ??
        SosLocationFix.sourceUnavailable;
    final normalizedStatus =
        (rawStatus == 'live' || rawStatus == 'stale' || rawStatus == 'unavailable')
            ? rawStatus
            : SosLocationFix.sourceUnavailable;
    return ActiveIncident(
      incidentId: json['incident_id'] as String,
      userId: json['user_id'] as String,
      userName: json['user_name'] as String?,
      campusId: json['campus_id'] as String?,
      latitude: (json['latitude'] as num?)?.toDouble(),
      longitude: (json['longitude'] as num?)?.toDouble(),
      locationStatus: normalizedStatus,
      locationSource: json['location_source'] as String?,
      locationAgeSeconds: (json['location_age_seconds'] as num?)?.toInt(),
      locationAccuracyM: (json['location_accuracy_m'] as num?)?.toDouble(),
      batteryLevel: (json['battery_level'] as num?)?.toInt(),
      status: (json['status'] as String?) ?? 'ACTIVE',
      lifecycleState: (json['lifecycle_state'] as String?) ?? 'triggered',
      acknowledgedBy: json['acknowledged_by'] as String?,
      acknowledgedAt: json['acknowledged_at'] as String?,
      respondingBy: json['responding_by'] as String?,
      respondingAt: json['responding_at'] as String?,
      resolvedBy: json['resolved_by'] as String?,
      resolvedAt: json['resolved_at'] as String?,
      resolvedOutcome: json['resolved_outcome'] as String?,
      resolvedNote: json['resolved_note'] as String?,
      resolveRequestStatus:
          (json['resolve_request_status'] as String?) ?? 'none',
      resolveRequestedBy: json['resolve_requested_by'] as String?,
      resolveRequestedAt: json['resolve_requested_at'] as String?,
      resolveRequestExpiresAt: json['resolve_request_expires_at'] as String?,
      resolveRequestedOutcome: json['resolve_requested_outcome'] as String?,
      resolveRequestedNote: json['resolve_requested_note'] as String?,
      resolveRespondedAt: json['resolve_responded_at'] as String?,
      needsAdminReview: (json['needs_admin_review'] as bool?) ?? false,
      needsAdminReviewReason: json['needs_admin_review_reason'] as String?,
      needsAdminReviewAt: json['needs_admin_review_at'] as String?,
      adminClosedBy: json['admin_closed_by'] as String?,
      adminClosedAt: json['admin_closed_at'] as String?,
      adminCloseReason: json['admin_close_reason'] as String?,
      isDuress: (json['is_duress'] as bool?) ?? false,
      visualOtpColor: (json['visual_otp_color'] as String?) ?? '#FFBF00',
      visualOtpCode: (json['visual_otp_code'] as String?) ?? '',
      nearestHaven:
          havenJson != null ? NearestHaven.fromJson(havenJson) : null,
      createdAt: (json['created_at'] as String?) ?? '',
      audioEvidence: rawAudio
          .map((e) =>
              IncidentAudioEvidenceItem.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

/// Safe, non-coordinate representation of an incoming SOS FCM `data` payload.
/// Deliberately omits raw `latitude`/`longitude` strings so alerts and tray
/// notifications never leak precise coordinates.
class GuardPushAlert {
  final String type;
  final String incidentId;
  final String studentId;
  final String visualOtpCode;
  final String visualOtpColor;
  final String nearestHavenName;
  final String locationStatus;
  final int? locationAgeSeconds;
  final bool isDuress;

  const GuardPushAlert({
    required this.type,
    required this.incidentId,
    required this.studentId,
    required this.visualOtpCode,
    required this.visualOtpColor,
    required this.nearestHavenName,
    required this.locationStatus,
    this.locationAgeSeconds,
    required this.isDuress,
  });

  static GuardPushAlert? tryParse(Map<String, dynamic> data) {
    final type = data['type']?.toString().trim() ?? '';
    final incidentId = data['incident_id']?.toString().trim() ?? '';
    if (type != 'ASAP_SOS' || incidentId.isEmpty) {
      return null;
    }

    final rawStatus = data['location_status']?.toString().trim() ?? '';
    final normalizedStatus =
        (rawStatus == 'live' || rawStatus == 'stale' || rawStatus == 'unavailable')
            ? rawStatus
            : SosLocationFix.sourceUnavailable;

    final rawAge = data['location_age_seconds']?.toString().trim() ?? '';
    final parsedAge = rawAge.isNotEmpty ? int.tryParse(rawAge) : null;

    // Strip any backend parenthetical location suffix from nearest_haven_name
    // so UI & notification format location status cleanly once without duplication.
    final rawHaven = data['nearest_haven_name']?.toString().trim() ?? '';
    final cleanHaven = rawHaven
        .replaceAll(
          RegExp(
            r'\s*\((?:location unavailable|stale location (?:\([^)]*\)|[^)])*)\)\s*$',
          ),
          '',
        )
        .trim();

    return GuardPushAlert(
      type: type,
      incidentId: incidentId,
      studentId: data['student_id']?.toString().trim() ?? 'Unknown student',
      visualOtpCode: data['visual_otp_code']?.toString().trim() ?? '',
      visualOtpColor: data['visual_otp_color']?.toString().trim() ?? '#FFBF00',
      nearestHavenName: cleanHaven,
      locationStatus: normalizedStatus,
      locationAgeSeconds: parsedAge,
      isDuress: data['is_duress']?.toString().toLowerCase() == 'true',
    );
  }

  String get locationStatusText => formatLocationStatusSummary(
        locationStatus: locationStatus,
        locationAgeSeconds: locationAgeSeconds,
      );

  String get notificationTitle =>
      isDuress ? 'DURESS SOS: $studentId' : 'SOS Alert: $studentId';

  /// Summarizes nearest Safe Haven and location status text only (never raw lat/lon).
  String get notificationBody {
    final havenText = locationStatus == SosLocationFix.sourceUnavailable ||
            nearestHavenName.isEmpty
        ? 'Nearest Safe Haven: Unavailable'
        : 'Nearest Safe Haven: $nearestHavenName';
    return '$havenText • $locationStatusText';
  }
}

/// Represents lifecycle, cancellation, admin-review, and covert duress pushes.
class GuardLifecyclePush {
  static const String typeIncidentUpdate = 'ASAP_INCIDENT_UPDATE';
  static const String typeSosCancelled = 'ASAP_SOS_CANCELLED';
  static const String typeNeedsAdminReview = 'ASAP_NEEDS_ADMIN_REVIEW';
  static const String typeDuressAlert = 'ASAP_DURESS_ALERT';

  final String type;
  final String incidentId;
  final String studentId;
  final String lifecycleState;
  final String? acknowledgedBy;
  final String? actorId;
  final String? resolvedOutcome;
  final String? resolveRequestStatus;
  final String? resolveRequestedBy;
  final String? resolveRequestExpiresAt;
  final bool needsAdminReview;
  final String? needsAdminReviewReason;
  final String? excludedGuardId;
  final List<String> excludedGuardIds;
  final bool isDuress;
  final String? nearestHavenName;
  final String? locationStatus;
  final int? locationAgeSeconds;
  final String? visualOtpCode;
  final String? visualOtpColor;
  final String? timestamp;

  const GuardLifecyclePush({
    required this.type,
    required this.incidentId,
    required this.studentId,
    required this.lifecycleState,
    this.acknowledgedBy,
    this.actorId,
    this.resolvedOutcome,
    this.resolveRequestStatus,
    this.resolveRequestedBy,
    this.resolveRequestExpiresAt,
    this.needsAdminReview = false,
    this.needsAdminReviewReason,
    this.excludedGuardId,
    this.excludedGuardIds = const [],
    this.isDuress = false,
    this.nearestHavenName,
    this.locationStatus,
    this.locationAgeSeconds,
    this.visualOtpCode,
    this.visualOtpColor,
    this.timestamp,
  });

  bool get isStudentCancelled =>
      type == typeSosCancelled || resolvedOutcome == 'student_cancelled';
  bool get isNeedsAdminReviewAlert => type == typeNeedsAdminReview;
  bool get isDuressAlert => type == typeDuressAlert || isDuress;

  bool shouldAlertGuard(String? currentUserId) {
    if (currentUserId == null) return true;
    final cleanUid = currentUserId.trim();
    if (cleanUid.isEmpty) return true;
    final excluded = excludedGuardId?.trim() ?? '';
    if (excluded.isNotEmpty && excluded == cleanUid) return false;
    return !excludedGuardIds.contains(cleanUid);
  }

  static GuardLifecyclePush? tryParse(Map<String, dynamic> data) {
    final type = data['type']?.toString().trim() ?? '';
    final incidentId = data['incident_id']?.toString().trim() ?? '';
    if ((type != typeIncidentUpdate &&
            type != typeSosCancelled &&
            type != typeNeedsAdminReview &&
            type != typeDuressAlert) ||
        incidentId.isEmpty) {
      return null;
    }

    String? opt(String key) {
      final raw = data[key]?.toString().trim() ?? '';
      return raw.isEmpty ? null : raw;
    }

    final rawAge = opt('location_age_seconds');
    final parsedAge = rawAge != null ? int.tryParse(rawAge) : null;
    final excludedIds = <String>[];
    void addExcluded(String? rawVal) {
      final clean = rawVal?.trim() ?? '';
      if (clean.isNotEmpty && !excludedIds.contains(clean)) {
        excludedIds.add(clean);
      }
    }

    addExcluded(opt('excluded_guard_id'));
    final rawExcludedList = data['excluded_guard_ids'];
    if (rawExcludedList is Iterable) {
      for (final item in rawExcludedList) {
        addExcluded(item?.toString());
      }
    } else if (rawExcludedList != null) {
      for (final part in rawExcludedList.toString().split(',')) {
        addExcluded(part);
      }
    }

    return GuardLifecyclePush(
      type: type,
      incidentId: incidentId,
      studentId: opt('student_id') ?? 'Unknown student',
      lifecycleState: opt('lifecycle_state') ??
          (type == typeSosCancelled ? 'resolved' : 'responding'),
      acknowledgedBy: opt('acknowledged_by'),
      actorId: opt('actor_id'),
      resolvedOutcome: opt('resolved_outcome') ??
          (type == typeSosCancelled ? 'student_cancelled' : null),
      resolveRequestStatus: opt('resolve_request_status'),
      resolveRequestedBy: opt('resolve_requested_by'),
      resolveRequestExpiresAt: opt('resolve_request_expires_at'),
      needsAdminReview:
          data['needs_admin_review']?.toString().toLowerCase() == 'true' ||
              type == typeNeedsAdminReview,
      needsAdminReviewReason: opt('needs_admin_review_reason') ?? opt('reason'),
      excludedGuardId: excludedIds.isNotEmpty ? excludedIds.first : null,
      excludedGuardIds: excludedIds,
      isDuress: data['is_duress']?.toString().toLowerCase() == 'true' ||
          type == typeDuressAlert,
      nearestHavenName: opt('nearest_haven_name'),
      locationStatus: opt('location_status'),
      locationAgeSeconds: parsedAge,
      visualOtpCode: opt('visual_otp_code'),
      visualOtpColor: opt('visual_otp_color'),
      timestamp: opt('timestamp'),
    );
  }
}
