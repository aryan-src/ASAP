import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:asap_core/asap_core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_app/main.dart';
import 'package:mobile_app/services/audio_evidence_service.dart';
import 'package:mobile_app/services/auth_session_service.dart';
import 'package:mobile_app/services/device_status_service.dart';
import 'package:mobile_app/services/emergency_platform_service.dart';
import 'package:mobile_app/services/fcm_client_service.dart';
import 'package:mobile_app/services/location_service.dart';
import 'package:mobile_app/services/offline_pin_service.dart';
import 'package:mobile_app/services/offline_queue_service.dart';
import 'package:record/record.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeAudioRecorderClient implements AudioRecorderClient {
  final bool permissionGranted;
  final bool throwOnPermission;
  final bool throwOnStart;
  final bool throwOnDispose;
  final bool createAudioFileOnStart;
  final bool enforceExclusiveHardwareMic;
  bool isCurrentlyRecording = false;
  String? currentPath;
  final List<String> startedPaths = [];
  final List<String> recorderEvents = [];
  bool disposed = false;

  _FakeAudioRecorderClient({
    this.permissionGranted = false,
    this.throwOnPermission = false,
    this.throwOnStart = false,
    this.throwOnDispose = false,
    this.createAudioFileOnStart = false,
    this.enforceExclusiveHardwareMic = false,
  });

  @override
  Future<bool> hasPermission() async {
    if (throwOnPermission) {
      throw PlatformException(code: 'mic_error', message: 'Mic hardware busy');
    }
    return permissionGranted;
  }

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    if (throwOnStart) {
      throw PlatformException(code: 'start_error', message: 'Encoder failed');
    }
    if (enforceExclusiveHardwareMic && isCurrentlyRecording) {
      throw StateError(
        'Hardware mic already held by $currentPath when attempting $path',
      );
    }
    currentPath = path;
    startedPaths.add(path);
    recorderEvents.add('start:$path');
    isCurrentlyRecording = true;
    if (createAudioFileOnStart) {
      File(path).writeAsBytesSync(utf8.encode('fake-m4a-recording'));
    }
  }

  @override
  Future<bool> isRecording() async => isCurrentlyRecording;

  @override
  Future<String?> stop() async {
    final wasRecording = isCurrentlyRecording;
    final stopped = currentPath;
    isCurrentlyRecording = false;
    if (wasRecording && stopped != null) {
      recorderEvents.add('stop:$stopped');
    }
    return stopped;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    isCurrentlyRecording = false;
    if (throwOnDispose) {
      throw PlatformException(code: 'dispose_error', message: 'Native cleanup failed');
    }
  }
}

/// Pure in-memory [OfflineQueueService] stub for `testWidgets` (`FakeAsync`),
/// avoiding disk I/O / native SQLite locks while exercising the full widget flow.
/// Disk SQLite & v1->v2 migrations are tested directly with real SQLite in `test(...)`.
class _InMemoryOfflineQueueService extends OfflineQueueService {
  List<CachedSanctuary> _sanctuaries = [];
  final List<Map<String, dynamic>> _pendingSos = [];
  final List<Map<String, dynamic>> _pendingAudio = [];
  final List<Map<String, dynamic>> _pendingCancels = [];
  final Map<String, ActiveSosSession> _activeSessions = {};
  final Map<String, String> _syncedIds = {};
  final Set<String> _pausedTriggerIds = {};
  final Set<String> _pausedIds = {};
  final Set<String> _cancelledIds = {};
  int triggerFlushCalls = 0;

  _InMemoryOfflineQueueService() : super(dbPathOverride: 'in_memory_test');

  @override
  void markLocalTriggerInFlight(String localId, bool inFlight) {
    if (inFlight) {
      _pausedTriggerIds.add(localId);
    } else {
      _pausedTriggerIds.remove(localId);
    }
  }

  @override
  Future<void> upsertActiveSosSession(ActiveSosSession session) async {
    _activeSessions[session.sessionKey] = session;
  }

  @override
  Future<ActiveSosSession?> getActiveSosSession({
    String sessionKey = 'PRIMARY',
  }) async {
    final direct = _activeSessions[sessionKey];
    if (direct != null) return direct;
    if (sessionKey == 'COVERT') {
      final coverts = await getCovertSosSessions();
      return coverts.isNotEmpty ? coverts.first : null;
    }
    return null;
  }

  @override
  Future<List<ActiveSosSession>> getCovertSosSessions() async {
    final rows = _activeSessions.values
        .where((s) => OfflineQueueService.isCovertSessionKey(s.sessionKey))
        .toList();
    rows.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return rows;
  }

  @override
  Future<ActiveSosSession?> getLatestRecoverableSession() async {
    final primary = _activeSessions['PRIMARY'];
    if (primary != null) return primary;
    final coverts = await getCovertSosSessions();
    return coverts.isNotEmpty ? coverts.first : null;
  }

  @override
  Future<void> updateActiveSosServerId({
    required String localId,
    required String serverIncidentId,
    String? visualOtpCode,
    String? visualOtpColor,
    String? safeHavenName,
    double? safeHavenDistanceM,
    String? status,
    String? serverLifecycleState,
  }) async {
    for (final entry in _activeSessions.entries.toList()) {
      final s = entry.value;
      if (s.localId == localId || s.serverIncidentId == serverIncidentId) {
        _activeSessions[entry.key] = ActiveSosSession(
          sessionKey: s.sessionKey,
          localId: s.localId,
          serverIncidentId: serverIncidentId,
          userId: s.userId,
          isDuress: s.isDuress,
          status: status ?? s.status,
          baseUrl: s.baseUrl,
          visualOtpCode: visualOtpCode ?? s.visualOtpCode,
          visualOtpColor: visualOtpColor ?? s.visualOtpColor,
          safeHavenName: safeHavenName ?? s.safeHavenName,
          safeHavenDistanceM: safeHavenDistanceM ?? s.safeHavenDistanceM,
          latitude: s.latitude,
          longitude: s.longitude,
          locationSource: s.locationSource,
          locationAgeSeconds: s.locationAgeSeconds,
          locationAccuracyM: s.locationAccuracyM,
          locationCapturedAt: s.locationCapturedAt,
          nextChunkIndex: s.nextChunkIndex,
          stealthFakeIdle: s.stealthFakeIdle,
          serverLifecycleState:
              serverLifecycleState ?? s.serverLifecycleState,
          createdAt: s.createdAt,
          updatedAt: DateTime.now().toUtc().toIso8601String(),
        );
      }
    }
  }

  @override
  Future<void> updateActiveSosLifecycleState(
    String targetId,
    String? lifecycleState, {
    bool forceClear = false,
  }) async {
    final cleanedTarget = targetId.trim();
    if (cleanedTarget.isEmpty) return;
    for (final entry in _activeSessions.entries.toList()) {
      final s = entry.value;
      if (s.localId != cleanedTarget && s.serverIncidentId != cleanedTarget) {
        continue;
      }
      if (!forceClear && lifecycleState != null && s.isDuress) {
        continue;
      }
      String? nextValue = s.serverLifecycleState;
      if (forceClear || lifecycleState == null) {
        nextValue = null;
      } else {
        final nextClean = lifecycleState.trim().toLowerCase();
        final nextRank = OfflineQueueService.lifecycleRank(nextClean);
        final existingRank =
            OfflineQueueService.lifecycleRank(s.serverLifecycleState);
        if (nextRank <= 0 || nextRank < existingRank) {
          continue;
        }
        nextValue = nextClean;
      }
      _activeSessions[entry.key] = ActiveSosSession(
        sessionKey: s.sessionKey,
        localId: s.localId,
        serverIncidentId: s.serverIncidentId,
        userId: s.userId,
        isDuress: s.isDuress,
        status: s.status,
        baseUrl: s.baseUrl,
        visualOtpCode: s.visualOtpCode,
        visualOtpColor: s.visualOtpColor,
        safeHavenName: s.safeHavenName,
        safeHavenDistanceM: s.safeHavenDistanceM,
        latitude: s.latitude,
        longitude: s.longitude,
        locationSource: s.locationSource,
        locationAgeSeconds: s.locationAgeSeconds,
        locationAccuracyM: s.locationAccuracyM,
        locationCapturedAt: s.locationCapturedAt,
        nextChunkIndex: s.nextChunkIndex,
        stealthFakeIdle: s.stealthFakeIdle,
        serverLifecycleState: nextValue,
        createdAt: s.createdAt,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
      );
    }
  }

  @override
  Future<void> updateActiveSosNextChunkIndex(
    String targetId,
    int nextChunkIndex,
  ) async {
    final safeChunk = nextChunkIndex < 1 ? 1 : nextChunkIndex;
    for (final entry in _activeSessions.entries.toList()) {
      final s = entry.value;
      if (s.localId == targetId || s.serverIncidentId == targetId) {
        _activeSessions[entry.key] = ActiveSosSession(
          sessionKey: s.sessionKey,
          localId: s.localId,
          serverIncidentId: s.serverIncidentId,
          userId: s.userId,
          isDuress: s.isDuress,
          status: s.status,
          baseUrl: s.baseUrl,
          visualOtpCode: s.visualOtpCode,
          visualOtpColor: s.visualOtpColor,
          safeHavenName: s.safeHavenName,
          safeHavenDistanceM: s.safeHavenDistanceM,
          latitude: s.latitude,
          longitude: s.longitude,
          locationSource: s.locationSource,
          locationAgeSeconds: s.locationAgeSeconds,
          locationAccuracyM: s.locationAccuracyM,
          locationCapturedAt: s.locationCapturedAt,
          nextChunkIndex: safeChunk,
          stealthFakeIdle: s.stealthFakeIdle,
          serverLifecycleState: s.serverLifecycleState,
          createdAt: s.createdAt,
          updatedAt: DateTime.now().toUtc().toIso8601String(),
        );
      }
    }
  }

  @override
  Future<void> movePrimarySosToCovert() async {
    final primary = _activeSessions.remove('PRIMARY');
    if (primary == null) return;
    final covertKey = OfflineQueueService.covertSessionKey(primary.userId);
    _activeSessions.remove('COVERT');
    _activeSessions[covertKey] = ActiveSosSession(
      sessionKey: covertKey,
      localId: primary.localId,
      serverIncidentId: primary.serverIncidentId,
      userId: primary.userId,
      isDuress: true,
      status: 'DURESS_ACTIVE',
      baseUrl: primary.baseUrl,
      visualOtpCode: primary.visualOtpCode,
      visualOtpColor: primary.visualOtpColor,
      safeHavenName: primary.safeHavenName,
      safeHavenDistanceM: primary.safeHavenDistanceM,
      latitude: primary.latitude,
      longitude: primary.longitude,
      locationSource: primary.locationSource,
      locationAgeSeconds: primary.locationAgeSeconds,
      locationAccuracyM: primary.locationAccuracyM,
      locationCapturedAt: primary.locationCapturedAt,
      nextChunkIndex: primary.nextChunkIndex,
      stealthFakeIdle: true,
      serverLifecycleState: null,
      createdAt: primary.createdAt,
      updatedAt: DateTime.now().toUtc().toIso8601String(),
    );
  }

  @override
  Future<void> clearCovertSosSession({
    String? userId,
    String? incidentId,
  }) async {
    final cleanedUid = userId?.trim() ?? '';
    final cleanedInc = incidentId?.trim() ?? '';
    _activeSessions.removeWhere((key, session) {
      if (!OfflineQueueService.isCovertSessionKey(key)) return false;
      if (cleanedUid.isNotEmpty && session.userId != cleanedUid) return false;
      if (cleanedInc.isNotEmpty &&
          session.localId != cleanedInc &&
          session.serverIncidentId != cleanedInc) {
        return false;
      }
      return true;
    });
  }

  @override
  Future<void> clearActiveSosSession({
    String sessionKey = 'PRIMARY',
    String? incidentId,
  }) async {
    if (sessionKey == 'COVERT') {
      await clearCovertSosSession(incidentId: incidentId);
      return;
    }
    if (incidentId != null && incidentId.trim().isNotEmpty) {
      final existing = _activeSessions[sessionKey];
      if (existing != null &&
          (existing.localId == incidentId.trim() ||
              existing.serverIncidentId == incidentId.trim())) {
        _activeSessions.remove(sessionKey);
      }
    } else {
      _activeSessions.remove(sessionKey);
    }
  }

  @override
  Future<void> clearAllActiveSosSessions() async {
    _activeSessions.clear();
  }

  @override
  String? resolveSyncedIncidentId(String localId) => _syncedIds[localId];

  @override
  Future<String?> beginPinVerification(String localId) async {
    _pausedIds.add(localId);
    final synced = _syncedIds[localId];
    if (synced != null) {
      _pausedIds.remove(localId);
      return synced;
    }
    return null;
  }

  @override
  void endPinVerification(String localId) {
    if (!_cancelledIds.contains(localId)) {
      _pausedIds.remove(localId);
    }
  }

  @override
  void markLocalSosCancelled(String localId) {
    _cancelledIds.add(localId);
    _pausedIds.remove(localId);
  }

  void markSyncedForTest(String localId, String serverIncidentId) {
    _syncedIds[localId] = serverIncidentId;
    _pendingSos.removeWhere((row) => row['local_id'] == localId);
    for (final audio in _pendingAudio) {
      if (audio['local_sos_id'] == localId) {
        audio['incident_id'] = serverIncidentId;
      }
    }
    _emitStatus();
  }

  @override
  Future<void> init() async {
    _emitStatus();
  }

  @override
  Future<void> startConnectivityMonitor({
    required String Function() getBaseUrl,
    required String? Function() getCurrentUserId,
    required bool Function() hasActiveToken,
    void Function(String localId, SosTriggerResult result)? onSosSynced,
    VoidCallback? onReconnected,
  }) async {
    _emitStatus();
  }

  @override
  Future<void> cacheSanctuaries(List<CachedSanctuary> sanctuaries) async {
    _sanctuaries = List<CachedSanctuary>.from(sanctuaries);
  }

  @override
  Future<List<CachedSanctuary>> getCachedSanctuaries() async {
    return _sanctuaries.where((s) => s.isActive).toList();
  }

  @override
  Future<void> enqueuePendingSos({
    required String localId,
    String? userId,
    double? latitude,
    double? longitude,
    String locationSource = SosLocationFix.sourceLive,
    int? locationAgeSeconds,
    double? locationAccuracyM,
    String? locationCapturedAt,
    int? batteryLevel,
    bool isDuress = false,
    required String createdAt,
  }) async {
    final normalizedUser =
        (userId != null && userId.trim().isNotEmpty) ? userId.trim() : null;
    final bool hasCoords = latitude != null &&
        longitude != null &&
        !(latitude == 0.0 && longitude == 0.0) &&
        locationSource != SosLocationFix.sourceUnavailable;
    _pendingSos.removeWhere((row) => row['local_id'] == localId);
    _pendingSos.add({
      'local_id': localId,
      'user_id': normalizedUser,
      'latitude': hasCoords ? latitude : null,
      'longitude': hasCoords ? longitude : null,
      'location_source':
          hasCoords ? locationSource : SosLocationFix.sourceUnavailable,
      'location_age_seconds': hasCoords ? locationAgeSeconds : null,
      'location_accuracy_m': hasCoords ? locationAccuracyM : null,
      'location_captured_at': locationCapturedAt,
      'battery_level': batteryLevel,
      'is_duress': isDuress ? 1 : 0,
      'created_at': createdAt,
      'server_incident_id': null,
    });
    _emitStatus();
  }

  @override
  Future<void> markPendingSosDuress(String localId) async {
    for (final row in _pendingSos) {
      if (row['local_id'] == localId) {
        row['is_duress'] = 1;
      }
    }
  }

  @override
  Future<void> markLocalSosSynced(
    String localId,
    String serverIncidentId, {
    String? userId,
  }) async {
    markSyncedForTest(localId, serverIncidentId);
  }

  @override
  Future<void> recordPendingOfflineCancel({
    required String targetId,
    String? clientSosId,
    String? serverIncidentId,
    required String userId,
    required OfflineCancelProof proof,
    bool isResolveConfirmDuress = false,
  }) async {
    final effectiveClientId =
        clientSosId ?? (targetId.startsWith('OFFLINE_') ? targetId : null);
    if (proof.action == 'STOP_ALL') {
      markLocalSosCancelled(targetId);
      if (effectiveClientId != null) {
        markLocalSosCancelled(effectiveClientId);
      }
    } else if (effectiveClientId != null) {
      await markPendingSosDuress(effectiveClientId);
      endPinVerification(effectiveClientId);
    }

    _pendingCancels.removeWhere((row) => row['target_id'] == targetId);
    _pendingCancels.add({
      'target_id': targetId,
      'client_sos_id': effectiveClientId,
      'server_incident_id': serverIncidentId ?? _syncedIds[targetId],
      'user_id': userId,
      'action': isResolveConfirmDuress ? 'RESOLVE_CONFIRM_DURESS' : proof.action,
      'proof_nonce': proof.nonce,
      'proof_issued_at': proof.issuedAt,
      'proof_signature': proof.signature,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    });
    if (proof.action == 'STOP_ALL' && effectiveClientId != null) {
      await cancelPendingSosAndDeleteAudio(effectiveClientId);
    } else {
      _emitStatus();
    }
  }

  @override
  Future<List<String>> getUnsyncedDuressIncidentIds({String? userId}) async {
    final ids = <String>{};
    final cleanUid = userId?.trim();
    for (final row in _pendingCancels) {
      if (cleanUid != null && cleanUid.isNotEmpty && row['user_id'] != cleanUid) {
        continue;
      }
      if (!OfflineQueueService.isDuressCancelAction(row['action']?.toString())) {
        continue;
      }
      for (final col in const ['target_id', 'client_sos_id', 'server_incident_id']) {
        final v = row[col]?.toString().trim() ?? '';
        if (v.isNotEmpty) ids.add(v);
      }
    }
    for (final row in _pendingSos) {
      if (cleanUid != null && cleanUid.isNotEmpty && row['user_id'] != cleanUid) {
        continue;
      }
      if (((row['is_duress'] as num?) ?? 0) != 1) continue;
      for (final col in const ['local_id', 'server_incident_id']) {
        final v = row[col]?.toString().trim() ?? '';
        if (v.isNotEmpty) ids.add(v);
      }
    }
    if (ids.isNotEmpty) {
      for (final s in _activeSessions.values) {
        final loc = s.localId.trim();
        final srv = s.serverIncidentId?.trim() ?? '';
        if (ids.contains(loc) || (srv.isNotEmpty && ids.contains(srv))) {
          if (loc.isNotEmpty) ids.add(loc);
          if (srv.isNotEmpty) ids.add(srv);
        }
      }
    }
    return ids.toList();
  }

  @override
  Future<bool> hasUnsyncedDuressForTarget({
    String? incidentId,
    String? localId,
    String? userId,
  }) async {
    final ids = await getUnsyncedDuressIncidentIds(userId: userId);
    if (ids.isEmpty) return false;
    final cleanedInc = incidentId?.trim() ?? '';
    final cleanedLoc = localId?.trim() ?? '';
    if (cleanedInc.isEmpty && cleanedLoc.isEmpty) {
      return true;
    }
    return (cleanedInc.isNotEmpty && ids.contains(cleanedInc)) ||
        (cleanedLoc.isNotEmpty && ids.contains(cleanedLoc));
  }

  @override
  Future<void> cancelPendingSosAndDeleteAudio(String localId) async {
    _cancelledIds.add(localId);
    _pausedIds.remove(localId);
    final paths = _pendingAudio
        .where((row) => row['local_sos_id'] == localId)
        .map((row) => row['file_path']?.toString())
        .whereType<String>()
        .toList();
    _pendingAudio.removeWhere((row) => row['local_sos_id'] == localId);
    _pendingSos.removeWhere((row) => row['local_id'] == localId);
    for (final path in paths) {
      final f = File(path);
      if (f.existsSync()) {
        f.deleteSync();
      }
    }
    _emitStatus();
  }

  @override
  Future<void> enqueuePendingAudio({
    String? localSosId,
    String? incidentId,
    String? userId,
    required String filePath,
    required int chunkIndex,
    required String sha256Hash,
    required String recordedAt,
  }) async {
    if (localSosId != null && _cancelledIds.contains(localSosId)) {
      final f = File(filePath);
      if (f.existsSync()) f.deleteSync();
      return;
    }
    _pendingAudio.add({
      'id': _pendingAudio.length + 1,
      'local_sos_id': localSosId,
      'incident_id': incidentId,
      'user_id': userId,
      'file_path': filePath,
      'chunk_index': chunkIndex,
      'sha256_hash': sha256Hash,
      'recorded_at': recordedAt,
    });
    _emitStatus();
  }

  @override
  Future<int> flushPending({
    required String baseUrl,
    String? currentUserId,
    bool hasActiveToken = true,
    String? authTokenOverride,
    http.Client? client,
    void Function(String localId, SosTriggerResult result)? onSosSynced,
    void Function(String incidentId)? onIncidentClosedByAudio,
  }) async {
    final normalizedUser = currentUserId?.trim() ?? '';
    final effectiveAuth =
        (authTokenOverride != null && authTokenOverride.trim().isNotEmpty)
            ? authTokenOverride.trim()
            : null;
    if (normalizedUser.isEmpty || (!hasActiveToken && effectiveAuth == null)) {
      return 0;
    }
    int synced = 0;

    final pendingCopy = List<Map<String, dynamic>>.from(_pendingSos);
    for (final row in pendingCopy) {
      final localId = row['local_id'] as String;
      if (_pausedTriggerIds.contains(localId) ||
          _pausedIds.contains(localId) ||
          _cancelledIds.contains(localId)) {
        continue;
      }
      if (row['user_id'] == normalizedUser) {
        triggerFlushCalls++;
        if (client != null) {
          try {
            final res = await ApiService.triggerSos(
              rawBaseUrl: baseUrl,
              clientSosId: localId,
              latitude: (row['latitude'] as num?)?.toDouble(),
              longitude: (row['longitude'] as num?)?.toDouble(),
              locationSource:
                  (row['location_source'] as String?) ?? SosLocationFix.sourceUnavailable,
              batteryLevel: (row['battery_level'] as num?)?.toInt(),
              timestamp: row['created_at'] as String?,
              isDuress: ((row['is_duress'] as num?) ?? 0) == 1,
              authToken: effectiveAuth,
              client: client,
            );
            markSyncedForTest(localId, res.incidentId);
            final isDuressRow = ((row['is_duress'] as num?) ?? 0) == 1;
            await updateActiveSosServerId(
              localId: localId,
              serverIncidentId: res.incidentId,
              visualOtpCode: res.visualOtpCode,
              visualOtpColor: res.visualOtpColor,
              safeHavenName: res.nearestHaven?.name,
              safeHavenDistanceM: res.nearestHaven?.distanceM,
              serverLifecycleState: isDuressRow ? null : 'triggered',
            );
            onSosSynced?.call(localId, res);
            synced++;
          } catch (_) {
            break;
          }
        }
      }
    }

    if (client != null) {
      final allCancels = List<Map<String, dynamic>>.from(_pendingCancels)
          .where((r) => r['user_id'] == normalizedUser)
          .toList();
      final duressCancels = allCancels
          .where(
            (r) => OfflineQueueService.isDuressCancelAction(
              r['action']?.toString(),
            ),
          )
          .toList();
      final stopAllCancels = allCancels
          .where(
            (r) => !OfflineQueueService.isDuressCancelAction(
              r['action']?.toString(),
            ),
          )
          .toList();

      Future<bool?> flushCancelRow(Map<String, dynamic> row) async {
        final targetId = row['target_id'] as String;
        final clientSosId = row['client_sos_id'] as String?;
        final serverId = row['server_incident_id'] as String?;
        final rowAction = row['action'] as String;
        final bool isResolveConfirmDuress =
            rowAction == 'RESOLVE_CONFIRM_DURESS';
        final String action = isResolveConfirmDuress
            ? 'FAKE_CANCEL_CONTINUE_SILENTLY'
            : rowAction;
        if (action == 'FAKE_CANCEL_CONTINUE_SILENTLY' &&
            serverId == null &&
            clientSosId != null &&
            _pendingSos.any((s) => s['local_id'] == clientSosId)) {
          return null;
        }
        final proof = OfflineCancelProof(
          targetId: targetId,
          action: action,
          nonce: row['proof_nonce'] as String,
          issuedAt: row['proof_issued_at'] as String,
          signature: row['proof_signature'] as String,
        );
        try {
          if (isResolveConfirmDuress) {
            await ApiService.respondToResolveRequest(
              baseUrl: baseUrl,
              incidentId: serverId ?? targetId,
              decision: 'confirm',
              offlineProof: proof,
              authToken: effectiveAuth,
              client: client,
            );
          } else if (serverId != null && targetId == serverId) {
            await ApiService.cancelSos(
              baseUrl: baseUrl,
              incidentId: serverId,
              offlineProof: proof,
              authToken: effectiveAuth,
              client: client,
            );
          } else {
            await ApiService.cancelSosByClient(
              baseUrl: baseUrl,
              clientSosId: clientSosId ?? targetId,
              offlineProof: proof,
              authToken: effectiveAuth,
              client: client,
            );
          }
          _pendingCancels.removeWhere((c) => c['target_id'] == targetId);
          return true;
        } catch (_) {
          return false;
        }
      }

      for (final row in duressCancels) {
        final ok = await flushCancelRow(row);
        if (ok == true) {
          synced++;
        } else if (ok == false) {
          break;
        }
      }

      final audioCopy = List<Map<String, dynamic>>.from(_pendingAudio);
      for (final row in audioCopy) {
        if (row['user_id'] != normalizedUser) continue;
        final incidentId = row['incident_id'] as String?;
        final localSosId = row['local_sos_id'] as String?;
        if (incidentId == null ||
            (localSosId != null &&
                (_pausedIds.contains(localSosId) ||
                    _cancelledIds.contains(localSosId)))) {
          continue;
        }
        final filePath = row['file_path'] as String;
        final file = File(filePath);
        if (!file.existsSync()) {
          _pendingAudio.removeWhere((a) => a['id'] == row['id']);
          continue;
        }
        try {
          final uploadRes = await ApiService.uploadAudioChunk(
            rawBaseUrl: baseUrl,
            incidentId: incidentId,
            filePath: filePath,
            chunkIndex: (row['chunk_index'] as num).toInt(),
            sha256Hash: row['sha256_hash'] as String,
            recordedAt: row['recorded_at'] as String,
            fileBytes: file.readAsBytesSync(),
            authToken: effectiveAuth,
            client: client,
          );
          if (uploadRes.status == 'saved') {
            _pendingAudio.removeWhere((a) => a['id'] == row['id']);
            if (file.existsSync()) file.deleteSync();
            synced++;
          }
          if (uploadRes.incidentClosed) {
            final hasUnsynced = await hasUnsyncedDuressForTarget(
              incidentId: incidentId,
              localId: localSosId,
              userId: normalizedUser,
            );
            if (!hasUnsynced) {
              onIncidentClosedByAudio?.call(incidentId);
            }
          }
        } catch (_) {
          break;
        }
      }

      for (final row in stopAllCancels) {
        final ok = await flushCancelRow(row);
        if (ok == true) {
          synced++;
        } else if (ok == false) {
          break;
        }
      }
    }
    _emitStatus();
    return synced;
  }

  @override
  Future<List<Map<String, dynamic>>> debugDumpPendingSos() async =>
      List<Map<String, dynamic>>.from(_pendingSos);

  @override
  Future<List<Map<String, dynamic>>> debugDumpPendingAudio() async =>
      List<Map<String, dynamic>>.from(_pendingAudio);

  @override
  Future<List<Map<String, dynamic>>> debugDumpPendingCancels() async =>
      List<Map<String, dynamic>>.from(_pendingCancels);

  @override
  Future<List<Map<String, dynamic>>> debugDumpActiveSosSessions() async =>
      _activeSessions.values.map((s) => s.toDbMap()).toList();

  @override
  Future<void> close() async {}

  void _emitStatus() {
    statusNotifier.value = OfflineQueueStatus(
      pendingSosCount: _pendingSos.length,
      pendingAudioCount: _pendingAudio.length,
    );
  }
}

SosLocationFix _fixtureLocationFix([double lat = 10.0, double lon = 10.0]) {
  return SosLocationFix(
    latitude: lat,
    longitude: lon,
    source: SosLocationFix.sourceLive,
    ageSeconds: 0,
    accuracyM: 4.5,
    capturedAt: '2026-11-26T00:00:00Z',
  );
}

Future<AuthSessionService> _seedSignedInSession({
  String userId = 'STU_101',
  String token = 'tok_stu_101',
  String campusId = 'test_campus',
  String campusName = 'Test Safety Campus',
  String baseUrl = 'http://localhost:8000',
  String? offlinePinBundle,
}) async {
  final values = <String, String>{
    'asap_access_token': token,
    'asap_user_id': userId,
    'asap_role': 'student',
    'asap_campus_id': campusId,
    'asap_campus_name': campusName,
    'asap_last_known_user_id': userId,
    'asap_api_base_url': baseUrl,
  };
  if (offlinePinBundle != null) {
    values['asap_offline_pin_bundle_$userId'] = offlinePinBundle;
  }
  FlutterSecureStorage.setMockInitialValues(values);
  final session = AuthSessionService();
  await session.load();
  return session;
}

String _hexEncodeBytes(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

Map<String, dynamic> _buildTestBundleSlot({
  required String userId,
  required String capNonce,
  required String kind,
  required String pin,
  required String serverSecret,
  required int saltByte,
}) {
  final salt = List<int>.filled(16, saltByte);
  final derived = OfflinePinService.pbkdf2HmacSha256(
    password: utf8.encode(pin),
    salt: salt,
    iterations: 100,
    keyLength: 64,
  );
  final capSecret = Hmac(sha256, utf8.encode(serverSecret))
      .convert(utf8.encode('asap:offline_cap:$kind:$userId:$capNonce'))
      .bytes;
  final wrapped = Uint8List(32);
  for (int i = 0; i < 32; i++) {
    wrapped[i] = capSecret[i] ^ derived[32 + i];
  }
  return {
    'salt': _hexEncodeBytes(salt),
    'verifier': _hexEncodeBytes(derived.sublist(0, 32)),
    'wrapped_cap': _hexEncodeBytes(wrapped),
  };
}

String _buildTestOfflinePinBundle({
  String userId = 'STU_101',
  String realPin = '4821',
  String duressPin = '7395',
  String serverSecret = 'test-jwt-secret-for-offline-proof!',
  String capNonce = '11223344556677889900aabbccddeeff',
}) {
  return jsonEncode({
    'v': 1,
    'alg': 'pbkdf2_sha256',
    'iter': 100,
    'cap_nonce': capNonce,
    'real': _buildTestBundleSlot(
      userId: userId,
      capNonce: capNonce,
      kind: 'real',
      pin: realPin,
      serverSecret: serverSecret,
      saltByte: 0x1a,
    ),
    'duress': _buildTestBundleSlot(
      userId: userId,
      capNonce: capNonce,
      kind: 'duress',
      pin: duressPin,
      serverSecret: serverSecret,
      saltByte: 0x2b,
    ),
  });
}

bool _verifyTestProofSignature({
  required String userId,
  required String targetId,
  required Map<String, dynamic> proof,
  String serverSecret = 'test-jwt-secret-for-offline-proof!',
  String capNonce = '11223344556677889900aabbccddeeff',
}) {
  final action = proof['action'] as String;
  final kind = action == 'STOP_ALL' ? 'real' : 'duress';
  if (proof['target_id'] != targetId) return false;
  final capSecret = Hmac(sha256, utf8.encode(serverSecret))
      .convert(utf8.encode('asap:offline_cap:$kind:$userId:$capNonce'))
      .bytes;
  final msg = utf8.encode(
    '$userId|$targetId|$action|${proof['nonce']}|${proof['issued_at']}',
  );
  final expectedSig = Hmac(sha256, capSecret).convert(msg).toString();
  return expectedSig == proof['signature'];
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.asap.mobile_app/emergency'),
      (MethodCall call) async => null,
    );
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('ASAP home screen enters 5s countdown and can slide to cancel', (
    WidgetTester tester,
  ) async {
    final session = await _seedSignedInSession();
    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    await tester.pumpWidget(
      AsapApp(
        authSession: session,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
      ),
    );
    await tester.pumpAndSettle();

    // Idle state visible for signed-in student + unobtrusive campus pill
    expect(find.text('STU_101 — Student'), findsOneWidget);
    expect(find.text('Test Safety Campus'), findsOneWidget);
    expect(find.text('Test Connection'), findsOneWidget);
    expect(find.text('TRIGGER SOS'), findsOneWidget);
    expect(find.text('Guard / Haven Mode'), findsNothing);

    // Tap TRIGGER SOS -> enters 5s countdown state
    await tester.tap(find.text('TRIGGER SOS'));
    await tester.pump();

    expect(find.text('DISPATCHING SOS IN'), findsOneWidget);
    expect(find.text('5'), findsOneWidget);
    expect(find.text('SLIDE RIGHT TO CANCEL SOS >>>'), findsOneWidget);

    // Advance 1 second -> countdown ticks to 4
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('4'), findsOneWidget);

    // Slide right on Slider -> cancels countdown cleanly back to Idle
    final sliderFinder = find.byType(Slider);
    expect(sliderFinder, findsOneWidget);
    await tester.drag(sliderFinder, const Offset(400, 0));
    await tester.pumpAndSettle();

    expect(find.text('TRIGGER SOS'), findsOneWidget);
    expect(
      find.text('SOS cancelled safely before alert was sent.'),
      findsOneWidget,
    );
  });

  test('AudioEvidenceState formats cleanly', () {
    const state = AudioEvidenceState(
      isRecording: true,
      currentChunkIndex: 1,
      elapsedSeconds: 14,
      verifiedCount: 0,
    );
    expect(
      state.statusSummary,
      'Recording Clip #1 (14s / 30s) • Verified: 0',
    );

    const offlineState = AudioEvidenceState(
      isRecording: true,
      currentChunkIndex: 2,
      elapsedSeconds: 5,
      verifiedCount: 1,
      queuedOfflineCount: 2,
    );
    expect(
      offlineState.statusSummary,
      'Recording Clip #2 (5s / 30s) • Verified: 1 • Queued Offline: 2',
    );

    final digest = sha256.convert(utf8.encode('asap-audio-test')).toString();
    expect(digest.length, 64);
  });

  testWidgets('FullScreenVisualOtpScreen displays high-contrast code and closes',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: FullScreenVisualOtpScreen(
          incidentId: 'INC_99',
          otpColor: Color(0xFFFFBF00),
          otpCode: 'AMBER FALCON',
        ),
      ),
    );

    expect(find.text('INC_99'), findsOneWidget);
    expect(find.text('HOLD UP TO GUARD AT 10 METERS'), findsOneWidget);
    expect(find.text('AMBER FALCON'), findsOneWidget);
    expect(find.text('Close Full-Screen Beacon'), findsOneWidget);
  });

  test('IncomingGuardAlert maps payload cleanly', () {
    final alert = IncomingGuardAlert.fromMap({
      'incident_id': 'INC_77',
      'student_id': 'STU_101',
      'haven_name': '24/7 Library Desk',
      'distance_m': '116.4',
      'visual_otp_color': '#FFBF00',
      'visual_otp_code': 'AMBER FALCON',
    });

    expect(alert.incidentId, 'INC_77');
    expect(alert.visualOtpCode, 'AMBER FALCON');
    expect(alert.toMap()['haven_name'], '24/7 Library Desk');
  });

  testWidgets(
      'LoginScreen warms /health on launch, rejects guard role, logs in student, and caches campus havens',
      (WidgetTester tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final queue = _InMemoryOfflineQueueService();
    final session = AuthSessionService();

    int healthCalls = 0;
    String? campusAuthHeader;

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        healthCalls++;
        return http.Response(jsonEncode({'status': 'ASAP backend alive'}), 200);
      }
      if (request.url.path == '/api/v1/auth/login') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['user_id'] == 'GRD_01') {
          return http.Response(
            jsonEncode({
              'access_token': 'guard_tok',
              'role': 'guard',
              'user_id': 'GRD_01',
              'campus_id': 'campus_a',
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'access_token': 'student_jwt_xyz',
            'role': 'student',
            'user_id': body['user_id'],
            'campus_id': 'campus_a',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        campusAuthHeader = request.headers['Authorization'];
        return http.Response(
          jsonEncode({
            'campus_id': 'campus_a',
            'name': 'North Campus Haven',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 750.0,
            'min_radius_m': 0.0,
            'sanctuaries': [
              {
                'id': 'SANC_CACHE_1',
                'name': 'North Desk',
                'type': 'security_post',
                'latitude': 10.0005,
                'longitude': 10.0005,
                'contact_phone': '+000000000010',
                'is_active': true,
              }
            ],
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    await tester.pumpWidget(
      AsapApp(
        authSession: session,
        offlineQueue: queue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
      ),
    );
    await tester.pumpAndSettle();

    // Launch warm-up ping fired non-blockingly and LoginScreen displayed
    expect(healthCalls, greaterThanOrEqualTo(1));
    expect(find.text('ASAP STUDENT LOGIN'), findsOneWidget);

    // 1. Guard login is rejected cleanly
    await tester.enterText(
      find.byKey(const ValueKey('login_user_id_field')),
      'GRD_01',
    );
    await tester.enterText(
      find.byKey(const ValueKey('login_password_field')),
      'guard-pw',
    );
    await tester.tap(find.byKey(const ValueKey('login_submit_button')));
    await tester.pumpAndSettle();

    expect(
      find.text(
          'This app is for students only. Use ASAP Guard for guard accounts.'),
      findsOneWidget,
    );
    expect(session.isAuthenticated, isFalse);

    // 2. Student login succeeds, fetches /campus/config, displays campus, caches havens
    await tester.enterText(
      find.byKey(const ValueKey('login_user_id_field')),
      'STU_101',
    );
    await tester.enterText(
      find.byKey(const ValueKey('login_password_field')),
      'student-pw',
    );
    await tester.tap(find.byKey(const ValueKey('login_submit_button')));
    await tester.pumpAndSettle();

    expect(session.isAuthenticated, isTrue);
    expect(session.userId, 'STU_101');
    expect(session.lastKnownUserId, 'STU_101');
    expect(campusAuthHeader, 'Bearer student_jwt_xyz');
    expect(find.text('STU_101 — Student'), findsOneWidget);
    expect(find.byKey(const ValueKey('campus_name_pill')), findsOneWidget);
    expect(find.text('North Campus Haven'), findsOneWidget);

    final cached = await queue.getCachedSanctuaries();
    expect(cached.length, 1);
    expect(cached.first.id, 'SANC_CACHE_1');
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets(
      'Authenticated SOS sends real battery and Bearer header without user_id; offline PIN calls verify-pin (no 1234/9999)',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_live_101',
    );
    final queue = _InMemoryOfflineQueueService();

    Map<String, dynamic>? capturedTriggerBody;
    String? triggerAuthHeader;
    bool forceTrigger500 = false;
    final verifyPinCalls = <String>[];

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/trigger') {
        triggerAuthHeader = request.headers['Authorization'];
        capturedTriggerBody =
            jsonDecode(request.body) as Map<String, dynamic>;
        if (forceTrigger500) {
          return http.Response(jsonEncode({'detail': 'Offline sim'}), 500);
        }
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_REAL_42',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
          }),
          201,
        );
      }
      if (request.url.path == '/api/v1/auth/verify-pin') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final pin = body['pin'] as String;
        verifyPinCalls.add(pin);
        if (pin == '8241') {
          return http.Response(jsonEncode({'action': 'STOP_ALL'}), 200);
        }
        return http.Response(jsonEncode({'detail': 'Invalid PIN'}), 403);
      }
      return http.Response('Not found', 404);
    });

    await tester.pumpWidget(
      AsapApp(
        authSession: session,
        deviceStatus: DeviceStatusService(batteryReader: () async => 42),
        offlineQueue: queue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
        locationProvider: () async => _fixtureLocationFix(10.0, 10.0),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Live trigger sends real battery (42), Bearer header, and omits user_id
    await tester.tap(find.text('TRIGGER SOS'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(triggerAuthHeader, 'Bearer tok_live_101');
    expect(capturedTriggerBody, isNotNull);
    expect(capturedTriggerBody!['battery_level'], 42);
    expect(capturedTriggerBody!.containsKey('user_id'), isFalse);
    expect(find.text('INC_REAL_42'), findsOneWidget);

    // 2. Pump an independent fresh app instance where server returns 500 -> enters OFFLINE_ state,
    // then prove hardcoded 1234 fails while server verify-pin PIN 8241 succeeds.
    await queue.clearAllActiveSosSessions();
    forceTrigger500 = true;
    await tester.pumpWidget(
      AsapApp(
        key: const ValueKey('second_app_instance'),
        authSession: session,
        deviceStatus: DeviceStatusService(batteryReader: () async => 37),
        offlineQueue: queue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
        locationProvider: () async => _fixtureLocationFix(10.0, 10.0),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('TRIGGER SOS'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(find.text('Send Offline SOS via SMS'), findsOneWidget);
    final pendingRows = await queue.debugDumpPendingSos();
    expect(pendingRows.length, 1);
    expect(pendingRows.first['user_id'], 'STU_101');
    expect(pendingRows.first['battery_level'], 37);

    // Active SOS screen must NEVER render visible cancel/deactivate/stop/PIN text
    expect(find.text('Deactivate SOS (Enter PIN)'), findsNothing);
    for (final w in find.byType(Text).evaluate()) {
      final text = ((w.widget as Text).data ?? '').toLowerCase();
      expect(text, isNot(contains('cancel')));
      expect(text, isNot(contains('deactivate')));
      expect(text, isNot(contains('stop')));
      expect(text, isNot(contains('pin')));
    }

    // Open PIN dialog via 3s neutral long-press on incident status card
    final statusCard = find.byKey(const ValueKey('active_incident_status_card'));
    await tester.ensureVisible(statusCard);
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(tester.getCenter(statusCard));
    await tester.pump(const Duration(seconds: 3, milliseconds: 100));
    await gesture.up();
    await tester.pumpAndSettle();

    // Hardcoded 1234 MUST fail via /api/v1/auth/verify-pin
    await tester.enterText(find.byType(TextField).last, '1234');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(verifyPinCalls, ['1234']);
    expect(find.text('Invalid PIN'), findsOneWidget);

    // Server-accepted PIN 8241 succeeds
    await tester.enterText(find.byType(TextField).last, '8241');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(verifyPinCalls, ['1234', '8241']);
    expect(find.text('TRIGGER SOS'), findsOneWidget);
    expect(await queue.debugDumpPendingSos(), isEmpty);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets(
      'Hidden cancel: short tap & 1.5s hold do nothing, 3s long-press triggers haptic & PIN dialog with neutral semantics, unreachable/401 server keeps SOS active',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_hidden_cancel',
    );
    final queue = _InMemoryOfflineQueueService();
    final haptics = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') {
        haptics.add(call.arguments?.toString() ?? 'default');
      }
      return null;
    });

    bool serverUnreachable = false;
    bool return401OnCancel = false;
    int cancelCalls = 0;

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/trigger') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_HIDDEN_1',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
          }),
          201,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_HIDDEN_1/cancel') {
        cancelCalls++;
        if (serverUnreachable) {
          throw const SocketException('No route to host');
        }
        if (return401OnCancel) {
          return http.Response(jsonEncode({'detail': 'Expired'}), 401);
        }
        return http.Response(
          jsonEncode({'action': 'STOP_ALL', 'status': 'RESOLVED'}),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    try {
      await tester.pumpWidget(
        AsapApp(
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 50),
          offlineQueue: queue,
          audioRecorder: _FakeAudioRecorderClient(),
          httpClient: mockClient,
          locationProvider: () async => _fixtureLocationFix(10.0, 10.0),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(find.text('SOS ACTIVE'), findsOneWidget);
      expect(find.text('INC_HIDDEN_1'), findsOneWidget);

      // Verify zero occurrences of cancel/deactivate/stop/pin in active SOS text
      for (final w in find.byType(Text).evaluate()) {
        final text = ((w.widget as Text).data ?? '').toLowerCase();
        expect(text, isNot(contains('cancel')));
        expect(text, isNot(contains('deactivate')));
        expect(text, isNot(contains('stop')));
        expect(text, isNot(contains('pin')));
      }

      // Semantics on neutral status card is strictly neutral
      final statusCard =
          find.byKey(const ValueKey('active_incident_status_card'));
      final semanticsNode = tester.getSemantics(statusCard);
      expect(semanticsNode.label.toLowerCase(), contains('incident status'));
      expect(semanticsNode.label.toLowerCase(), isNot(contains('cancel')));
      expect(semanticsNode.label.toLowerCase(), isNot(contains('deactivate')));
      expect(semanticsNode.label.toLowerCase(), isNot(contains('pin')));

      // Short tap does nothing and never cancels SOS
      await tester.tap(statusCard);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('SOS ACTIVE'), findsOneWidget);

      // 1.5s hold is too short -> does nothing
      final shortHold = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(milliseconds: 1500));
      await shortHold.up();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('SOS ACTIVE'), findsOneWidget);

      // 3.0s hold fires subtle haptic tick and opens PIN dialog (and does NOT cancel by itself)
      haptics.clear();
      final longHold = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await longHold.up();
      await tester.pumpAndSettle();

      expect(haptics, contains('HapticFeedbackType.selectionClick'));
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(cancelCalls, 0);

      // Unreachable server when PIN is entered -> neutral message, never accepts PIN, SOS stays active!
      serverUnreachable = true;
      await tester.enterText(find.byType(TextField).last, '1234');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(
        find.text('Cannot reach server right now. SOS remains active.'),
        findsOneWidget,
      );
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('SOS ACTIVE'), findsOneWidget);

      // HTTP 401 while active -> stays on active SOS (never boots to Login without PIN!)
      serverUnreachable = false;
      return401OnCancel = true;
      await tester.enterText(find.byType(TextField).last, '1234');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(
        find.text('Unable to verify right now. SOS remains active.'),
        findsOneWidget,
      );
      expect(find.text('ASAP STUDENT LOGIN'), findsNothing);
      expect(find.byType(AlertDialog), findsOneWidget);

      // Dismissing dialog via Back keeps SOS active
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('SOS ACTIVE'), findsOneWidget);

      // Re-open with 3s hold and complete server cancel cleanly
      return401OnCancel = false;
      final retryHold = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await retryHold.up();
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '8241');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('TRIGGER SOS'), findsOneWidget);
    } finally {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    }
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets(
      'Offline SOS cancel with queued audio deletes .m4a + queue atomically, whereas Duress PIN keeps both queued; synced-before-submit routes to /cancel',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_offline_cancel',
    );
    final queue = _InMemoryOfflineQueueService();
    final tempDir = Directory.systemTemp.createTempSync('asap_6b_ui_');
    final preChunk = File('${tempDir.path}/pre_chunk.m4a')
      ..writeAsBytesSync(utf8.encode('prior-chunk-audio'));
    final workingRecorder = _FakeAudioRecorderClient(
      permissionGranted: true,
      createAudioFileOnStart: true,
    );

    bool triggerOffline = true;
    final verifyRequests = <String>[];
    final cancelRequests = <String>[];

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/trigger') {
        if (triggerOffline) {
          throw const SocketException('Offline during SOS');
        }
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_SHOULD_NOT_SEND',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
          }),
          201,
        );
      }
      if (request.url.path == '/api/v1/auth/verify-pin') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final pin = body['pin'] as String;
        verifyRequests.add(pin);
        if (pin == '8241') {
          return http.Response(jsonEncode({'action': 'STOP_ALL'}), 200);
        }
        if (pin == '7777') {
          return http.Response(
            jsonEncode({'action': 'FAKE_CANCEL_CONTINUE_SILENTLY'}),
            200,
          );
        }
        return http.Response(jsonEncode({'detail': 'Invalid PIN'}), 403);
      }
      if (request.url.path == '/api/v1/sos/INC_FLUSHED_2/cancel') {
        cancelRequests.add(request.url.path);
        return http.Response(
          jsonEncode({'action': 'STOP_ALL', 'status': 'RESOLVED'}),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    try {
      // Scenario A: Offline SOS + queued audio -> backend reachable -> Real PIN cleans ALL queue + files!
      await tester.pumpWidget(
        AsapApp(
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 62),
          offlineQueue: queue,
          audioRecorder: workingRecorder,
          audioDirectoryProvider: () async => tempDir,
          audioFileReader: (path) async {
            final f = File(path);
            return f.existsSync() ? f.readAsBytesSync() : null;
          },
          audioFileDeleter: (path) async {
            final f = File(path);
            if (f.existsSync()) f.deleteSync();
          },
          httpClient: mockClient,
          locationProvider: () async => _fixtureLocationFix(10.0, 10.0),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      final firstLocalId =
          (await queue.debugDumpPendingSos()).first['local_id'] as String;
      // Add a pre-queued audio chunk for this OFFLINE_ SOS + simulate 3s recording for final chunk
      await queue.enqueuePendingAudio(
        localSosId: firstLocalId,
        userId: 'STU_101',
        filePath: preChunk.path,
        chunkIndex: 1,
        sha256Hash: 'b' * 64,
        recordedAt: '2026-11-26T10:00:30Z',
      );
      expect((await queue.debugDumpPendingAudio()).length, 1);
      expect(preChunk.existsSync(), isTrue);

      await tester.pump(const Duration(seconds: 3));

      // Long-press status card for 3s, submit Real PIN 8241
      final statusCard =
          find.byKey(const ValueKey('active_incident_status_card'));
      await tester.ensureVisible(statusCard);
      await tester.pumpAndSettle();
      final hold1 = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await hold1.up();
      await tester.pumpAndSettle();

      triggerOffline = false;
      await tester.enterText(find.byType(TextField).last, '8241');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();

      expect(verifyRequests, ['8241']);
      expect(await queue.debugDumpPendingSos(), isEmpty);
      expect(await queue.debugDumpPendingAudio(), isEmpty);
      expect(preChunk.existsSync(), isFalse);
      expect(queue.statusNotifier.value.hasPending, isFalse);
      // Confirm cancelled SOS never gets flushed even after flushPending runs
      expect(
        await queue.flushPending(
          baseUrl: 'http://localhost:8000',
          currentUserId: 'STU_101',
          hasActiveToken: true,
          client: mockClient,
        ),
        0,
      );
      expect(queue.triggerFlushCalls, 0);

      // Scenario B: Offline SOS + queued audio -> Duress PIN -> BOTH SOS (is_duress=1) & audio stay queued!
      triggerOffline = true;
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      final duressLocalId =
          (await queue.debugDumpPendingSos()).first['local_id'] as String;
      final duressChunk = File('${tempDir.path}/duress_chunk.m4a')
        ..writeAsBytesSync(utf8.encode('duress-audio'));
      await queue.enqueuePendingAudio(
        localSosId: duressLocalId,
        userId: 'STU_101',
        filePath: duressChunk.path,
        chunkIndex: 1,
        sha256Hash: 'c' * 64,
        recordedAt: '2026-11-26T10:02:30Z',
      );

      final hold2 = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await hold2.up();
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).last, '7777');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();

      expect(find.text('Alert Cancelled — System Normal'), findsWidgets);
      final keptSos = await queue.debugDumpPendingSos();
      final keptAudio = await queue.debugDumpPendingAudio();
      expect(keptSos.length, 1);
      expect(keptSos.first['is_duress'], 1);
      expect(keptAudio.length, 1);
      expect(duressChunk.existsSync(), isTrue);

      // Scenario C: Dialog opened on OFFLINE_X, then background flush syncs OFFLINE_X -> INC_FLUSHED_2
      // BEFORE Confirm tapped -> dialog routes to POST /sos/INC_FLUSHED_2/cancel!
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      final raceRows = await queue.debugDumpPendingSos();
      final raceLocalId = raceRows.last['local_id'] as String;

      final hold3 = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await hold3.up();
      await tester.pumpAndSettle();

      // Background sync happens while PIN dialog is open
      queue.markSyncedForTest(raceLocalId, 'INC_FLUSHED_2');

      await tester.enterText(find.byType(TextField).last, '8241');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(cancelRequests, ['/api/v1/sos/INC_FLUSHED_2/cancel']);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets(
      'HTTP 401 redirects to LoginScreen while preserving offline queue, and emergency SOS still works logged out or expired',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'expired_tok',
    );
    final queue = _InMemoryOfflineQueueService();
    await queue.enqueuePendingSos(
      localId: 'OFFLINE_PREEXISTING',
      userId: 'STU_101',
      latitude: 10.0,
      longitude: 10.0,
      batteryLevel: 64,
      createdAt: '2026-11-26T10:00:00Z',
    );

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode({'detail': 'Expired'}), 401);
      }
      return http.Response('Not found', 404);
    });

    await tester.pumpWidget(
      AsapApp(
        authSession: session,
        deviceStatus: DeviceStatusService(batteryReader: () async => 29),
        offlineQueue: queue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
        locationProvider: () async => _fixtureLocationFix(10.0, 10.0),
      ),
    );
    await tester.pumpAndSettle();

    // 401 sent user to LoginScreen, kept lastKnownUserId, kept queued rows!
    expect(find.text('ASAP STUDENT LOGIN'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('login_pending_queue_banner')),
      findsOneWidget,
    );
    expect(session.isAuthenticated, isFalse);
    expect(session.lastKnownUserId, 'STU_101');
    expect((await queue.debugDumpPendingSos()).length, 1);

    // Token expired -> student can still tap TRIGGER EMERGENCY SOS cleanly!
    final emergencyBtn1 = find.byKey(const ValueKey('login_emergency_sos_button'));
    await tester.ensureVisible(emergencyBtn1);
    await tester.pumpAndSettle();
    await tester.tap(emergencyBtn1);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(find.text('Send Offline SOS via SMS'), findsOneWidget);
    final afterRows = await queue.debugDumpPendingSos();
    expect(afterRows.length, 2);
    expect(afterRows.last['user_id'], 'STU_101');
    expect(afterRows.last['battery_level'], 29);

    // Also verify NEVER-LOGGED-IN device (`lastKnownUserId == null`) queues with NULL owner (never UNAUTHENTICATED)
    FlutterSecureStorage.setMockInitialValues({});
    final freshSession = AuthSessionService();
    await freshSession.load();
    final freshQueue = _InMemoryOfflineQueueService();
    await tester.pumpWidget(
      AsapApp(
        key: const ValueKey('never_logged_in_app'),
        authSession: freshSession,
        deviceStatus: DeviceStatusService(batteryReader: () async => 15),
        offlineQueue: freshQueue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
        locationProvider: () async => _fixtureLocationFix(10.0, 10.0),
      ),
    );
    await tester.pumpAndSettle();

    expect(freshSession.lastKnownUserId, isNull);
    final emergencyBtn2 = find.byKey(const ValueKey('login_emergency_sos_button'));
    await tester.ensureVisible(emergencyBtn2);
    await tester.pumpAndSettle();
    await tester.tap(emergencyBtn2);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(find.text('Send Offline SOS via SMS'), findsOneWidget);
    final anonRows = await freshQueue.debugDumpPendingSos();
    expect(anonRows.length, 1);
    expect(anonRows.first['user_id'], isNull);
    expect(anonRows.first['battery_level'], 15);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets(
      'No SMS contact configured skips composer while keeping recording and offline queue, and mic failure renders Audio not recording',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_sms_test',
    );
    final queue = _InMemoryOfflineQueueService();
    final tempAudioDir = Directory.systemTemp.createTempSync('asap_audio_ui_');
    final workingRecorder = _FakeAudioRecorderClient(permissionGranted: true);
    bool smsComposerOpened = false;

    final offlineClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'detail': 'Offline sim'}), 500);
    });

    try {
      // Case 1: Working mic + NO cached sanctuaries + NO ASAP_FALLBACK_SMS_NUMBER
      await tester.pumpWidget(
        AsapApp(
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 60),
          offlineQueue: queue,
          audioRecorder: workingRecorder,
          audioDirectoryProvider: () async => tempAudioDir,
          httpClient: offlineClient,
          locationProvider: () async => _fixtureLocationFix(10.0, 10.0),
          smsLauncher: (uri) async {
            smsComposerOpened = true;
            return true;
          },
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(workingRecorder.isCurrentlyRecording, isTrue);
      expect(find.textContaining('Recording Clip #1'), findsOneWidget);
      expect((await queue.debugDumpPendingSos()).length, 1);

      final smsBtn = find.text('Send Offline SOS via SMS');
      await tester.ensureVisible(smsBtn);
      await tester.pumpAndSettle();
      await tester.tap(smsBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(smsComposerOpened, isFalse);
      expect(find.text('No SMS contact configured'), findsWidgets);
      expect(workingRecorder.isCurrentlyRecording, isTrue);
      expect((await queue.debugDumpPendingSos()).length, 1);

      // Tear down first widget tree cleanly to dispose timer/recorder
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      // Case 2: Denied mic -> SOS stays active, visible "Audio not recording" indicator displayed
      await queue.clearAllActiveSosSessions();
      final deniedRecorder = _FakeAudioRecorderClient(permissionGranted: false);
      await tester.pumpWidget(
        AsapApp(
          key: const ValueKey('denied_audio_app'),
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 55),
          offlineQueue: queue,
          audioRecorder: deniedRecorder,
          audioDirectoryProvider: () async => tempAudioDir,
          httpClient: offlineClient,
          locationProvider: () async => _fixtureLocationFix(10.0, 10.0),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(find.text('Send Offline SOS via SMS'), findsOneWidget);
      expect(find.byKey(const ValueKey('audio_status_strip')), findsOneWidget);
      expect(find.text('Audio not recording'), findsOneWidget);
      expect(
        find.text('Audio not recording — Microphone permission denied'),
        findsOneWidget,
      );
      expect((await queue.debugDumpPendingSos()).length, 2);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempAudioDir.existsSync()) {
        tempAudioDir.deleteSync(recursive: true);
      }
    }
  }, timeout: const Timeout(Duration(seconds: 15)));

  test(
      'AudioEvidenceService surfaces permission and start errors as Audio not recording and never suppresses dispose failures',
      () async {
    final queue = _InMemoryOfflineQueueService();
    final tempDir = Directory.systemTemp.createTempSync('asap_audio_unit_');
    try {
      final failingPermRecorder = _FakeAudioRecorderClient(
        throwOnPermission: true,
        throwOnDispose: true,
      );
      final service = AudioEvidenceService(
        offlineQueue: queue,
        recorder: failingPermRecorder,
        directoryProvider: () async => tempDir,
      );

      AudioEvidenceState? lastState;
      await service.start(
        baseUrl: 'http://localhost:8000',
        incidentId: 'INC_ERR_1',
        onStatusChanged: (state) => lastState = state,
      );

      expect(lastState, isNotNull);
      expect(lastState!.isRecording, isFalse);
      expect(lastState!.hasRecordingFailure, isTrue);
      expect(
        lastState!.statusSummary,
        'Audio not recording — Microphone permission error',
      );

      await expectLater(
        service.dispose(),
        throwsA(isA<PlatformException>()),
      );

      final failingStartRecorder = _FakeAudioRecorderClient(
        permissionGranted: true,
        throwOnStart: true,
      );
      final startFailService = AudioEvidenceService(
        offlineQueue: queue,
        recorder: failingStartRecorder,
        directoryProvider: () async => tempDir,
      );
      AudioEvidenceState? startErrState;
      await startFailService.start(
        baseUrl: 'http://localhost:8000',
        incidentId: 'INC_ERR_2',
        onStatusChanged: (state) => startErrState = state,
      );
      expect(startErrState?.isRecording, isFalse);
      expect(startErrState?.hasRecordingFailure, isTrue);
      expect(
        startErrState?.statusSummary,
        'Audio not recording — Recorder unavailable',
      );
      await startFailService.dispose();
    } finally {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });

  test(
      'OfflineQueueService isolates queued SOS/audio per user_id, ignores NULL owners, and omits user_id on flush',
      () async {
    final tempDir = Directory.systemTemp.createTempSync('asap_offline_test_');
    final audio101 = File('${tempDir.path}/chunk_101.m4a');
    final audio102 = File('${tempDir.path}/chunk_102.m4a');
    final audioAnon = File('${tempDir.path}/chunk_anon.m4a');
    final payloadBytes = utf8.encode('fake-m4a-audio-payload');
    await audio101.writeAsBytes(payloadBytes);
    await audio102.writeAsBytes(payloadBytes);
    await audioAnon.writeAsBytes(payloadBytes);
    final hash = sha256.convert(payloadBytes).toString();

    final queue = OfflineQueueService(
      dbPathOverride: '${tempDir.path}/asap_offline_test.db',
    );

    try {
      await queue.init();
      expect(await queue.getCachedSanctuaries(), isEmpty);

      await queue.enqueuePendingSos(
        localId: 'OFFLINE_101',
        userId: 'STU_101',
        latitude: 10.0,
        longitude: 10.0,
        batteryLevel: 51,
        isDuress: true,
        createdAt: '2026-11-26T10:00:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_101',
        filePath: audio101.path,
        chunkIndex: 0,
        sha256Hash: hash,
        recordedAt: '2026-11-26T10:00:30Z',
      );

      await queue.enqueuePendingSos(
        localId: 'OFFLINE_102',
        userId: 'STU_102',
        latitude: 10.1,
        longitude: 10.1,
        batteryLevel: 77,
        isDuress: false,
        createdAt: '2026-11-26T10:01:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_102',
        filePath: audio102.path,
        chunkIndex: 0,
        sha256Hash: hash,
        recordedAt: '2026-11-26T10:01:30Z',
      );

      await queue.enqueuePendingSos(
        localId: 'OFFLINE_ANON',
        userId: null,
        latitude: 10.2,
        longitude: 10.2,
        batteryLevel: 19,
        isDuress: false,
        createdAt: '2026-11-26T10:02:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_ANON',
        filePath: audioAnon.path,
        chunkIndex: 0,
        sha256Hash: hash,
        recordedAt: '2026-11-26T10:02:30Z',
      );

      final flushedBatteries = <int?>[];
      final mockClient = MockClient((http.Request request) async {
        if (request.url.path == '/api/v1/sos/trigger') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body.containsKey('user_id'), isFalse);
          flushedBatteries.add(body['battery_level'] as int?);
          final incId =
              flushedBatteries.length == 1 ? 'INC_SYNC_102' : 'INC_SYNC_101';
          return http.Response(
            jsonEncode({
              'incident_id': incId,
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
            }),
            201,
          );
        }
        if (request.url.path.endsWith('/audio')) {
          return http.Response(
            jsonEncode({
              'status': 'saved',
              'incident_id': request.url.pathSegments[3],
              'chunk_index': 0,
              'storage_path': 'chunk_0.m4a',
              'hash_verified': true,
            }),
            200,
          );
        }
        return http.Response('Not found', 404);
      });

      // Logged out or no user -> nothing flushes
      expect(
        await queue.flushPending(
          baseUrl: 'http://localhost:8000',
          currentUserId: null,
          hasActiveToken: false,
          client: mockClient,
        ),
        0,
      );

      // Flush as STU_102 -> syncs ONLY OFFLINE_102 + audio102; leaves STU_101 & NULL untouched
      final count102 = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_102',
        hasActiveToken: true,
        client: mockClient,
      );
      expect(count102, 2);
      expect(flushedBatteries, [77]);
      expect(await audio102.exists(), isFalse);
      expect(await audio101.exists(), isTrue);
      expect(await audioAnon.exists(), isTrue);

      var remainingSos = await queue.debugDumpPendingSos();
      expect(
        remainingSos.map((r) => r['local_id']).toList(),
        ['OFFLINE_101', 'OFFLINE_ANON'],
      );

      // Flush as STU_101 -> syncs ONLY OFFLINE_101 + audio101; leaves NULL row untouched!
      final count101 = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: mockClient,
      );
      expect(count101, 2);
      expect(flushedBatteries, [77, 51]);
      expect(await audio101.exists(), isFalse);
      expect(await audioAnon.exists(), isTrue);

      remainingSos = await queue.debugDumpPendingSos();
      expect(remainingSos.length, 1);
      expect(remainingSos.first['local_id'], 'OFFLINE_ANON');
      expect(remainingSos.first['user_id'], isNull);
    } finally {
      await queue.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });

  test(
      'OfflineQueueService v1 -> v2 migration preserves queued rows non-destructively and backfills audio user_id',
      () async {
    final tempDir = Directory.systemTemp.createTempSync('asap_mig_test_');
    final dbPath = '${tempDir.path}/legacy_v1.db';

    // Create a genuine v1 schema database with pre-existing queued rows
    final legacyDb = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE cached_sanctuaries (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            type TEXT NOT NULL,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            contact_phone TEXT,
            is_active INTEGER NOT NULL DEFAULT 1
          )
        ''');
        await db.execute('''
          CREATE TABLE pending_sos (
            local_id TEXT PRIMARY KEY,
            user_id TEXT NOT NULL,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            battery_level INTEGER NOT NULL,
            is_duress INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL,
            server_incident_id TEXT
          )
        ''');
        await db.execute('''
          CREATE TABLE pending_audio (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            local_sos_id TEXT,
            incident_id TEXT,
            file_path TEXT NOT NULL,
            chunk_index INTEGER NOT NULL,
            sha256_hash TEXT NOT NULL,
            recorded_at TEXT NOT NULL
          )
        ''');
      },
    );

    await legacyDb.insert('pending_sos', {
      'local_id': 'LEGACY_101',
      'user_id': 'STU_101',
      'latitude': 10.0,
      'longitude': 10.0,
      'battery_level': 65,
      'is_duress': 0,
      'created_at': '2026-11-20T09:00:00Z',
      'server_incident_id': null,
    });
    await legacyDb.insert('pending_sos', {
      'local_id': 'LEGACY_102',
      'user_id': 'STU_102',
      'latitude': 10.1,
      'longitude': 10.1,
      'battery_level': 70,
      'is_duress': 1,
      'created_at': '2026-11-20T09:05:00Z',
      'server_incident_id': null,
    });
    await legacyDb.insert('pending_audio', {
      'local_sos_id': 'LEGACY_101',
      'incident_id': null,
      'file_path': '${tempDir.path}/legacy_chunk.m4a',
      'chunk_index': 1,
      'sha256_hash': 'a' * 64,
      'recorded_at': '2026-11-20T09:00:30Z',
    });
    await legacyDb.close();

    // Open with OfflineQueueService (upgrades v1 -> v2)
    final migratedQueue = OfflineQueueService(dbPathOverride: dbPath);
    try {
      await migratedQueue.init();
      final sosRows = await migratedQueue.debugDumpPendingSos();
      expect(sosRows.length, 2);
      expect(sosRows.map((r) => r['local_id']).toList(), [
        'LEGACY_101',
        'LEGACY_102',
      ]);
      expect(sosRows.first['battery_level'], 65);

      final audioRows = await migratedQueue.debugDumpPendingAudio();
      expect(audioRows.length, 1);
      expect(audioRows.first['user_id'], 'STU_101');
    } finally {
      await migratedQueue.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });

  test(
      'Real SQLite OfflineQueueService: atomic offline-cancel with audio, duress preservation, and flush/cancel race exclusion',
      () async {
    final tempDir = Directory.systemTemp.createTempSync('asap_6b_sqlite_');
    final dbPath = '${tempDir.path}/race_and_cancel.db';
    final queue = OfflineQueueService(dbPathOverride: dbPath);

    final cancelFile1 = File('${tempDir.path}/c1.m4a')
      ..writeAsBytesSync(utf8.encode('clip1'));
    final cancelFile2 = File('${tempDir.path}/c2.m4a')
      ..writeAsBytesSync(utf8.encode('clip2'));
    final lateFile = File('${tempDir.path}/late.m4a')
      ..writeAsBytesSync(utf8.encode('late'));
    final duressFile = File('${tempDir.path}/duress.m4a')
      ..writeAsBytesSync(utf8.encode('duress'));
    final otherUserFile = File('${tempDir.path}/other.m4a')
      ..writeAsBytesSync(utf8.encode('other'));

    try {
      await queue.init();

      // 1. Sequence 1: OFFLINE_CANCEL has 2 queued audio files + other user's SOS is preserved
      await queue.enqueuePendingSos(
        localId: 'OFFLINE_CANCEL',
        userId: 'STU_101',
        latitude: 10.0,
        longitude: 10.0,
        batteryLevel: 44,
        createdAt: '2026-11-26T10:00:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_CANCEL',
        filePath: cancelFile1.path,
        chunkIndex: 1,
        sha256Hash: '1' * 64,
        recordedAt: '2026-11-26T10:00:30Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_CANCEL',
        filePath: cancelFile2.path,
        chunkIndex: 2,
        sha256Hash: '2' * 64,
        recordedAt: '2026-11-26T10:01:00Z',
      );
      await queue.enqueuePendingSos(
        localId: 'OFFLINE_OTHER',
        userId: 'STU_102',
        latitude: 10.1,
        longitude: 10.1,
        batteryLevel: 80,
        createdAt: '2026-11-26T10:02:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_OTHER',
        filePath: otherUserFile.path,
        chunkIndex: 1,
        sha256Hash: '3' * 64,
        recordedAt: '2026-11-26T10:02:30Z',
      );

      expect(queue.statusNotifier.value.pendingSosCount, 2);
      expect(queue.statusNotifier.value.pendingAudioCount, 3);

      // Concurrent race guard: hold OFFLINE_CANCEL while verifying PIN, flushPending must skip it!
      expect(await queue.beginPinVerification('OFFLINE_CANCEL'), isNull);
      final triggerCallsWhileHeld = <String>[];
      final holdMockClient = MockClient((req) async {
        triggerCallsWhileHeld.add(req.url.path);
        return http.Response('unexpected trigger', 500);
      });
      final syncedDuringHold = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: holdMockClient,
      );
      expect(syncedDuringHold, 0);
      expect(triggerCallsWhileHeld, isEmpty);

      // Atomic cleanup deletes pending_sos, pending_audio, and both .m4a files on disk!
      await queue.cancelPendingSosAndDeleteAudio('OFFLINE_CANCEL');
      expect(cancelFile1.existsSync(), isFalse);
      expect(cancelFile2.existsSync(), isFalse);
      expect(otherUserFile.existsSync(), isTrue);
      expect(queue.statusNotifier.value.pendingSosCount, 1);
      expect(queue.statusNotifier.value.pendingAudioCount, 1);

      // Late audio chunk for cancelled OFFLINE_CANCEL is dropped and its file deleted!
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_CANCEL',
        filePath: lateFile.path,
        chunkIndex: 3,
        sha256Hash: '4' * 64,
        recordedAt: '2026-11-26T10:01:30Z',
      );
      expect(lateFile.existsSync(), isFalse);
      expect(queue.statusNotifier.value.pendingAudioCount, 1);

      // 2. Sequence 3: Duress PIN keeps SOS (is_duress=1) + .m4a queued and flushes after release
      await queue.enqueuePendingSos(
        localId: 'OFFLINE_DURESS',
        userId: 'STU_101',
        latitude: 10.2,
        longitude: 10.2,
        batteryLevel: 33,
        createdAt: '2026-11-26T10:05:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_DURESS',
        filePath: duressFile.path,
        chunkIndex: 1,
        sha256Hash: sha256.convert(utf8.encode('duress')).toString(),
        recordedAt: '2026-11-26T10:05:30Z',
      );

      expect(await queue.beginPinVerification('OFFLINE_DURESS'), isNull);
      await queue.markPendingSosDuress('OFFLINE_DURESS');
      queue.endPinVerification('OFFLINE_DURESS');

      expect(duressFile.existsSync(), isTrue);
      expect(
        (await queue.debugDumpPendingSos())
            .firstWhere((r) => r['local_id'] == 'OFFLINE_DURESS')['is_duress'],
        1,
      );

      bool duressTriggered = false;
      bool duressAudioUploaded = false;
      final duressClient = MockClient((req) async {
        if (req.url.path == '/api/v1/sos/trigger') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          duressTriggered = body['is_duress'] == true;
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_DUR_SYNC',
              'status': 'DURESS_ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
            }),
            201,
          );
        }
        if (req.url.path == '/api/v1/sos/INC_DUR_SYNC/audio') {
          duressAudioUploaded = true;
          return http.Response(
            jsonEncode({
              'status': 'saved',
              'incident_id': 'INC_DUR_SYNC',
              'chunk_index': 1,
              'storage_path': 'dur.m4a',
              'hash_verified': true,
            }),
            200,
          );
        }
        return http.Response('Not found', 404);
      });

      final flushedDuress = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: duressClient,
      );
      expect(flushedDuress, 2);
      expect(duressTriggered, isTrue);
      expect(duressAudioUploaded, isTrue);

      // 3. Sequence 2b: In-flight trigger already sending when beginPinVerification runs
      // -> beginPinVerification waits for the trigger and returns the server incident_id!
      await queue.enqueuePendingSos(
        localId: 'OFFLINE_INFLIGHT',
        userId: 'STU_101',
        latitude: 10.3,
        longitude: 10.3,
        batteryLevel: 25,
        createdAt: '2026-11-26T10:10:00Z',
      );
      final triggerStarted = Completer<void>();
      final releaseTrigger = Completer<void>();
      final inFlightClient = MockClient((req) async {
        if (req.url.path == '/api/v1/sos/trigger') {
          if (!triggerStarted.isCompleted) triggerStarted.complete();
          await releaseTrigger.future;
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_INFLIGHT_77',
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
            }),
            201,
          );
        }
        return http.Response('Not found', 404);
      });

      final flushFuture = queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: inFlightClient,
      );
      await triggerStarted.future;

      final pinFuture = queue.beginPinVerification('OFFLINE_INFLIGHT');
      releaseTrigger.complete();

      final resolvedServerId = await pinFuture;
      await flushFuture;
      expect(resolvedServerId, 'INC_INFLIGHT_77');
    } finally {
      await queue.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });

  test(
      'LocationService uses 5s live timeout, falls back to last_known with real age, and returns unavailable without inventing coords',
      () async {
    final nowUtc = DateTime.utc(2026, 12, 20, 6, 0, 0);
    Position makePos(double lat, double lon, DateTime ts, [double acc = 12.0]) =>
        Position(
          longitude: lon,
          latitude: lat,
          timestamp: ts,
          accuracy: acc,
          altitude: 0.0,
          altitudeAccuracy: 0.0,
          heading: 0.0,
          headingAccuracy: 0.0,
          speed: 0.0,
          speedAccuracy: 0.0,
        );

    expect(LocationService.liveTimeout, const Duration(seconds: 5));

    // 1. Live GPS within timeout
    LocationSettings? capturedSettings;
    final liveFix = await LocationService.getCurrentLocation(
      isLocationServiceEnabled: () async => true,
      checkPermission: () async => LocationPermission.whileInUse,
      getCurrentPosition: (settings) async {
        capturedSettings = settings;
        return makePos(
          26.7841,
          80.9920,
          nowUtc.subtract(const Duration(seconds: 2)),
          5.2,
        );
      },
      nowProvider: () => nowUtc,
    );
    expect(capturedSettings?.timeLimit, const Duration(seconds: 5));
    expect(liveFix.source, SosLocationFix.sourceLive);
    expect(liveFix.latitude, 26.7841);
    expect(liveFix.longitude, 80.9920);
    expect(liveFix.ageSeconds, 2);
    expect(liveFix.accuracyM, 5.2);

    // 2. Timeout -> falls back to last_known with real age
    final lastKnownFix = await LocationService.getCurrentLocation(
      isLocationServiceEnabled: () async => true,
      checkPermission: () async => LocationPermission.whileInUse,
      getCurrentPosition: (_) => Future<Position>.error(TimeoutException('slow gps')),
      getLastKnownPosition: () async => makePos(
        26.7840,
        80.9919,
        nowUtc.subtract(const Duration(seconds: 185)),
        28.4,
      ),
      nowProvider: () => nowUtc,
    );
    expect(lastKnownFix.source, SosLocationFix.sourceLastKnown);
    expect(lastKnownFix.latitude, 26.7840);
    expect(lastKnownFix.longitude, 80.9919);
    expect(lastKnownFix.ageSeconds, 185);
    expect(lastKnownFix.accuracyM, 28.4);

    // 3. Disabled GPS -> unavailable without calling lastKnown or throwing
    bool lastKnownCalledWhenDisabled = false;
    final disabledFix = await LocationService.getCurrentLocation(
      isLocationServiceEnabled: () async => false,
      getLastKnownPosition: () async {
        lastKnownCalledWhenDisabled = true;
        return makePos(26.7840, 80.9919, nowUtc);
      },
      nowProvider: () => nowUtc,
    );
    expect(lastKnownCalledWhenDisabled, isFalse);
    expect(disabledFix.isUnavailable, isTrue);
    expect(disabledFix.source, SosLocationFix.sourceUnavailable);
    expect(disabledFix.latitude, isNull);
    expect(disabledFix.longitude, isNull);

    // 4. Denied permission -> unavailable
    final deniedFix = await LocationService.getCurrentLocation(
      isLocationServiceEnabled: () async => true,
      checkPermission: () async => LocationPermission.denied,
      requestPermission: () async => LocationPermission.denied,
      nowProvider: () => nowUtc,
    );
    expect(deniedFix.isUnavailable, isTrue);
    expect(deniedFix.latitude, isNull);

    // 5. Timeout + null or (0,0) lastKnown -> unavailable (never (0, 0))
    final nullIslandFix = await LocationService.getCurrentLocation(
      isLocationServiceEnabled: () async => true,
      checkPermission: () async => LocationPermission.always,
      getCurrentPosition: (_) => Future<Position>.error(TimeoutException('timeout')),
      getLastKnownPosition: () async => makePos(0.0, 0.0, nowUtc),
      nowProvider: () => nowUtc,
    );
    expect(nullIslandFix.isUnavailable, isTrue);
    expect(nullIslandFix.latitude, isNull);
    expect(nullIslandFix.longitude, isNull);
  });

  testWidgets(
      'Unavailable GPS STILL triggers SOS, keeps recording audio, omits (0,0) in API/SMS, and displays honest unavailable status',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_unavail_loc',
    );
    final queue = _InMemoryOfflineQueueService();
    final tempDir = Directory.systemTemp.createTempSync('asap_unavail_ui_');
    final recorder = _FakeAudioRecorderClient(permissionGranted: true);
    final smsUris = <Uri>[];
    final sentApiBodies = <Map<String, dynamic>>[];
    bool offlineTriggerMode = false;

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [
              {
                'id': 'SANC_01',
                'name': 'Gate 1',
                'type': 'security_post',
                'latitude': 10.0005,
                'longitude': 10.0005,
                'contact_phone': '+000000000001',
                'is_active': true,
              }
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/trigger') {
        sentApiBodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        if (offlineTriggerMode) {
          throw const SocketException('Offline sim');
        }
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_UNAVAIL_1',
            'status': 'ACTIVE',
            'location_status': 'unavailable',
            'location_age_seconds': null,
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
            'nearest_haven': null,
          }),
          201,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_UNAVAIL_1/cancel') {
        return http.Response(
          jsonEncode({'action': 'STOP_ALL', 'status': 'RESOLVED'}),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    try {
      await tester.pumpWidget(
        AsapApp(
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 58),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempDir,
          audioFileReader: (path) async {
            final f = File(path);
            return f.existsSync() ? f.readAsBytesSync() : null;
          },
          audioFileDeleter: (path) async {
            final f = File(path);
            if (f.existsSync()) f.deleteSync();
          },
          httpClient: mockClient,
          locationProvider: () async => const SosLocationFix(
            latitude: null,
            longitude: null,
            source: SosLocationFix.sourceUnavailable,
            capturedAt: '2026-12-20T06:00:00Z',
          ),
          smsLauncher: (uri) async {
            smsUris.add(uri);
            return true;
          },
          smsFallbackPhone: '+000000000999',
        ),
      );
      await tester.pumpAndSettle();

      // Cached sanctuary should still NOT produce a nearest haven when GPS is unavailable
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(sentApiBodies.length, 1);
      expect(sentApiBodies.first['location_source'], 'unavailable');
      expect(sentApiBodies.first.containsKey('latitude'), isFalse);
      expect(sentApiBodies.first.containsKey('longitude'), isFalse);
      expect(find.text('INC_UNAVAIL_1'), findsOneWidget);
      expect(find.text('Location unavailable'), findsOneWidget);
      expect(recorder.isCurrentlyRecording, isTrue);

      // Cancel live alert cleanly via 3s hold, then trigger OFFLINE with unavailable GPS
      final statusCard =
          find.byKey(const ValueKey('active_incident_status_card'));
      await tester.ensureVisible(statusCard);
      await tester.pumpAndSettle();
      final hold = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await hold.up();
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '8241');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();

      offlineTriggerMode = true;
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(find.text('Location unavailable'), findsOneWidget);
      expect(find.textContaining('Recording Clip #1'), findsOneWidget);
      final pending = await queue.debugDumpPendingSos();
      expect(pending.length, 1);
      expect(pending.first['latitude'], isNull);
      expect(pending.first['longitude'], isNull);
      expect(pending.first['location_source'], 'unavailable');

      // Tapping SMS fallback with unavailable GPS opens SMS saying "location unavailable" (never 0.000000)
      final smsBtn = find.text('Send Offline SOS via SMS');
      await tester.ensureVisible(smsBtn);
      await tester.pumpAndSettle();
      await tester.tap(smsBtn);
      await tester.pumpAndSettle();
      expect(smsUris.length, 1);
      expect(smsUris.first.path, '+000000000999');
      expect(smsUris.first.queryParameters['body'], contains('location unavailable'));
      expect(smsUris.first.queryParameters['body'], isNot(contains('0.000000')));

      // Also verify last_known offline SMS formatting & UI display
      await tester.pumpWidget(
        AsapApp(
          key: const ValueKey('last_known_offline_app'),
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 52),
          offlineQueue: _InMemoryOfflineQueueService(),
          audioRecorder: _FakeAudioRecorderClient(permissionGranted: true),
          audioDirectoryProvider: () async => tempDir,
          audioFileReader: (path) async {
            final f = File(path);
            return f.existsSync() ? f.readAsBytesSync() : null;
          },
          audioFileDeleter: (path) async {
            final f = File(path);
            if (f.existsSync()) f.deleteSync();
          },
          httpClient: mockClient,
          locationProvider: () async => const SosLocationFix(
            latitude: 26.784114,
            longitude: 80.992029,
            source: SosLocationFix.sourceLastKnown,
            ageSeconds: 95,
            accuracyM: 22.0,
            capturedAt: '2026-12-20T05:58:25Z',
          ),
          smsLauncher: (uri) async {
            smsUris.add(uri);
            return true;
          },
          smsFallbackPhone: '+000000000999',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(find.textContaining('Last-known GPS (95s old)'), findsOneWidget);
      final smsBtnLast = find.text('Send Offline SOS via SMS');
      await tester.ensureVisible(smsBtnLast);
      await tester.pumpAndSettle();
      await tester.tap(smsBtnLast);
      await tester.pumpAndSettle();
      expect(smsUris.length, 2);
      expect(smsUris.last.queryParameters['body'], contains('last-known, 95s old'));
      expect(smsUris.last.queryParameters['body'], contains('26.784114,80.992029'));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  }, timeout: const Timeout(Duration(seconds: 15)));

  test(
      'Real SQLite OfflineQueueService v2 -> v3 migration preserves queued rows, rejects (0,0), stores source/age/accuracy/capturedAt, and flushes nullable unavailable SOS',
      () async {
    final tempDir = Directory.systemTemp.createTempSync('asap_mig3_test_');
    final dbPath = '${tempDir.path}/legacy_v2.db';

    // Create a v2 database with existing rows (one real coord, one bad 0,0)
    final v2Db = await openDatabase(
      dbPath,
      version: 2,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE cached_sanctuaries (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            type TEXT NOT NULL,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            contact_phone TEXT,
            is_active INTEGER NOT NULL DEFAULT 1
          )
        ''');
        await db.execute('''
          CREATE TABLE pending_sos (
            local_id TEXT PRIMARY KEY,
            user_id TEXT,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            battery_level INTEGER,
            is_duress INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL,
            server_incident_id TEXT
          )
        ''');
        await db.execute('''
          CREATE TABLE pending_audio (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            local_sos_id TEXT,
            incident_id TEXT,
            user_id TEXT,
            file_path TEXT NOT NULL,
            chunk_index INTEGER NOT NULL,
            sha256_hash TEXT NOT NULL,
            recorded_at TEXT NOT NULL
          )
        ''');
      },
    );

    await v2Db.insert('pending_sos', {
      'local_id': 'V2_KEEP',
      'user_id': 'STU_101',
      'latitude': 26.7841,
      'longitude': 80.9920,
      'battery_level': 65,
      'is_duress': 0,
      'created_at': '2026-12-19T09:00:00Z',
      'server_incident_id': null,
    });
    await v2Db.insert('pending_sos', {
      'local_id': 'V2_ZERO',
      'user_id': 'STU_101',
      'latitude': 0.0,
      'longitude': 0.0,
      'battery_level': 55,
      'is_duress': 0,
      'created_at': '2026-12-19T09:01:00Z',
      'server_incident_id': null,
    });
    await v2Db.close();

    final fixedFlushClock = DateTime.utc(2026, 12, 20, 6, 3, 0);
    final queue = OfflineQueueService(
      dbPathOverride: dbPath,
      nowProvider: () => fixedFlushClock,
    );

    try {
      await queue.init();
      final migratedRows = await queue.debugDumpPendingSos();
      expect(migratedRows.length, 2);
      final keepRow = migratedRows.firstWhere((r) => r['local_id'] == 'V2_KEEP');
      expect(keepRow['latitude'], 26.7841);
      expect(keepRow['location_source'], 'last_known');
      expect(keepRow['location_captured_at'], '2026-12-19T09:00:00Z');
      final zeroRow = migratedRows.firstWhere((r) => r['local_id'] == 'V2_ZERO');
      expect(zeroRow['latitude'], isNull);
      expect(zeroRow['longitude'], isNull);
      expect(zeroRow['location_source'], 'unavailable');
      expect(zeroRow['location_captured_at'], isNull);

      // Enqueue new v3 unavailable SOS and live SOS captured 120s before fixedFlushClock
      await queue.enqueuePendingSos(
        localId: 'V3_UNAVAIL',
        userId: 'STU_202',
        latitude: null,
        longitude: null,
        locationSource: SosLocationFix.sourceUnavailable,
        batteryLevel: 30,
        createdAt: '2026-12-20T06:00:00Z',
      );
      await queue.enqueuePendingSos(
        localId: 'V3_AGED_LIVE',
        userId: 'STU_202',
        latitude: 26.7850,
        longitude: 80.9925,
        locationSource: SosLocationFix.sourceLive,
        locationAgeSeconds: 0,
        locationAccuracyM: 8.5,
        locationCapturedAt: '2026-12-20T06:01:00Z',
        batteryLevel: 72,
        createdAt: '2026-12-20T06:01:00Z',
      );

      final flushedPayloads = <Map<String, dynamic>>[];
      final mockClient = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        flushedPayloads.add(body);
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_FLUSH_${flushedPayloads.length}',
            'status': 'ACTIVE',
            'location_status': body.containsKey('latitude') ? 'stale' : 'unavailable',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
          }),
          201,
        );
      });

      final count = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_202',
        hasActiveToken: true,
        client: mockClient,
      );
      expect(count, 2);
      expect(flushedPayloads.length, 2);

      final unavailSent = flushedPayloads
          .firstWhere((b) => b['location_source'] == 'unavailable');
      expect(unavailSent.containsKey('latitude'), isFalse);
      expect(unavailSent.containsKey('longitude'), isFalse);

      final liveTurnedAgedSent =
          flushedPayloads.firstWhere((b) => b['location_source'] == 'live');
      expect(liveTurnedAgedSent['latitude'], 26.7850);
      expect(liveTurnedAgedSent['location_accuracy_m'], 8.5);
      // Captured 120s before fixedFlushClock -> reports real 120s elapsed age on flush!
      expect(liveTurnedAgedSent['location_age_seconds'], 120);
    } finally {
      await queue.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });

  test(
      'Real SQLite OfflineQueueService + OfflinePinService: lost-response retry deduplicates, offline real cancel & offline duress persist without plaintext PIN and sync on reconnect',
      () async {
    final tempDir = Directory.systemTemp.createTempSync('asap_offline_sync_');
    final dbPath = '${tempDir.path}/offline_cancel_duress.db';
    final queue = OfflineQueueService(dbPathOverride: dbPath);
    final bundleJson = _buildTestOfflinePinBundle(
      userId: 'STU_101',
      realPin: '4821',
      duressPin: '7395',
    );
    expect(bundleJson.contains('4821'), isFalse);
    expect(bundleJson.contains('7395'), isFalse);

    final serverIncidents = <String, Map<String, dynamic>>{};
    final clientSosMap = <String, String>{};
    final tombstones = <String>{};
    int nextServerId = 1;
    bool simulateResponseLostAfterCreate = false;

    final audioRealLost = File('${tempDir.path}/lost_real.m4a')
      ..writeAsBytesSync(utf8.encode('lost-real-audio'));
    final audioDuressNew = File('${tempDir.path}/duress_new.m4a')
      ..writeAsBytesSync(utf8.encode('duress-new-audio'));

    final serverClient = MockClient((req) async {
      if (req.url.path == '/api/v1/sos/trigger') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final cid = body['client_sos_id'] as String;
        if (tombstones.contains(cid)) {
          return http.Response(
            jsonEncode({
              'incident_id': 'CANCELLED_$cid',
              'status': 'RESOLVED',
              'visual_otp_color': '#1F6F3D',
              'visual_otp_code': 'RESOLVED SAFE',
            }),
            200,
          );
        }
        final existingId = clientSosMap[cid];
        if (existingId != null) {
          final existing = serverIncidents[existingId]!;
          return http.Response(jsonEncode(existing), 200);
        }
        final incId = 'INC_SRV_${nextServerId++}';
        final record = {
          'incident_id': incId,
          'client_sos_id': cid,
          'status': (body['is_duress'] == true) ? 'DURESS_ACTIVE' : 'ACTIVE',
          'is_duress': body['is_duress'] == true,
          'visual_otp_color': '#FFBF00',
          'visual_otp_code': 'AMBER FALCON',
        };
        serverIncidents[incId] = record;
        clientSosMap[cid] = incId;
        if (simulateResponseLostAfterCreate) {
          throw const SocketException('Response lost after server persisted');
        }
        return http.Response(jsonEncode(record), 201);
      }
      if (req.url.path == '/api/v1/sos/cancel-by-client') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final cid = body['client_sos_id'] as String;
        final proof = body['offline_proof'] as Map<String, dynamic>;
        if (!_verifyTestProofSignature(userId: 'STU_101', targetId: cid, proof: proof)) {
          return http.Response(jsonEncode({'detail': 'Invalid PIN'}), 403);
        }
        final existingId = clientSosMap[cid];
        if (proof['action'] == 'STOP_ALL') {
          tombstones.add(cid);
          if (existingId != null) {
            serverIncidents[existingId]!['status'] = 'RESOLVED';
          }
          return http.Response(
            jsonEncode({'action': 'STOP_ALL', 'status': 'RESOLVED', 'incident_id': existingId}),
            200,
          );
        } else {
          // NEVER tombstone on duress!
          if (existingId != null) {
            serverIncidents[existingId]!['is_duress'] = true;
          }
          return http.Response(
            jsonEncode({
              'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
              'status': 'ACTIVE',
              'incident_id': existingId,
            }),
            200,
          );
        }
      }
      if (req.url.path.endsWith('/cancel')) {
        final incId = req.url.pathSegments[req.url.pathSegments.length - 2];
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final proof = body['offline_proof'] as Map<String, dynamic>;
        if (!_verifyTestProofSignature(userId: 'STU_101', targetId: incId, proof: proof)) {
          return http.Response(jsonEncode({'detail': 'Invalid PIN'}), 403);
        }
        if (proof['action'] == 'STOP_ALL') {
          serverIncidents[incId]!['status'] = 'RESOLVED';
          return http.Response(jsonEncode({'action': 'STOP_ALL', 'status': 'RESOLVED'}), 200);
        }
        serverIncidents[incId]!['is_duress'] = true;
        return http.Response(
          jsonEncode({'action': 'FAKE_CANCEL_CONTINUE_SILENTLY', 'status': 'ACTIVE'}),
          200,
        );
      }
      if (req.url.path.endsWith('/audio')) {
        return http.Response(
          jsonEncode({
            'status': 'saved',
            'incident_id': req.url.pathSegments[req.url.pathSegments.length - 2],
            'chunk_index': 1,
            'storage_path': 'clip.m4a',
            'hash_verified': true,
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    try {
      await queue.init();

      // A. Server receives SOS (INC_SRV_1), response is lost -> queued -> retry deduplicates via client_sos_id
      simulateResponseLostAfterCreate = true;
      await expectLater(
        () => ApiService.triggerSos(
          rawBaseUrl: 'http://localhost:8000',
          clientSosId: 'OFFLINE_DEDUP_1',
          latitude: 26.78,
          longitude: 80.99,
          client: serverClient,
        ),
        throwsA(isA<SocketException>()),
      );
      expect(serverIncidents.length, 1);
      await queue.enqueuePendingSos(
        localId: 'OFFLINE_DEDUP_1',
        userId: 'STU_101',
        latitude: 26.78,
        longitude: 80.99,
        createdAt: '2026-12-21T05:00:00Z',
      );
      simulateResponseLostAfterCreate = false;
      final retrySynced = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: serverClient,
      );
      expect(retrySynced, 1);
      expect(serverIncidents.length, 1); // No duplicate created on retry!

      // B. Offline Real Cancel when server ALREADY has INC_SRV_2 (response lost) -> persists without PIN -> syncs on reconnect
      simulateResponseLostAfterCreate = true;
      await expectLater(
        () => ApiService.triggerSos(
          rawBaseUrl: 'http://localhost:8000',
          clientSosId: 'OFFLINE_LOST_CANCEL',
          latitude: 26.78,
          longitude: 80.99,
          client: serverClient,
        ),
        throwsA(isA<SocketException>()),
      );
      simulateResponseLostAfterCreate = false;
      expect(serverIncidents['INC_SRV_2']!['status'], 'ACTIVE');
      await queue.enqueuePendingSos(
        localId: 'OFFLINE_LOST_CANCEL',
        userId: 'STU_101',
        latitude: 26.78,
        longitude: 80.99,
        createdAt: '2026-12-21T05:01:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_LOST_CANCEL',
        userId: 'STU_101',
        filePath: audioRealLost.path,
        chunkIndex: 1,
        sha256Hash: 'a' * 64,
        recordedAt: '2026-12-21T05:01:30Z',
      );

      final realProof = OfflinePinService.verifyPinAndCreateProof(
        userId: 'STU_101',
        targetId: 'OFFLINE_LOST_CANCEL',
        candidatePin: '4821',
        bundleJson: bundleJson,
      );
      expect(realProof, isNotNull);
      expect(realProof!.isStopAll, isTrue);

      await queue.recordPendingOfflineCancel(
        targetId: 'OFFLINE_LOST_CANCEL',
        clientSosId: 'OFFLINE_LOST_CANCEL',
        userId: 'STU_101',
        proof: realProof.proof,
      );
      expect(audioRealLost.existsSync(), isFalse);
      expect(await queue.debugDumpPendingSos(), isEmpty);
      final cancelsDump = await queue.debugDumpPendingCancels();
      expect(cancelsDump.length, 1);
      expect(jsonEncode(cancelsDump), isNot(contains('4821')));

      // Offline Real Cancel on an already-synced server incident INC_SRV_1 too
      final syncedRealProof = OfflinePinService.verifyPinAndCreateProof(
        userId: 'STU_101',
        targetId: 'INC_SRV_1',
        candidatePin: '4821',
        bundleJson: bundleJson,
      )!;
      await queue.recordPendingOfflineCancel(
        targetId: 'INC_SRV_1',
        serverIncidentId: 'INC_SRV_1',
        userId: 'STU_101',
        proof: syncedRealProof.proof,
      );

      // Reconnect flushes both without creating duplicates and resolves INC_SRV_1 + INC_SRV_2
      await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: serverClient,
      );
      expect(await queue.debugDumpPendingCancels(), isEmpty);
      expect(serverIncidents['INC_SRV_1']!['status'], 'RESOLVED');
      expect(serverIncidents['INC_SRV_2']!['status'], 'RESOLVED');
      expect(serverIncidents.length, 2);

      // C. Duress PIN on offline SOS NEVER sent to server -> NOT tombstoned, delivers marked duress on reconnect!
      await queue.enqueuePendingSos(
        localId: 'OFFLINE_DURESS_NEVER_SENT',
        userId: 'STU_101',
        latitude: 26.79,
        longitude: 80.99,
        createdAt: '2026-12-21T05:02:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_DURESS_NEVER_SENT',
        userId: 'STU_101',
        filePath: audioDuressNew.path,
        chunkIndex: 1,
        sha256Hash: sha256.convert(utf8.encode('duress-new-audio')).toString(),
        recordedAt: '2026-12-21T05:02:30Z',
      );
      final duressNeverSentProof = OfflinePinService.verifyPinAndCreateProof(
        userId: 'STU_101',
        targetId: 'OFFLINE_DURESS_NEVER_SENT',
        candidatePin: '7395',
        bundleJson: bundleJson,
      )!;
      await queue.recordPendingOfflineCancel(
        targetId: 'OFFLINE_DURESS_NEVER_SENT',
        clientSosId: 'OFFLINE_DURESS_NEVER_SENT',
        userId: 'STU_101',
        proof: duressNeverSentProof.proof,
      );

      // Plus Duress PIN entered offline when server ALREADY has INC_SRV_3 (response lost)
      simulateResponseLostAfterCreate = true;
      await expectLater(
        () => ApiService.triggerSos(
          rawBaseUrl: 'http://localhost:8000',
          clientSosId: 'OFFLINE_DURESS_LOST',
          latitude: 26.80,
          longitude: 80.99,
          client: serverClient,
        ),
        throwsA(isA<SocketException>()),
      );
      simulateResponseLostAfterCreate = false;
      expect(serverIncidents['INC_SRV_3']!['is_duress'], isFalse);
      await queue.enqueuePendingSos(
        localId: 'OFFLINE_DURESS_LOST',
        userId: 'STU_101',
        latitude: 26.80,
        longitude: 80.99,
        createdAt: '2026-12-21T05:03:00Z',
      );
      final duressLostProof = OfflinePinService.verifyPinAndCreateProof(
        userId: 'STU_101',
        targetId: 'OFFLINE_DURESS_LOST',
        candidatePin: '7395',
        bundleJson: bundleJson,
      )!;
      await queue.recordPendingOfflineCancel(
        targetId: 'OFFLINE_DURESS_LOST',
        clientSosId: 'OFFLINE_DURESS_LOST',
        userId: 'STU_101',
        proof: duressLostProof.proof,
      );
      expect(tombstones.contains('OFFLINE_DURESS_NEVER_SENT'), isFalse);
      expect(jsonEncode(await queue.debugDumpPendingCancels()), isNot(contains('7395')));

      // Reconnect delivers OFFLINE_DURESS_NEVER_SENT as INC_SRV_4 (is_duress: true) + audio
      // AND marks pre-existing INC_SRV_3 as is_duress: true!
      await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: serverClient,
      );
      expect(tombstones.contains('OFFLINE_DURESS_NEVER_SENT'), isFalse);
      expect(await queue.debugDumpPendingSos(), isEmpty);
      expect(await queue.debugDumpPendingCancels(), isEmpty);
      expect(serverIncidents['INC_SRV_3']!['is_duress'], isTrue);
      expect(serverIncidents['INC_SRV_4']!['is_duress'], isTrue);
      expect(serverIncidents['INC_SRV_4']!['status'], 'DURESS_ACTIVE');
    } finally {
      await queue.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });

  testWidgets(
      'Offline real cancel and duress screens look identical, store zero plaintext PIN, and reconcile with server on reconnect',
      (WidgetTester tester) async {
    final bundleJson = _buildTestOfflinePinBundle(
      userId: 'STU_101',
      realPin: '4821',
      duressPin: '7395',
    );
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_offline_ui',
      offlinePinBundle: bundleJson,
    );
    final queue = _InMemoryOfflineQueueService();
    final tempDir = Directory.systemTemp.createTempSync('asap_offline_ui_');
    final recorder = _FakeAudioRecorderClient(
      permissionGranted: true,
      createAudioFileOnStart: true,
    );

    bool offlineMode = false;
    bool loseTriggerResponse = true;
    final serverIncidents = <String, Map<String, dynamic>>{};
    final clientSosMap = <String, String>{};
    int nextId = 1;

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      if (offlineMode) {
        throw const SocketException('Device offline');
      }
      if (request.url.path == '/api/v1/sos/trigger') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final cid = body['client_sos_id'] as String;
        final existingId = clientSosMap[cid];
        if (existingId != null) {
          return http.Response(jsonEncode(serverIncidents[existingId]!), 200);
        }
        final incId = 'INC_UI_${nextId++}';
        final rec = {
          'incident_id': incId,
          'client_sos_id': cid,
          'status': (body['is_duress'] == true) ? 'DURESS_ACTIVE' : 'ACTIVE',
          'is_duress': body['is_duress'] == true,
          'visual_otp_color': '#FFBF00',
          'visual_otp_code': 'AMBER FALCON',
        };
        serverIncidents[incId] = rec;
        clientSosMap[cid] = incId;
        if (loseTriggerResponse) {
          throw const SocketException('Trigger timeout after server save');
        }
        return http.Response(jsonEncode(rec), 201);
      }
      if (request.url.path == '/api/v1/sos/cancel-by-client') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final cid = body['client_sos_id'] as String;
        final proof = body['offline_proof'] as Map<String, dynamic>;
        if (!_verifyTestProofSignature(userId: 'STU_101', targetId: cid, proof: proof)) {
          return http.Response(jsonEncode({'detail': 'Invalid PIN'}), 403);
        }
        final existingId = clientSosMap[cid];
        if (proof['action'] == 'STOP_ALL') {
          if (existingId != null) serverIncidents[existingId]!['status'] = 'RESOLVED';
          return http.Response(
            jsonEncode({'action': 'STOP_ALL', 'status': 'RESOLVED', 'incident_id': existingId}),
            200,
          );
        }
        if (existingId != null) serverIncidents[existingId]!['is_duress'] = true;
        return http.Response(
          jsonEncode({
            'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
            'status': 'ACTIVE',
            'incident_id': existingId,
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    try {
      await tester.pumpWidget(
        AsapApp(
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 65),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempDir,
          audioFileReader: (path) async =>
              File(path).existsSync() ? File(path).readAsBytesSync() : null,
          audioFileDeleter: (path) async {
            if (File(path).existsSync()) File(path).deleteSync();
          },
          httpClient: mockClient,
          locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Server creates INC_UI_1, response lost -> shows QUEUED_OFFLINE -> go offline -> Real PIN cancel
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(serverIncidents.length, 1);
      expect(find.text('SOS QUEUED_OFFLINE'), findsOneWidget);

      offlineMode = true;
      final statusCard =
          find.byKey(const ValueKey('active_incident_status_card'));
      await tester.ensureVisible(statusCard);
      await tester.pumpAndSettle();
      final holdReal = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await holdReal.up();
      await tester.pumpAndSettle();

      // Wrong PIN offline rejected
      await tester.enterText(find.byType(TextField).last, '0000');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('Invalid PIN'), findsOneWidget);

      // Real PIN offline persists pending_cancels without plaintext PIN & returns to clean Idle
      await tester.enterText(find.byType(TextField).last, '4821');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();

      expect(find.text('TRIGGER SOS'), findsOneWidget);
      expect(find.text('Alert Cancelled — System Normal'), findsWidgets);
      expect(find.byKey(const ValueKey('campus_name_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('logout_button')), findsOneWidget);
      expect(find.textContaining('Offline Queue:'), findsNothing);
      expect(recorder.isCurrentlyRecording, isFalse);
      expect((await queue.debugDumpPendingCancels()).length, 1);
      expect(jsonEncode(await queue.debugDumpPendingCancels()), isNot(contains('4821')));

      // Reconnect reconciles INC_UI_1 on server without creating a duplicate!
      offlineMode = false;
      loseTriggerResponse = false;
      await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: mockClient,
      );
      expect(serverIncidents.length, 1);
      expect(serverIncidents['INC_UI_1']!['status'], 'RESOLVED');
      expect(await queue.debugDumpPendingCancels(), isEmpty);

      // 2. Offline trigger -> Offline Duress PIN -> UI is IDENTICAL to Real Cancel!
      offlineMode = true;
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      final holdDuress = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await holdDuress.up();
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).last, '7395');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();

      // Exact same UI elements as Real Cancel:
      expect(find.text('TRIGGER SOS'), findsOneWidget);
      expect(find.text('Alert Cancelled — System Normal'), findsWidgets);
      expect(find.byKey(const ValueKey('campus_name_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('logout_button')), findsOneWidget);
      expect(find.textContaining('Offline Queue:'), findsNothing);
      // Covert audio keeps running and SOS is queued with is_duress = 1
      expect(recorder.isCurrentlyRecording, isTrue);
      final duressQueue = await queue.debugDumpPendingSos();
      expect(duressQueue.length, 1);
      expect(duressQueue.first['is_duress'], 1);

      // Reconnect delivers INC_UI_2 marked duress!
      offlineMode = false;
      await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: mockClient,
      );
      expect(serverIncidents['INC_UI_2']!['is_duress'], isTrue);
      expect(serverIncidents['INC_UI_2']!['status'], 'DURESS_ACTIVE');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets(
      'Student confirm prompt: my-active never stops on no-active, offline real PIN says NOT closed, reject keeps active, duress looks identical',
      (WidgetTester tester) async {
    final bundleJson = _buildTestOfflinePinBundle(
      userId: 'STU_101',
      realPin: '4821',
      duressPin: '7395',
    );
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_confirm_ui',
      offlinePinBundle: bundleJson,
    );
    final queue = _InMemoryOfflineQueueService();
    final tempDir = Directory.systemTemp.createTempSync('asap_confirm_ui_');
    final recorder = _FakeAudioRecorderClient(
      permissionGranted: true,
      createAudioFileOnStart: true,
    );

    bool offlineMode = false;
    bool returnPendingResolve = false;
    bool returnExplicitClosed = false;
    final sentRespondPayloads = <Map<String, dynamic>>[];

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      if (offlineMode) {
        throw const SocketException('Device offline');
      }
      if (request.url.path == '/api/v1/sos/trigger') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_CONF_1',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
          }),
          201,
        );
      }
      if (request.url.path == '/api/v1/sos/my-active') {
        if (returnExplicitClosed) {
          return http.Response(
            jsonEncode({
              'has_active_incident': false,
              'explicitly_closed': true,
              'closed_incident_id': 'INC_CONF_1',
            }),
            200,
          );
        }
        if (!returnPendingResolve) {
          // Simulates "no active incident" (e.g. covert duress or mask) -> MUST NEVER stop recording
          return http.Response(
            jsonEncode({
              'has_active_incident': false,
              'explicitly_closed': false,
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'has_active_incident': true,
            'explicitly_closed': false,
            'incident_id': 'INC_CONF_1',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
            'resolve_request': {
              'status': 'pending',
              'requested_at': '2026-12-21T12:00:00Z',
              'remaining_seconds': 90,
            },
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_CONF_1/resolve-request/respond') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        sentRespondPayloads.add(body);
        if (body['decision'] == 'reject') {
          returnPendingResolve = false;
          return http.Response(
            jsonEncode({
              'decision': 'reject',
              'action': 'REJECTED',
              'status': 'ACTIVE',
              'incident_id': 'INC_CONF_1',
            }),
            200,
          );
        }
        final pin = body['pin'] as String?;
        final proof = body['offline_proof'] as Map<String, dynamic>?;
        final isDuress = pin == '7395' ||
            proof?['action'] == 'FAKE_CANCEL_CONTINUE_SILENTLY';
        return http.Response(
          jsonEncode({
            'decision': 'confirm',
            'action': isDuress ? 'FAKE_CANCEL_CONTINUE_SILENTLY' : 'STOP_ALL',
            'status': isDuress ? 'ACTIVE' : 'RESOLVED',
            'incident_id': 'INC_CONF_1',
          }),
          200,
        );
      }
      return http.Response('{}', 200);
    });

    try {
      await tester.pumpWidget(
        AsapApp(
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 88),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempDir,
          audioFileReader: (p) async => utf8.encode('audio-bytes'),
          audioFileDeleter: (_) async {},
          httpClient: mockClient,
          myActivePollInterval: const Duration(milliseconds: 50),
          locationProvider: () async => SosLocationFix(
            latitude: 10.0,
            longitude: 10.0,
            source: SosLocationFix.sourceLive,
            capturedAt: DateTime.now().toUtc().toIso8601String(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Trigger SOS -> stays active even when my-active returns has_active_incident=false (Change 3)
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(find.text('INC_CONF_1'), findsOneWidget);
      expect(recorder.isCurrentlyRecording, isTrue);

      // Guard sends resolve request -> my-active poll opens Confirm Prompt
      returnPendingResolve = true;
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('resolve_confirm_dialog')),
        findsOneWidget,
      );

      // Offline + Real PIN confirm -> MUST explicitly state alert is NOT closed yet (Change 4)
      offlineMode = true;
      await tester.enterText(
        find.byKey(const ValueKey('resolve_confirm_pin_field')),
        '4821',
      );
      await tester.tap(
        find.byKey(const ValueKey('resolve_confirm_submit_btn')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('NOT closed yet'), findsOneWidget);
      expect(recorder.isCurrentlyRecording, isTrue);

      // Back online -> tap "I still need help" -> keeps SOS & recording active
      offlineMode = false;
      await tester.tap(
        find.byKey(const ValueKey('resolve_confirm_reject_btn')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('resolve_confirm_dialog')),
        findsNothing,
      );
      expect(find.text('INC_CONF_1'), findsOneWidget);
      expect(recorder.isCurrentlyRecording, isTrue);
      expect(sentRespondPayloads.last['decision'], 'reject');

      // Explicit closed signal from server closes cleanly back to Idle
      returnExplicitClosed = true;
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(find.text('TRIGGER SOS'), findsOneWidget);
      expect(recorder.isCurrentlyRecording, isFalse);

      // Part B: Trigger again -> Guard requests resolve -> Offline Duress PIN looks identical & syncs proof
      returnExplicitClosed = false;
      returnPendingResolve = false;
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      returnPendingResolve = true;
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('resolve_confirm_dialog')),
        findsOneWidget,
      );

      offlineMode = true;
      await tester.enterText(
        find.byKey(const ValueKey('resolve_confirm_pin_field')),
        '7395',
      );
      await tester.tap(
        find.byKey(const ValueKey('resolve_confirm_submit_btn')),
      );
      await tester.pumpAndSettle();

      // Identical UI to real confirm while stealth audio keeps running and offline proof queued!
      expect(find.text('TRIGGER SOS'), findsOneWidget);
      expect(find.text('Alert Cancelled — System Normal'), findsWidgets);
      expect(recorder.isCurrentlyRecording, isTrue);
      final cancels = await queue.debugDumpPendingCancels();
      expect(cancels.length, 1);
      expect(cancels.first['action'], 'RESOLVE_CONFIRM_DURESS');
      expect(jsonEncode(cancels), isNot(contains('7395')));

      // Reconnect flushes RESOLVE_CONFIRM_DURESS to /resolve-request/respond with offline_proof!
      offlineMode = false;
      await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: mockClient,
      );
      expect(await queue.debugDumpPendingCancels(), isEmpty);
      expect(sentRespondPayloads.last['decision'], 'confirm');
      expect(
        sentRespondPayloads.last['offline_proof']['action'],
        'FAKE_CANCEL_CONTINUE_SILENTLY',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('SQLite v4 -> v5 migration preserves rows and supports active_sos_session lifecycle', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final tempDir = Directory.systemTemp.createTempSync('asap_v5_mig_');
    final dbPath = '${tempDir.path}/asap_offline.db';

    try {
      final v4Db = await openDatabase(
        dbPath,
        version: 4,
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE cached_sanctuaries (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              type TEXT NOT NULL,
              latitude REAL NOT NULL,
              longitude REAL NOT NULL,
              contact_phone TEXT,
              is_active INTEGER NOT NULL DEFAULT 1
            )
          ''');
          await db.execute('''
            CREATE TABLE pending_sos (
              local_id TEXT PRIMARY KEY,
              user_id TEXT,
              latitude REAL,
              longitude REAL,
              location_source TEXT NOT NULL DEFAULT 'unavailable',
              location_age_seconds INTEGER,
              location_accuracy_m REAL,
              location_captured_at TEXT,
              battery_level INTEGER,
              is_duress INTEGER NOT NULL DEFAULT 0,
              created_at TEXT NOT NULL,
              server_incident_id TEXT
            )
          ''');
          await db.execute('''
            CREATE TABLE pending_audio (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              local_sos_id TEXT,
              incident_id TEXT,
              user_id TEXT,
              file_path TEXT NOT NULL,
              chunk_index INTEGER NOT NULL,
              sha256_hash TEXT NOT NULL,
              recorded_at TEXT NOT NULL
            )
          ''');
          await db.execute('''
            CREATE TABLE pending_cancels (
              target_id TEXT PRIMARY KEY,
              client_sos_id TEXT,
              server_incident_id TEXT,
              user_id TEXT NOT NULL,
              action TEXT NOT NULL,
              proof_nonce TEXT NOT NULL,
              proof_issued_at TEXT NOT NULL,
              proof_signature TEXT NOT NULL,
              created_at TEXT NOT NULL
            )
          ''');
        },
      );
      await v4Db.insert('pending_sos', {
        'local_id': 'OFFLINE_LEGACY_1',
        'user_id': 'STU_101',
        'latitude': 26.78,
        'longitude': 80.99,
        'location_source': 'live',
        'created_at': '2026-12-21T00:00:00Z',
      });
      await v4Db.insert('pending_cancels', {
        'target_id': 'OFFLINE_LEGACY_1',
        'client_sos_id': 'OFFLINE_LEGACY_1',
        'user_id': 'STU_101',
        'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
        'proof_nonce': 'n1',
        'proof_issued_at': '2026-12-21T00:00:10Z',
        'proof_signature': 'sig1',
        'created_at': '2026-12-21T00:00:10Z',
      });
      await v4Db.close();

      final queue = OfflineQueueService(dbPathOverride: dbPath);
      await queue.init();

      final sosRows = await queue.debugDumpPendingSos();
      final cancelRows = await queue.debugDumpPendingCancels();
      expect(sosRows.length, 1);
      expect(sosRows.first['local_id'], 'OFFLINE_LEGACY_1');
      expect(cancelRows.length, 1);

      await queue.upsertActiveSosSession(
        const ActiveSosSession(
          sessionKey: 'PRIMARY',
          localId: 'OFFLINE_LEGACY_1',
          userId: 'STU_101',
          status: 'SENDING',
          nextChunkIndex: 1,
          createdAt: '2026-12-21T00:00:00Z',
          updatedAt: '2026-12-21T00:00:00Z',
        ),
      );
      await queue.updateActiveSosNextChunkIndex('OFFLINE_LEGACY_1', 4);
      final restored = await queue.getActiveSosSession(sessionKey: 'PRIMARY');
      expect(restored?.nextChunkIndex, 4);

      await queue.movePrimarySosToCovert();
      expect(await queue.getActiveSosSession(sessionKey: 'PRIMARY'), isNull);
      final covert = await queue.getActiveSosSession(sessionKey: 'COVERT');
      expect(covert?.isDuress, isTrue);
      expect(covert?.status, 'DURESS_ACTIVE');
      await queue.close();
    } finally {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    }
  });

  test('StudentFcmService reuses FID registration, routes pushes, and unregisters on logout', () async {
    final fgCtrl = StreamController<Map<String, dynamic>>.broadcast();
    final openCtrl = StreamController<Map<String, dynamic>>.broadcast();
    final regCtrl = StreamController<String>.broadcast();
    final backendCalls = <String>[];
    var registerCalls = 0;
    var unregisterCalls = 0;

    final fakeMessaging = _FakeBatchAStudentMessagingClient(
      fgCtrl: fgCtrl,
      openCtrl: openCtrl,
      regCtrl: regCtrl,
      onRegister: () {
        registerCalls++;
        regCtrl.add('fid-student-999');
      },
      onUnregister: () => unregisterCalls++,
    );

    final mockClient = MockClient((req) async {
      backendCalls.add('${req.method} ${req.url.path}');
      return http.Response(
        jsonEncode({
          'status': 'registered',
          'campus_reg_id': 'STU_101',
          'role': 'student',
        }),
        200,
      );
    });

    final service = StudentFcmService(
      messagingClient: fakeMessaging,
      httpClient: mockClient,
      registrationTimeout: const Duration(milliseconds: 200),
    );

    final resolvedEvents = <StudentPushResolveEvent>[];
    final closedEvents = <StudentPushClosedEvent>[];

    await service.start(
      baseUrl: 'http://localhost:8000',
      userId: 'STU_101',
      authToken: 'stu-tok',
      onResolveRequest: resolvedEvents.add,
      onSosClosed: closedEvents.add,
    );
    await Future<void>.delayed(Duration.zero);

    expect(registerCalls, 1);
    expect(service.registrationState.isReady, isTrue);
    expect(service.lastAcquiredToken, 'fid-student-999');
    expect(backendCalls, ['POST /api/v1/student/fcm-token']);

    fgCtrl.add({
      'type': 'ASAP_RESOLVE_REQUEST',
      'incident_id': 'INC_PUSH_1',
      'requested_by': 'GRD_01',
    });
    openCtrl.add({
      'type': 'ASAP_SOS_CLOSED',
      'incident_id': 'INC_PUSH_1',
      'closed_reason': 'Admin cleared',
    });
    await Future<void>.delayed(Duration.zero);

    expect(resolvedEvents.length, 1);
    expect(resolvedEvents.first.incidentId, 'INC_PUSH_1');
    expect(closedEvents.length, 1);
    expect(closedEvents.first.incidentId, 'INC_PUSH_1');

    await service.stop(
      unregisterFromBackend: true,
      baseUrl: 'http://localhost:8000',
      authToken: 'stu-tok',
    );
    expect(unregisterCalls, 1);
    expect(
      backendCalls,
      ['POST /api/v1/student/fcm-token', 'DELETE /api/v1/student/fcm-token'],
    );
    await service.dispose();
    await fgCtrl.close();
    await openCtrl.close();
    await regCtrl.close();
  });

  testWidgets('Pre-reply save recovers SOS killed mid-sending without creating duplicates', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final auth = AuthSessionService();
    await auth.saveSession(
      const AuthSession(
        accessToken: 'tok-stu-101',
        userId: 'STU_101',
        role: 'student',
        campusId: 'c1',
      ),
      baseUrl: 'http://localhost:8000',
    );

    final queue = _InMemoryOfflineQueueService();
    final recorder = _FakeAudioRecorderClient(permissionGranted: true);
    final triggerClientIds = <String>[];
    final hangTriggerCompleter = Completer<void>();
    bool allowTriggerSuccess = false;

    final client = MockClient((req) async {
      if (req.url.path == '/api/v1/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (req.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({'campus_id': 'c1', 'name': 'Main', 'sanctuaries': []}),
          200,
        );
      }
      if (req.url.path == '/api/v1/sos/trigger') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        triggerClientIds.add(body['client_sos_id'] as String);
        if (!allowTriggerSuccess) {
          await hangTriggerCompleter.future;
          return http.Response('timeout', 504);
        }
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_PREREPLY_1',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
            'nearest_haven': {
              'id': 'H1',
              'name': 'Gate',
              'type': 'booth',
              'distance_m': 20,
              'latitude': 26.78,
              'longitude': 80.99,
            },
            'location_status': 'live',
          }),
          201,
        );
      }
      if (req.url.path == '/api/v1/sos/my-active') {
        return http.Response(jsonEncode({'has_active_incident': true}), 200);
      }
      return http.Response('Not found', 404);
    });

    final tempAudioDir = Directory.systemTemp.createTempSync('asap_prereply_');
    try {
      await tester.pumpWidget(
        AsapApp(
          authSession: auth,
          deviceStatus: DeviceStatusService(batteryReader: () async => 70),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempAudioDir,
          audioFileReader: (path) async => null,
          audioFileDeleter: (path) async {},
          httpClient: client,
          locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }

      // App is currently mid-sending (server has not replied yet): active_sos_session & pending_sos MUST already exist!
      final preReplyActive = await queue.getActiveSosSession(sessionKey: 'PRIMARY');
      final preReplyPending = await queue.debugDumpPendingSos();
      expect(preReplyActive, isNotNull);
      expect(preReplyActive!.status, 'SENDING');
      expect(preReplyPending.length, 1);
      final savedLocalId = preReplyActive.localId;

      // Simulate OS kill while awaiting trigger response
      await tester.pumpWidget(const SizedBox.shrink());
      hangTriggerCompleter.complete();
      await tester.pump();

      // App restarts with backend back up
      allowTriggerSuccess = true;
      final recorderAfterRestart = _FakeAudioRecorderClient(permissionGranted: true);
      await tester.pumpWidget(
        AsapApp(
          key: const ValueKey('restarted_prereply'),
          authSession: auth,
          deviceStatus: DeviceStatusService(batteryReader: () async => 70),
          offlineQueue: queue,
          audioRecorder: recorderAfterRestart,
          audioDirectoryProvider: () async => tempAudioDir,
          audioFileReader: (path) async => null,
          audioFileDeleter: (path) async {},
          httpClient: client,
          locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
        ),
      );
      await tester.pumpAndSettle();

      // Recovered active SOS & synced same client_sos_id cleanly!
      expect(find.text('INC_PREREPLY_1'), findsOneWidget);
      expect(recorderAfterRestart.isCurrentlyRecording, isTrue);
      expect(triggerClientIds.length, 2);
      expect(triggerClientIds.every((id) => id == savedLocalId), isTrue);
      expect(await queue.debugDumpPendingSos(), isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempAudioDir.existsSync()) tempAudioDir.deleteSync(recursive: true);
    }
  });

  testWidgets('Restart recovery survives 401/expired token & offline, and resumes at next_chunk_index', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final auth = AuthSessionService();
    await auth.saveSession(
      const AuthSession(
        accessToken: 'expired-jwt-token',
        userId: 'STU_101',
        role: 'student',
        campusId: 'c1',
      ),
      baseUrl: 'http://localhost:8000',
    );

    final queue = _InMemoryOfflineQueueService();
    await queue.upsertActiveSosSession(
      const ActiveSosSession(
        sessionKey: 'PRIMARY',
        localId: 'OFFLINE_RESTORE_4',
        serverIncidentId: 'INC_EXPIRED_401',
        userId: 'STU_101',
        isDuress: false,
        status: 'ACTIVE',
        baseUrl: 'http://localhost:8000',
        visualOtpCode: 'EMERALD WOLF',
        visualOtpColor: '#10B981',
        safeHavenName: 'Library Desk',
        safeHavenDistanceM: 35.0,
        nextChunkIndex: 4,
        createdAt: '2026-12-21T00:00:00Z',
        updatedAt: '2026-12-21T00:02:00Z',
      ),
    );

    final recorder = _FakeAudioRecorderClient(permissionGranted: true);
    final mock401Client = MockClient((req) async {
      if (req.url.path == '/api/v1/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      return http.Response(jsonEncode({'detail': 'Token expired'}), 401);
    });

    final tempAudioDir = Directory.systemTemp.createTempSync('asap_restore_401_');
    try {
      await tester.pumpWidget(
        AsapApp(
          authSession: auth,
          deviceStatus: DeviceStatusService(batteryReader: () async => 70),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempAudioDir,
          audioFileReader: (path) async => null,
          audioFileDeleter: (path) async {},
          httpClient: mock401Client,
          myActivePollInterval: const Duration(milliseconds: 50),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      // Even after 401 from /campus/config and /sos/my-active: session stays intact,
      // SOS stays open, logout button is blocked, and audio resumed at chunk #4!
      expect(auth.isAuthenticated, isTrue);
      expect(auth.accessToken, 'expired-jwt-token');
      expect(find.text('INC_EXPIRED_401'), findsOneWidget);
      expect(find.text('EMERALD WOLF'), findsOneWidget);
      expect(find.byKey(const ValueKey('logout_button')), findsNothing);
      expect(recorder.isCurrentlyRecording, isTrue);
      expect(recorder.startedPaths.any((p) => p.contains('_chunk_4_')), isTrue);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempAudioDir.existsSync()) tempAudioDir.deleteSync(recursive: true);
    }
  });

  testWidgets('Duress + Logout shows clean LoginScreen, keeps covert recording/queue/PIN alive across another login, and closes on explicit signal', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final bundle = _buildTestOfflinePinBundle(
      userId: 'STU_101',
      realPin: '4821',
      duressPin: '7395',
    );
    final auth = AuthSessionService();
    await auth.saveSession(
      AuthSession(
        accessToken: 'tok-stu-101',
        userId: 'STU_101',
        role: 'student',
        campusId: 'c1',
        offlinePinBundle: bundle,
      ),
      baseUrl: 'http://localhost:8000',
    );

    final platformCalls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.asap.mobile_app/emergency'),
      (call) async {
        platformCalls.add(call);
        return null;
      },
    );

    final tempAudioDir = Directory.systemTemp.createTempSync('asap_covert_dir_');
    final queue = _InMemoryOfflineQueueService();
    final recorder = _FakeAudioRecorderClient(
      permissionGranted: true,
      createAudioFileOnStart: true,
    );
    bool returnExplicitClosed = false;
    final audioAuthHeaders = <String>[];

    final client = MockClient((req) async {
      if (req.url.path == '/api/v1/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (req.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({'campus_id': 'c1', 'name': 'Main', 'sanctuaries': []}),
          200,
        );
      }
      if (req.url.path == '/api/v1/sos/trigger') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_COVERT_1',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
            'nearest_haven': {
              'id': 'H1',
              'name': 'Gate',
              'type': 'booth',
              'distance_m': 20,
              'latitude': 26.78,
              'longitude': 80.99,
            },
            'location_status': 'live',
          }),
          201,
        );
      }
      if (req.url.path == '/api/v1/sos/INC_COVERT_1/cancel') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_COVERT_1',
            'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
            'status': 'ACTIVE',
          }),
          200,
        );
      }
      if (req.url.path == '/api/v1/sos/INC_COVERT_1/audio') {
        audioAuthHeaders.add(req.headers['Authorization'] ?? '');
        return http.Response(
          jsonEncode({
            'status': 'saved',
            'chunk_index': 1,
            'hash_verified': true,
            'incident_closed': returnExplicitClosed,
          }),
          200,
        );
      }
      if (req.url.path == '/api/v1/sos/my-active') {
        if (returnExplicitClosed) {
          return http.Response(
            jsonEncode({
              'has_active_incident': false,
              'explicitly_closed': true,
              'closed_incident_id': 'INC_COVERT_1',
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'has_active_incident': false}), 200);
      }
      if (req.url.path == '/api/v1/auth/login') {
        return http.Response(
          jsonEncode({
            'access_token': 'tok-stu-102',
            'user_id': 'STU_102',
            'role': 'student',
            'campus_id': 'c1',
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    try {
      await tester.pumpWidget(
        AsapApp(
          authSession: auth,
          deviceStatus: DeviceStatusService(batteryReader: () async => 70),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempAudioDir,
          audioFileReader: (path) async =>
              File(path).existsSync() ? File(path).readAsBytesSync() : null,
          audioFileDeleter: (path) async {
            if (File(path).existsSync()) File(path).deleteSync();
          },
          httpClient: client,
          locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
          myActivePollInterval: const Duration(milliseconds: 60),
        ),
      );
      await tester.pumpAndSettle();

      // Trigger SOS -> active (logout blocked!)
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('logout_button')), findsNothing);

      // Long-press status card for 3s to open PIN dialog -> Enter Duress PIN
      final statusCard =
          find.byKey(const ValueKey('active_incident_status_card'));
      await tester.ensureVisible(statusCard);
      await tester.pumpAndSettle();
      final holdDuress = await tester.startGesture(tester.getCenter(statusCard));
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));
      await holdDuress.up();
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '7395');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('logout_button')), findsOneWidget);

      // Tap logout under duress -> identical LoginScreen, zero pending badge, covert session saved!
      await tester.tap(find.byKey(const ValueKey('logout_button')));
      for (int i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();

      expect(find.text('SIGN IN'), findsOneWidget);
      expect(find.textContaining('Offline Queue'), findsNothing);
      expect(auth.isAuthenticated, isFalse);
      expect(auth.hasCovertSession, isTrue);
      expect(auth.covertAccessToken, 'tok-stu-101');
      expect(auth.getOfflinePinBundle('STU_101'), isNotNull);
      expect(recorder.isCurrentlyRecording, isTrue);

      // Native push policy MUST block lock-screen during covert duress
      final syncCalls = platformCalls
          .where((c) => c.method == 'syncStudentPushState')
          .toList();
      final lastSync = syncCalls.last.arguments as Map;
      expect(lastSync['logged_in'], isFalse);
      expect(lastSync['stealth_duress'], isTrue);
      expect(lastSync['covert_active'], isTrue);
      expect(lastSync['pending_resolve_confirm'], isFalse);

      // Sign in as ANOTHER user (STU_102) -> STU_102 gets a clean screen while STU_101 covert continues!
      final textFields = find.byType(TextFormField);
      await tester.enterText(textFields.at(0), 'STU_102');
      await tester.enterText(textFields.at(1), 'stu2-pass');
      await tester.tap(find.text('SIGN IN'));
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 25));
      }
      await tester.pumpAndSettle();

      expect(find.text('STU_102 — Student'), findsOneWidget);
      expect(find.text('TRIGGER SOS'), findsOneWidget);
      expect(find.text('INC_COVERT_1'), findsNothing);
      expect(auth.hasCovertSession, isTrue);
      expect(recorder.isCurrentlyRecording, isTrue);

      // Advance audio clock so covert chunk #1 uploads using STU_101's covert token (never STU_102's!)
      await tester.pump(const Duration(seconds: 31));
      await tester.pumpAndSettle();
      expect(audioAuthHeaders, contains('Bearer tok-stu-101'));
      expect(audioAuthHeaders, isNot(contains('Bearer tok-stu-102')));

      // Explicit closed signal from backend clears covert session & stops recording while STU_102 stays clean!
      returnExplicitClosed = true;
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      await tester.pumpAndSettle();
      expect(auth.hasCovertSession, isFalse);
      expect(auth.getOfflinePinBundle('STU_101'), isNull);
      expect(recorder.isCurrentlyRecording, isFalse);
      expect(find.text('STU_102 — Student'), findsOneWidget);
    } finally {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (MethodCall call) async => null,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempAudioDir.existsSync()) tempAudioDir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('Dynamic lock-screen policy allows lock-screen only for non-duress SOS or pending confirm', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final bundle = _buildTestOfflinePinBundle(
      userId: 'STU_101',
      realPin: '4821',
      duressPin: '7395',
    );
    final auth = AuthSessionService();
    await auth.saveSession(
      AuthSession(
        accessToken: 'tok-stu-101',
        userId: 'STU_101',
        role: 'student',
        campusId: 'c1',
        offlinePinBundle: bundle,
      ),
      baseUrl: 'http://localhost:8000',
    );

    final platformCalls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.asap.mobile_app/emergency'),
      (call) async {
        platformCalls.add(call);
        return null;
      },
    );

    final fgCtrl = StreamController<Map<String, dynamic>>.broadcast();
    final openCtrl = StreamController<Map<String, dynamic>>.broadcast();
    final regCtrl = StreamController<String>.broadcast();
    final fcmService = StudentFcmService(
      messagingClient: _FakeBatchAStudentMessagingClient(
        fgCtrl: fgCtrl,
        openCtrl: openCtrl,
        regCtrl: regCtrl,
        onRegister: () => regCtrl.add('fid-stu-101'),
      ),
      httpClient: MockClient((_) async => http.Response(jsonEncode({'status': 'registered', 'campus_reg_id': 'STU_101', 'role': 'student'}), 200)),
    );

    final tempAudioDir = Directory.systemTemp.createTempSync('asap_lock_');
    final queue = _InMemoryOfflineQueueService();
    final recorder = _FakeAudioRecorderClient(permissionGranted: true);
    final client = MockClient((req) async {
      if (req.url.path == '/api/v1/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (req.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({'campus_id': 'c1', 'name': 'Main', 'sanctuaries': []}),
          200,
        );
      }
      if (req.url.path == '/api/v1/sos/trigger') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_LOCK_1',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
            'nearest_haven': {
              'id': 'H1',
              'name': 'Gate',
              'type': 'booth',
              'distance_m': 20,
              'latitude': 26.78,
              'longitude': 80.99,
            },
            'location_status': 'live',
          }),
          201,
        );
      }
      if (req.url.path == '/api/v1/sos/INC_LOCK_1/resolve-request/respond') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_LOCK_1',
            'decision': 'confirm',
            'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
            'status': 'ACTIVE',
          }),
          200,
        );
      }
      if (req.url.path == '/api/v1/sos/my-active') {
        return http.Response(jsonEncode({'has_active_incident': true}), 200);
      }
      return http.Response('Not found', 404);
    });

    try {
      await tester.pumpWidget(
        AsapApp(
          authSession: auth,
          deviceStatus: DeviceStatusService(batteryReader: () async => 70),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempAudioDir,
          audioFileReader: (path) async => null,
          audioFileDeleter: (path) async {},
          httpClient: client,
          studentFcmService: fcmService,
          locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Idle: lock-screen MUST be false
      final idleSync = platformCalls
          .where((c) => c.method == 'syncStudentPushState')
          .last
          .arguments as Map;
      expect(idleSync['active_sos'], isFalse);
      expect(idleSync['pending_resolve_confirm'], isFalse);

      // 2. Active non-duress SOS: active_sos = true, stealth_duress = false
      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      final activeSync = platformCalls
          .where((c) => c.method == 'syncStudentPushState')
          .last
          .arguments as Map;
      expect(activeSync['active_sos'], isTrue);
      expect(activeSync['stealth_duress'], isFalse);

      // 3. Push ASAP_RESOLVE_REQUEST opens dialog and sets pending_resolve_confirm = true
      fgCtrl.add({
        'type': 'ASAP_RESOLVE_REQUEST',
        'incident_id': 'INC_LOCK_1',
        'requested_by': 'GRD_01',
        'requested_at': '2026-12-21T00:01:00Z',
        'expires_at': DateTime.now()
            .toUtc()
            .add(const Duration(seconds: 120))
            .toIso8601String(),
      });
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('resolve_confirm_dialog')),
        findsOneWidget,
      );
      final confirmSync = platformCalls
          .where((c) => c.method == 'syncStudentPushState')
          .last
          .arguments as Map;
      expect(confirmSync['pending_resolve_confirm'], isTrue);
      expect(confirmSync['wake_screen'], isTrue);

      // 4. Duress PIN confirm disables lock screen (stealth_duress = true) & ignores further resolve pushes
      await tester.enterText(
        find.byKey(const ValueKey('resolve_confirm_pin_field')),
        '7395',
      );
      await tester.tap(
        find.byKey(const ValueKey('resolve_confirm_submit_btn')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final duressSync = platformCalls
          .where((c) => c.method == 'syncStudentPushState')
          .last
          .arguments as Map;
      expect(duressSync['stealth_duress'], isTrue);
      expect(duressSync['pending_resolve_confirm'], isFalse);

      fgCtrl.add({
        'type': 'ASAP_RESOLVE_REQUEST',
        'incident_id': 'INC_LOCK_1',
        'requested_by': 'GRD_02',
        'requested_at': '2026-12-21T00:02:00Z',
      });
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        find.byKey(const ValueKey('resolve_confirm_dialog')),
        findsNothing,
      );
    } finally {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (MethodCall call) async => null,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await fcmService.dispose();
        await fgCtrl.close();
        await openCtrl.close();
        await regCtrl.close();
      });
      if (tempAudioDir.existsSync()) tempAudioDir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(seconds: 6)));

  testWidgets('Normal logout clears FCM + saved session, and no-token/offline + stealth duress restart recover cleanly', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final bundle = _buildTestOfflinePinBundle(
      userId: 'STU_101',
      realPin: '4821',
      duressPin: '7395',
    );
    final auth = AuthSessionService();
    await auth.saveSession(
      AuthSession(
        accessToken: 'tok-normal-logout',
        userId: 'STU_101',
        role: 'student',
        campusId: 'c1',
        offlinePinBundle: bundle,
      ),
      baseUrl: 'http://localhost:8000',
    );

    final fgCtrl = StreamController<Map<String, dynamic>>.broadcast();
    final openCtrl = StreamController<Map<String, dynamic>>.broadcast();
    final regCtrl = StreamController<String>.broadcast();
    final backendFcmCalls = <String>[];
    int unregisterCalls = 0;

    final fcmService = StudentFcmService(
      messagingClient: _FakeBatchAStudentMessagingClient(
        fgCtrl: fgCtrl,
        openCtrl: openCtrl,
        regCtrl: regCtrl,
        onRegister: () => regCtrl.add('fid-norm-1'),
        onUnregister: () => unregisterCalls++,
      ),
      httpClient: MockClient((req) async {
        backendFcmCalls.add('${req.method} ${req.url.path}');
        return http.Response(
          jsonEncode({
            'status': 'ok',
            'campus_reg_id': 'STU_101',
            'role': 'student',
          }),
          200,
        );
      }),
    );

    final offlineClient = MockClient((req) async {
      throw const SocketException('No network');
    });

    final queue = _InMemoryOfflineQueueService();
    final tempAudioDir = Directory.systemTemp.createTempSync('asap_norm_rest_');
    final recorder = _FakeAudioRecorderClient(permissionGranted: true);

    try {
      // 1. Normal logout clears FCM token on backend + local FID + saved session & offline PIN bundle
      await tester.pumpWidget(
        AsapApp(
          authSession: auth,
          deviceStatus: DeviceStatusService(batteryReader: () async => 80),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempAudioDir,
          audioFileReader: (path) async => null,
          audioFileDeleter: (path) async {},
          httpClient: offlineClient,
          studentFcmService: fcmService,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('logout_button')));
      for (int i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();

      expect(find.text('SIGN IN'), findsOneWidget);
      expect(unregisterCalls, 1);
      expect(
        backendFcmCalls,
        ['POST /api/v1/student/fcm-token', 'DELETE /api/v1/student/fcm-token'],
      );
      expect(auth.isAuthenticated, isFalse);
      expect(auth.lastKnownUserId, isNull);
      expect(auth.getOfflinePinBundle('STU_101'), isNull);

      // 2. Active non-duress SOS saved with NO token and NO network restores cleanly at chunk #3
      await queue.upsertActiveSosSession(
        const ActiveSosSession(
          sessionKey: 'PRIMARY',
          localId: 'OFFLINE_NOTOKEN_3',
          serverIncidentId: 'INC_NO_TOKEN_3',
          userId: 'STU_101',
          isDuress: false,
          status: 'ACTIVE',
          baseUrl: 'http://localhost:8000',
          visualOtpCode: 'COBALT HAWK',
          visualOtpColor: '#3B82F6',
          nextChunkIndex: 3,
          createdAt: '2026-12-21T00:00:00Z',
          updatedAt: '2026-12-21T00:01:00Z',
        ),
      );
      await tester.pumpWidget(
        AsapApp(
          key: const ValueKey('app_no_token_restore'),
          authSession: auth,
          deviceStatus: DeviceStatusService(batteryReader: () async => 80),
          offlineQueue: queue,
          audioRecorder: recorder,
          audioDirectoryProvider: () async => tempAudioDir,
          audioFileReader: (path) async => null,
          audioFileDeleter: (path) async {},
          httpClient: offlineClient,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('INC_NO_TOKEN_3'), findsOneWidget);
      expect(recorder.isCurrentlyRecording, isTrue);
      expect(recorder.startedPaths.any((p) => p.contains('_chunk_3_')), isTrue);

      // 3. Covert stealth duress restart shows clean LoginScreen with covert recording active
      await tester.pumpWidget(const SizedBox.shrink());
      await queue.clearAllActiveSosSessions();
      await queue.upsertActiveSosSession(
        const ActiveSosSession(
          sessionKey: 'COVERT',
          localId: 'OFFLINE_COVERT_REST',
          serverIncidentId: 'INC_COVERT_REST',
          userId: 'STU_101',
          isDuress: true,
          status: 'DURESS_ACTIVE',
          baseUrl: 'http://localhost:8000',
          nextChunkIndex: 5,
          stealthFakeIdle: true,
          createdAt: '2026-12-21T00:00:00Z',
          updatedAt: '2026-12-21T00:02:00Z',
        ),
      );
      await auth.saveCovertDuressSession(
        userId: 'STU_101',
        incidentId: 'INC_COVERT_REST',
        baseUrl: 'http://localhost:8000',
        accessToken: 'expired-covert-tok',
      );
      final stealthRecorder = _FakeAudioRecorderClient(permissionGranted: true);
      await tester.pumpWidget(
        AsapApp(
          key: const ValueKey('app_covert_restart'),
          authSession: auth,
          deviceStatus: DeviceStatusService(batteryReader: () async => 80),
          offlineQueue: queue,
          audioRecorder: stealthRecorder,
          audioDirectoryProvider: () async => tempAudioDir,
          audioFileReader: (path) async => null,
          audioFileDeleter: (path) async {},
          httpClient: offlineClient,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('SIGN IN'), findsOneWidget);
      expect(find.text('INC_COVERT_REST'), findsNothing);
      expect(stealthRecorder.isCurrentlyRecording, isTrue);
      expect(stealthRecorder.startedPaths.any((p) => p.contains('_chunk_5_')), isTrue);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await fcmService.dispose();
        await fgCtrl.close();
        await openCtrl.close();
        await regCtrl.close();
      });
      if (tempAudioDir.existsSync()) tempAudioDir.deleteSync(recursive: true);
    }
  });

  test('SQLite active_sos_session stores multiple COVERT:<userId> slots without overwriting', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final tempDir = Directory.systemTemp.createTempSync('asap_multi_covert_db_');
    final dbPath = '${tempDir.path}/asap_offline.db';

    try {
      final queue = OfflineQueueService(dbPathOverride: dbPath);
      await queue.init();

      await queue.upsertActiveSosSession(
        const ActiveSosSession(
          sessionKey: 'PRIMARY',
          localId: 'OFF_A',
          serverIncidentId: 'INC_A',
          userId: 'STU_101',
          status: 'ACTIVE',
          nextChunkIndex: 1,
          createdAt: '2026-12-21T00:00:00Z',
          updatedAt: '2026-12-21T00:00:00Z',
        ),
      );
      await queue.movePrimarySosToCovert();

      await queue.upsertActiveSosSession(
        const ActiveSosSession(
          sessionKey: 'PRIMARY',
          localId: 'OFF_B',
          serverIncidentId: 'INC_B',
          userId: 'STU_102',
          status: 'ACTIVE',
          nextChunkIndex: 1,
          createdAt: '2026-12-21T00:01:00Z',
          updatedAt: '2026-12-21T00:01:00Z',
        ),
      );
      await queue.movePrimarySosToCovert();

      await queue.updateActiveSosNextChunkIndex('INC_A', 3);
      await queue.updateActiveSosNextChunkIndex('INC_B', 6);

      final coverts = await queue.getCovertSosSessions();
      expect(coverts.length, 2);
      expect(coverts.map((s) => s.sessionKey), ['COVERT:STU_101', 'COVERT:STU_102']);
      expect(coverts[0].nextChunkIndex, 3);
      expect(coverts[1].nextChunkIndex, 6);

      await queue.clearCovertSosSession(userId: 'STU_101', incidentId: 'INC_A');
      final remaining = await queue.getCovertSosSessions();
      expect(remaining.length, 1);
      expect(remaining.first.userId, 'STU_102');
      expect(remaining.first.effectiveIncidentId, 'INC_B');
      await queue.close();
    } finally {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    }
  });

  testWidgets(
    'Live PRIMARY SOS pauses covert mic, keeps covert queue/poll alive, and resumes covert recording after close',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final bundle101 = _buildTestOfflinePinBundle(
        userId: 'STU_101',
        realPin: '4821',
        duressPin: '7395',
      );
      final bundle102 = _buildTestOfflinePinBundle(
        userId: 'STU_102',
        realPin: '1122',
        duressPin: '9988',
      );
      final auth = AuthSessionService();
      await auth.saveSession(
        AuthSession(
          accessToken: 'tok-stu-101',
          userId: 'STU_101',
          role: 'student',
          campusId: 'c1',
          offlinePinBundle: bundle101,
        ),
        baseUrl: 'http://localhost:8000',
      );

      final queue = _InMemoryOfflineQueueService();
      final tempAudioDir = Directory.systemTemp.createTempSync('asap_mic_arb_');
      final recorder = _FakeAudioRecorderClient(
        permissionGranted: true,
        createAudioFileOnStart: true,
        enforceExclusiveHardwareMic: true,
      );

      final platformCalls = <String>[];
      final syncPayloads = <Map<dynamic, dynamic>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (call) async {
          platformCalls.add(call.method);
          if (call.method == 'syncStudentPushState' && call.arguments is Map) {
            syncPayloads.add(call.arguments as Map);
          }
          return null;
        },
      );

      bool failCovertUploads = true;
      final Set<String> closedIncidentIds = {};
      final List<String> uploadedAudioLog = [];
      final List<String> myActivePollLog = [];
      int liveTriggerSeq = 0;

      final client = MockClient((req) async {
        final authHeader = req.headers['Authorization'] ?? '';
        if (req.url.path == '/health') {
          return http.Response(jsonEncode({'status': 'ok'}), 200);
        }
        if (req.url.path == '/api/v1/auth/login') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final uid = body['user_id']?.toString() ?? 'STU_102';
          return http.Response(
            jsonEncode({
              'access_token': uid == 'STU_102' ? 'tok-stu-102' : 'tok-stu-101',
              'user_id': uid,
              'role': 'student',
              'campus_id': 'c1',
              'offline_pin_bundle': uid == 'STU_102' ? bundle102 : bundle101,
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/trigger') {
          String incId;
          if (authHeader == 'Bearer tok-stu-101') {
            incId = 'INC_COV_101';
          } else {
            liveTriggerSeq++;
            incId = liveTriggerSeq == 1 ? 'INC_LIVE_102' : 'INC_LIVE_202';
          }
          return http.Response(
            jsonEncode({
              'incident_id': incId,
              'status': 'TRIGGERED',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
              'nearest_haven': {
                'id': 'h1',
                'name': 'Library Haven',
                'distance_m': 45.0,
                'latitude': 26.78,
                'longitude': 80.99,
              },
              'location_status': 'live',
            }),
            201,
          );
        }
        if (req.url.path == '/api/v1/sos/INC_COV_101/cancel') {
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_COV_101',
              'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
              'status': 'ACTIVE',
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/INC_LIVE_102/cancel' ||
            req.url.path == '/api/v1/sos/INC_LIVE_202/cancel') {
          final incId = req.url.path.split('/')[4];
          closedIncidentIds.add(incId);
          return http.Response(
            jsonEncode({
              'incident_id': incId,
              'action': 'STOP_ALL',
              'status': 'CANCELLED',
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/audio')) {
          final parts = req.url.path.split('/');
          final incId = parts[4];
          if (incId == 'INC_COV_101' && failCovertUploads) {
            return http.Response('Offline simulated', 503);
          }
          uploadedAudioLog.add('$authHeader@$incId');
          return http.Response(
            jsonEncode({
              'status': 'saved',
              'chunk_index': 1,
              'hash_verified': true,
              'incident_closed': closedIncidentIds.contains(incId),
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/my-active') {
          final reqInc = req.url.queryParameters['incident_id'] ?? '';
          myActivePollLog.add('$authHeader@$reqInc');
          if (reqInc.isNotEmpty && closedIncidentIds.contains(reqInc)) {
            return http.Response(
              jsonEncode({
                'has_active_incident': false,
                'explicitly_closed': true,
                'closed_incident_id': reqInc,
              }),
              200,
            );
          }
          return http.Response(jsonEncode({'has_active_incident': false}), 200);
        }
        return http.Response('Not found', 404);
      });

      try {
        await tester.pumpWidget(
          AsapApp(
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 75),
            offlineQueue: queue,
            audioRecorder: recorder,
            audioDirectoryProvider: () async => tempAudioDir,
            audioFileReader: (path) async =>
                File(path).existsSync() ? File(path).readAsBytesSync() : null,
            audioFileDeleter: (path) async {
              if (File(path).existsSync()) File(path).deleteSync();
            },
            httpClient: client,
            locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
            myActivePollInterval: const Duration(milliseconds: 50),
          ),
        );
        await tester.pumpAndSettle();

        // 1. STU_101 triggers SOS, records chunk 1 (queued offline), rotates into chunk 2, then duress + logout
        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        await tester.pump(const Duration(seconds: 31));
        await tester.pumpAndSettle();
        expect(queue.statusNotifier.value.pendingAudioCount, greaterThanOrEqualTo(1));

        final hold101 = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('active_incident_status_card'))),
        );
        await tester.pump(const Duration(seconds: 3, milliseconds: 100));
        await hold101.up();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '7395');
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('logout_button')));
        for (int i = 0; i < 15; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.pumpAndSettle();

        // Let STU_101 covert recording run >= 4s so pausing advances nextChunkIndex past chunk 2
        await tester.pump(const Duration(seconds: 4));
        expect(recorder.isCurrentlyRecording, isTrue);
        expect(recorder.currentPath, contains('INC_COV_101'));

        // 2. STU_102 logs in and triggers a LIVE SOS -> must pause STU_101's covert mic and grant mic to STU_102
        final fields102 = find.byType(TextFormField);
        await tester.enterText(fields102.at(0), 'STU_102');
        await tester.enterText(fields102.at(1), 'pass-102');
        await tester.tap(find.text('SIGN IN'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        expect(find.text('INC_LIVE_102'), findsOneWidget);
        expect(recorder.isCurrentlyRecording, isTrue);
        expect(recorder.currentPath, contains('INC_LIVE_102_chunk_1_'));
        final covStopIdx = recorder.recorderEvents.lastIndexWhere(
          (e) => e.startsWith('stop:') && e.contains('INC_COV_101'),
        );
        final liveStartIdx = recorder.recorderEvents.indexWhere(
          (e) => e.startsWith('start:') && e.contains('INC_LIVE_102'),
        );
        expect(covStopIdx, greaterThanOrEqualTo(0));
        expect(liveStartIdx, greaterThan(covStopIdx));

        // While STU_102 holds the mic cleanly, restore network and verify STU_101's queue + close poll STILL run
        failCovertUploads = false;
        uploadedAudioLog.clear();
        myActivePollLog.clear();
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.pumpAndSettle();
        expect(uploadedAudioLog, contains('Bearer tok-stu-101@INC_COV_101'));
        expect(myActivePollLog, contains('Bearer tok-stu-101@INC_COV_101'));
        expect(
          platformCalls.where((m) => m == 'stopForegroundService').length,
          0,
        );
        expect(syncPayloads.last['active_sos'], isTrue);
        expect(syncPayloads.last['stealth_duress'], isFalse);

        // 3. STU_102 closes live SOS with real PIN -> FGS stays alive AND STU_101 covert recording resumes at chunk >= 3!
        final hold102 = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('active_incident_status_card'))),
        );
        await tester.pump(const Duration(seconds: 3, milliseconds: 100));
        await hold102.up();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '1122');
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();

        expect(
          platformCalls.where((m) => m == 'stopForegroundService').length,
          0,
        );
        expect(recorder.isCurrentlyRecording, isTrue);
        expect(recorder.currentPath, contains('INC_COV_101_chunk_4_'));
        final resumedChunkIdx = recorder.startedPaths.lastIndexWhere(
          (p) => p.contains('INC_COV_101_chunk_4_'),
        );
        expect(resumedChunkIdx, greaterThanOrEqualTo(0));
        final liveStopIdx = recorder.recorderEvents.lastIndexWhere(
          (e) => e.startsWith('stop:') && e.contains('INC_LIVE_102'),
        );
        final covResumeIdx = recorder.recorderEvents.lastIndexWhere(
          (e) => e.startsWith('start:') && e.contains('INC_COV_101_chunk_4_'),
        );
        expect(liveStopIdx, greaterThan(liveStartIdx));
        expect(covResumeIdx, greaterThan(liveStopIdx));

        // 4. Reverse order: trigger second live SOS INC_LIVE_202, then close COVERT while LIVE stays open!
        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(find.text('INC_LIVE_202'), findsOneWidget);
        expect(recorder.currentPath, contains('INC_LIVE_202'));

        closedIncidentIds.add('INC_COV_101');
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.pumpAndSettle();

        // Closing covert must NOT stop live recording or FGS!
        expect(auth.hasCovertSession, isFalse);
        expect(recorder.isCurrentlyRecording, isTrue);
        expect(recorder.currentPath, contains('INC_LIVE_202'));
        expect(
          platformCalls.where((m) => m == 'stopForegroundService').length,
          0,
        );

        // Finally closing the last active live SOS stops recording AND FGS
        final hold202 = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('active_incident_status_card'))),
        );
        await tester.pump(const Duration(seconds: 3, milliseconds: 100));
        await hold202.up();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '1122');
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();

        expect(recorder.isCurrentlyRecording, isFalse);
        expect(
          platformCalls.where((m) => m == 'stopForegroundService').length,
          greaterThanOrEqualTo(1),
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.asap.mobile_app/emergency'),
          (MethodCall call) async => null,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        if (tempAudioDir.existsSync()) tempAudioDir.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 25)),
  );

  testWidgets(
    'Two students using duress + logout keep separate COVERT slots, tokens, offline bundles, and close independently',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final bundle101 = _buildTestOfflinePinBundle(
        userId: 'STU_101',
        realPin: '4821',
        duressPin: '7395',
      );
      final bundle102 = _buildTestOfflinePinBundle(
        userId: 'STU_102',
        realPin: '1122',
        duressPin: '9988',
      );
      final auth = AuthSessionService();
      await auth.saveSession(
        AuthSession(
          accessToken: 'tok-stu-101',
          userId: 'STU_101',
          role: 'student',
          campusId: 'c1',
          offlinePinBundle: bundle101,
        ),
        baseUrl: 'http://localhost:8000',
      );

      final queue = _InMemoryOfflineQueueService();
      final tempAudioDir = Directory.systemTemp.createTempSync('asap_multi_cov_');
      final recorder = _FakeAudioRecorderClient(
        permissionGranted: true,
        createAudioFileOnStart: true,
        enforceExclusiveHardwareMic: true,
      );

      final platformCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (call) async {
          platformCalls.add(call.method);
          return null;
        },
      );

      final Set<String> closedIncidentIds = {};
      final List<String> myActiveCalls = [];

      final client = MockClient((req) async {
        final authHeader = req.headers['Authorization'] ?? '';
        if (req.url.path == '/health') {
          return http.Response(jsonEncode({'status': 'ok'}), 200);
        }
        if (req.url.path == '/api/v1/auth/login') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final uid = body['user_id']?.toString() ?? 'STU_102';
          return http.Response(
            jsonEncode({
              'access_token': uid == 'STU_102' ? 'tok-stu-102' : 'tok-stu-101',
              'user_id': uid,
              'role': 'student',
              'campus_id': 'c1',
              'offline_pin_bundle': uid == 'STU_102' ? bundle102 : bundle101,
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/trigger') {
          final incId =
              authHeader == 'Bearer tok-stu-101' ? 'INC_COV_A' : 'INC_COV_B';
          return http.Response(
            jsonEncode({
              'incident_id': incId,
              'status': 'TRIGGERED',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
              'nearest_haven': {
                'id': 'h1',
                'name': 'Library Haven',
                'distance_m': 45.0,
                'latitude': 26.78,
                'longitude': 80.99,
              },
              'location_status': 'live',
            }),
            201,
          );
        }
        if (req.url.path == '/api/v1/sos/INC_COV_A/cancel' ||
            req.url.path == '/api/v1/sos/INC_COV_B/cancel') {
          final incId = req.url.path.split('/')[4];
          return http.Response(
            jsonEncode({
              'incident_id': incId,
              'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
              'status': 'ACTIVE',
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/audio')) {
          final incId = req.url.path.split('/')[4];
          return http.Response(
            jsonEncode({
              'status': 'saved',
              'chunk_index': 1,
              'hash_verified': true,
              'incident_closed': closedIncidentIds.contains(incId),
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/my-active') {
          final reqInc = req.url.queryParameters['incident_id'] ?? '';
          myActiveCalls.add('$authHeader@$reqInc');
          if (reqInc.isNotEmpty && closedIncidentIds.contains(reqInc)) {
            return http.Response(
              jsonEncode({
                'has_active_incident': false,
                'explicitly_closed': true,
                'closed_incident_id': reqInc,
              }),
              200,
            );
          }
          return http.Response(jsonEncode({'has_active_incident': false}), 200);
        }
        return http.Response('Not found', 404);
      });

      try {
        await tester.pumpWidget(
          AsapApp(
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 80),
            offlineQueue: queue,
            audioRecorder: recorder,
            audioDirectoryProvider: () async => tempAudioDir,
            audioFileReader: (path) async =>
                File(path).existsSync() ? File(path).readAsBytesSync() : null,
            audioFileDeleter: (path) async {
              if (File(path).existsSync()) File(path).deleteSync();
            },
            httpClient: client,
            locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
            myActivePollInterval: const Duration(milliseconds: 50),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Student A triggers SOS, enters duress 7395, logs out
        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        final holdA = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('active_incident_status_card'))),
        );
        await tester.pump(const Duration(seconds: 3, milliseconds: 100));
        await holdA.up();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '7395');
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('logout_button')));
        for (int i = 0; i < 15; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.pumpAndSettle();

        // 2. Student B logs in on decoy LoginScreen, triggers SOS, enters duress 9988, logs out
        final fieldsB = find.byType(TextFormField);
        await tester.enterText(fieldsB.at(0), 'STU_102');
        await tester.enterText(fieldsB.at(1), 'pass-102');
        await tester.tap(find.text('SIGN IN'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        final holdB = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('active_incident_status_card'))),
        );
        await tester.pump(const Duration(seconds: 3, milliseconds: 100));
        await holdB.up();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '9988');
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('logout_button')));
        for (int i = 0; i < 15; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.pumpAndSettle();

        // Both COVERT slots & credentials & offline PIN bundles are intact!
        expect(auth.covertSessions.length, 2);
        expect(auth.getCovertSessionForUser('STU_101')?.incidentId, 'INC_COV_A');
        expect(auth.getCovertSessionForUser('STU_101')?.accessToken, 'tok-stu-101');
        expect(auth.getCovertSessionForUser('STU_102')?.incidentId, 'INC_COV_B');
        expect(auth.getCovertSessionForUser('STU_102')?.accessToken, 'tok-stu-102');
        expect(auth.getOfflinePinBundle('STU_101'), isNotNull);
        expect(auth.getOfflinePinBundle('STU_102'), isNotNull);

        final covertRows = await queue.getCovertSosSessions();
        expect(
          covertRows.map((s) => s.sessionKey),
          containsAll(['COVERT:STU_101', 'COVERT:STU_102']),
        );

        myActiveCalls.clear();
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.pumpAndSettle();
        expect(myActiveCalls, contains('Bearer tok-stu-101@INC_COV_A'));
        expect(myActiveCalls, contains('Bearer tok-stu-102@INC_COV_B'));

        // 3. Close ONLY INC_COV_A -> STU_102 remains alive, mic hands over cleanly, FGS stays running!
        closedIncidentIds.add('INC_COV_A');
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.pumpAndSettle();

        expect(auth.covertSessions.length, 1);
        expect(auth.getCovertSessionForUser('STU_101'), isNull);
        expect(auth.getOfflinePinBundle('STU_101'), isNull);
        expect(auth.getCovertSessionForUser('STU_102')?.incidentId, 'INC_COV_B');
        expect(auth.getOfflinePinBundle('STU_102'), isNotNull);
        expect(recorder.isCurrentlyRecording, isTrue);
        expect(recorder.currentPath, contains('INC_COV_B'));
        expect(
          platformCalls.where((m) => m == 'stopForegroundService').length,
          0,
        );

        // 4. Close INC_COV_B -> last slot closed, stops recording & stops FGS
        closedIncidentIds.add('INC_COV_B');
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.pumpAndSettle();

        expect(auth.hasCovertSession, isFalse);
        expect(auth.getOfflinePinBundle('STU_102'), isNull);
        expect(await queue.getCovertSosSessions(), isEmpty);
        expect(recorder.isCurrentlyRecording, isFalse);
        expect(
          platformCalls.where((m) => m == 'stopForegroundService').length,
          greaterThanOrEqualTo(1),
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.asap.mobile_app/emergency'),
          (MethodCall call) async => null,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        if (tempAudioDir.existsSync()) tempAudioDir.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 25)),
  );

  testWidgets(
    'Batch B: offline SOS hides Alert sent, server confirm/push/poll advance triggered->acknowledged->responding->Resolved, and PIN cancel keeps System Normal',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('asap_batch_b_prog_');
      final bundle = _buildTestOfflinePinBundle(
        userId: 'STU_101',
        realPin: '4821',
        duressPin: '7395',
      );
      final auth = AuthSessionService();
      await auth.saveSession(
        AuthSession(
          accessToken: 'tok-stu-prog',
          userId: 'STU_101',
          role: 'student',
          campusId: 'c1',
          offlinePinBundle: bundle,
        ),
        baseUrl: 'http://localhost:8000',
      );

      final fgCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final openCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final regCtrl = StreamController<String>.broadcast();
      final fcmService = StudentFcmService(
        messagingClient: _FakeBatchAStudentMessagingClient(
          fgCtrl: fgCtrl,
          openCtrl: openCtrl,
          regCtrl: regCtrl,
          onRegister: () => regCtrl.add('fid-stu-b'),
        ),
        httpClient: MockClient(
          (req) async => http.Response(jsonEncode({'status': 'registered'}), 200),
        ),
      );
      final platformCalls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (MethodCall call) async {
          platformCalls.add(call);
          return null;
        },
      );

      final queue = _InMemoryOfflineQueueService();
      final recorder = _FakeAudioRecorderClient(permissionGranted: true);
      bool online = false;
      String pollLifecycle = 'acknowledged';
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/health') {
          return http.Response(jsonEncode({'status': 'ok'}), 200);
        }
        if (req.url.path == '/api/v1/campus/config') {
          return http.Response(
            jsonEncode({
              'campus_id': 'c1',
              'name': 'Test Campus',
              'center_lat': 26.78,
              'center_lon': 80.99,
              'radius_m': 1000.0,
              'min_radius_m': 0.0,
              'sanctuaries': [],
              'map': {'tile_url': null, 'attribution': ''},
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/trigger') {
          if (!online) {
            return http.Response('Offline', 503);
          }
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_B_100',
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FOX',
              'location_status': 'live',
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/my-active') {
          return http.Response(
            jsonEncode({
              'has_active_incident': true,
              'incident_id': 'INC_B_100',
              'status': 'ACTIVE',
              'lifecycle_state': pollLifecycle,
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/cancel')) {
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_B_100',
              'action': 'STOP_ALL',
              'status': 'CANCELLED',
            }),
            200,
          );
        }
        return http.Response('{}', 200);
      });

      try {
        await tester.pumpWidget(
          AsapApp(
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 88),
            offlineQueue: queue,
            audioRecorder: recorder,
            audioDirectoryProvider: () async => tempDir,
            audioFileReader: (path) async => null,
            audioFileDeleter: (path) async {},
            httpClient: client,
            locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
            studentFcmService: fcmService,
            myActivePollInterval: const Duration(milliseconds: 50),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Offline SOS trigger shows QUEUED_OFFLINE and MUST NOT show "Alert sent"
        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        expect(find.text('SOS QUEUED_OFFLINE'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('student_confirmed_status_text')),
          findsNothing,
        );
        expect(find.text('Alert sent'), findsNothing);
        expect(
          platformCalls.where((c) => c.method == 'syncStudentStatusNotification'),
          isEmpty,
        );

        // 2. Come back online and tap Retry Sync Now -> Alert sent -> responding (poll) -> Resolved (push)
        online = true;
        pollLifecycle = 'triggered';
        await tester.tap(find.text('Retry Sync Now'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          find.byKey(const ValueKey('student_confirmed_status_text')),
          findsOneWidget,
        );
        expect(find.text('Alert sent'), findsOneWidget);

        // Push advances UI to Guard has seen your alert
        fgCtrl.add({
          'type': 'ASAP_STUDENT_STATUS',
          'incident_id': 'INC_B_100',
          'lifecycle_state': 'acknowledged',
          'status_message': 'Guard has seen your alert',
        });
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Guard has seen your alert'), findsOneWidget);

        // /my-active polling advances UI to 'Guard is on the way'
        pollLifecycle = 'responding';
        for (int i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.pumpAndSettle();
        expect(find.text('Guard is on the way'), findsOneWidget);

        // Check stale 'triggered' push does NOT regress from 'responding'
        fgCtrl.add({
          'type': 'ASAP_STUDENT_STATUS',
          'incident_id': 'INC_B_100',
          'lifecycle_state': 'triggered',
          'status_message': 'Alert sent',
        });
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Guard is on the way'), findsOneWidget);

        final statusNotifs = platformCalls
            .where((c) => c.method == 'syncStudentStatusNotification')
            .map((c) => Map<String, dynamic>.from(c.arguments as Map))
            .toList();
        expect(
          statusNotifs.any((m) => m['lifecycle_state'] == 'responding'),
          isTrue,
        );

        // Server closes externally via ASAP_SOS_CLOSED -> shows "Resolved" banner & syncs resolved notification
        fgCtrl.add({
          'type': 'ASAP_SOS_CLOSED',
          'incident_id': 'INC_B_100',
          'lifecycle_state': 'resolved',
          'is_duress': '0',
          'status_message': 'Resolved',
        });
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('student_resolved_banner')),
          findsOneWidget,
        );
        expect(find.text('Resolved'), findsAtLeastNWidgets(1));

        // 3. New online SOS -> triggered shows "Alert sent", PIN cancel keeps "Alert Cancelled — System Normal"
        pollLifecycle = 'triggered';
        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(find.text('Alert sent'), findsOneWidget);

        final holdGesture = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('active_incident_status_card'))),
        );
        await tester.pump(const Duration(seconds: 3, milliseconds: 100));
        await holdGesture.up();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '4821');
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('student_cancelled_banner')),
          findsOneWidget,
        );
        expect(find.text('Alert Cancelled — System Normal'), findsAtLeastNWidgets(1));
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.asap.mobile_app/emergency'),
          (MethodCall call) async => null,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await fcmService.dispose();
          await fgCtrl.close();
          await openCtrl.close();
          await regCtrl.close();
        });
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  testWidgets(
    'Batch B Change #2: entering duress PIN or logging out immediately clears saved status, banner, and notification',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('asap_batch_b_clear_');
      final bundle = _buildTestOfflinePinBundle(
        userId: 'STU_101',
        realPin: '4821',
        duressPin: '7395',
      );
      final auth = AuthSessionService();
      await auth.saveSession(
        AuthSession(
          accessToken: 'tok-stu-clear',
          userId: 'STU_101',
          role: 'student',
          campusId: 'c1',
          offlinePinBundle: bundle,
        ),
        baseUrl: 'http://localhost:8000',
      );

      final fgCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final openCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final regCtrl = StreamController<String>.broadcast();
      final fcmService = StudentFcmService(
        messagingClient: _FakeBatchAStudentMessagingClient(
          fgCtrl: fgCtrl,
          openCtrl: openCtrl,
          regCtrl: regCtrl,
          onRegister: () => regCtrl.add('fid-stu-clr'),
        ),
        httpClient: MockClient(
          (req) async => http.Response(jsonEncode({'status': 'registered'}), 200),
        ),
      );
      final platformCalls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (MethodCall call) async {
          platformCalls.add(call);
          return null;
        },
      );

      final queue = _InMemoryOfflineQueueService();
      final recorder = _FakeAudioRecorderClient(permissionGranted: true);
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/sos/trigger') {
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_B_DURESS',
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER PINE',
              'location_status': 'live',
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/INC_B_DURESS/cancel') {
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_B_DURESS',
              'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
              'status': 'ACTIVE',
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/my-active') {
          return http.Response(jsonEncode({'has_active_incident': false}), 200);
        }
        return http.Response('{}', 200);
      });

      try {
        await tester.pumpWidget(
          AsapApp(
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 82),
            offlineQueue: queue,
            audioRecorder: recorder,
            audioDirectoryProvider: () async => tempDir,
            audioFileReader: (path) async => null,
            audioFileDeleter: (path) async {},
            httpClient: client,
            locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
            studentFcmService: fcmService,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        fgCtrl.add({
          'type': 'ASAP_STUDENT_STATUS',
          'incident_id': 'INC_B_DURESS',
          'lifecycle_state': 'acknowledged',
          'status_message': 'Guard has seen your alert',
        });
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Guard has seen your alert'), findsOneWidget);
        expect(
          (await queue.getActiveSosSession(sessionKey: 'PRIMARY'))
              ?.serverLifecycleState,
          'acknowledged',
        );

        // Enter duress PIN -> clears status notification + saved status immediately
        platformCalls.clear();
        final hold = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('active_incident_status_card'))),
        );
        await tester.pump(const Duration(seconds: 3, milliseconds: 100));
        await hold.up();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '7395');
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();

        expect(
          platformCalls.any((c) => c.method == 'clearStudentStatusNotification'),
          isTrue,
        );
        expect(
          (await queue.getActiveSosSession(sessionKey: 'PRIMARY'))
              ?.serverLifecycleState,
          isNull,
        );
        expect(find.text('Guard has seen your alert'), findsNothing);
        expect(find.text('Alert Cancelled — System Normal'), findsAtLeastNWidgets(1));

        // Incoming status push under duress MUST be ignored and clear notifications
        platformCalls.clear();
        fgCtrl.add({
          'type': 'ASAP_STUDENT_STATUS',
          'incident_id': 'INC_B_DURESS',
          'lifecycle_state': 'responding',
          'status_message': 'Guard is on the way',
        });
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Guard is on the way'), findsNothing);
        expect(
          platformCalls.any((c) => c.method == 'syncStudentStatusNotification'),
          isFalse,
        );

        // Logout also immediately calls clearStudentStatusNotification
        platformCalls.clear();
        await tester.tap(find.byKey(const ValueKey('logout_button')));
        await tester.pumpAndSettle();
        expect(
          platformCalls.any((c) => c.method == 'clearStudentStatusNotification'),
          isTrue,
        );
        expect(find.text('SIGN IN'), findsOneWidget);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.asap.mobile_app/emergency'),
          (MethodCall call) async => null,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await fcmService.dispose();
          await fgCtrl.close();
          await openCtrl.close();
          await regCtrl.close();
        });
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  test(
    'Batch B: SQLite v5->v6 migration adds server_lifecycle_state non-destructively and enforces monotonic rank',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final tempDir = Directory.systemTemp.createTempSync('asap_batch_b_mig_');
      final dbPath = '${tempDir.path}/v5_to_v6.db';

      // Create an authentic v5 database without server_lifecycle_state
      final v5Db = await databaseFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: 5,
          onCreate: (db, version) async {
            await db.execute('''
              CREATE TABLE pending_sos (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                local_id TEXT UNIQUE NOT NULL,
                user_id TEXT,
                latitude REAL,
                longitude REAL,
                location_source TEXT NOT NULL DEFAULT 'unavailable',
                location_age_seconds INTEGER,
                location_accuracy_m REAL,
                location_captured_at TEXT,
                battery_level INTEGER,
                is_duress INTEGER DEFAULT 0,
                created_at TEXT NOT NULL,
                server_incident_id TEXT
              )
            ''');
            await db.execute('''
              CREATE TABLE pending_audio (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                local_sos_id TEXT NOT NULL,
                incident_id TEXT,
                user_id TEXT,
                file_path TEXT NOT NULL,
                chunk_index INTEGER NOT NULL,
                sha256_hash TEXT NOT NULL,
                recorded_at TEXT NOT NULL
              )
            ''');
            await db.execute('''
              CREATE TABLE pending_cancel (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                local_id TEXT UNIQUE NOT NULL,
                user_id TEXT NOT NULL,
                action TEXT NOT NULL,
                offline_proof TEXT NOT NULL,
                proof_ts INTEGER NOT NULL,
                nonce TEXT NOT NULL,
                created_at TEXT NOT NULL
              )
            ''');
            await db.execute('''
              CREATE TABLE cached_sanctuaries (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                type TEXT NOT NULL,
                latitude REAL NOT NULL,
                longitude REAL NOT NULL,
                contact_phone TEXT,
                is_active INTEGER DEFAULT 1
              )
            ''');
            await db.execute('''
              CREATE TABLE active_sos_session (
                session_key TEXT PRIMARY KEY,
                local_id TEXT NOT NULL,
                server_incident_id TEXT,
                user_id TEXT NOT NULL,
                is_duress INTEGER DEFAULT 0,
                status TEXT NOT NULL,
                base_url TEXT,
                visual_otp_code TEXT,
                visual_otp_color TEXT,
                safe_haven_name TEXT,
                safe_haven_distance_m REAL,
                latitude REAL,
                longitude REAL,
                location_source TEXT NOT NULL DEFAULT 'unavailable',
                location_age_seconds INTEGER,
                location_accuracy_m REAL,
                location_captured_at TEXT,
                next_chunk_index INTEGER DEFAULT 1,
                stealth_fake_idle INTEGER DEFAULT 0,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
              )
            ''');
          },
        ),
      );
      await v5Db.insert('active_sos_session', {
        'session_key': 'PRIMARY',
        'local_id': 'LOC_V5_1',
        'server_incident_id': 'INC_V5_1',
        'user_id': 'STU_101',
        'is_duress': 0,
        'status': 'ACTIVE',
        'base_url': 'http://localhost:8000',
        'visual_otp_code': 'AMBER STAR',
        'visual_otp_color': '#FFBF00',
        'location_source': 'unavailable',
        'next_chunk_index': 2,
        'stealth_fake_idle': 0,
        'created_at': '2026-12-21T10:00:00Z',
        'updated_at': '2026-12-21T10:01:00Z',
      });
      await v5Db.close();

      final queue = OfflineQueueService(dbPathOverride: dbPath);
      try {
        await queue.init();
        final restored = await queue.getActiveSosSession(sessionKey: 'PRIMARY');
        expect(restored, isNotNull);
        expect(restored!.serverIncidentId, 'INC_V5_1');
        expect(restored.serverLifecycleState, isNull);

        await queue.updateActiveSosLifecycleState('INC_V5_1', 'responding');
        expect(
          (await queue.getActiveSosSession(sessionKey: 'PRIMARY'))
              ?.serverLifecycleState,
          'responding',
        );

        // Downgrade attempt MUST be ignored monotonically
        await queue.updateActiveSosLifecycleState('INC_V5_1', 'acknowledged');
        expect(
          (await queue.getActiveSosSession(sessionKey: 'PRIMARY'))
              ?.serverLifecycleState,
          'responding',
        );
      } finally {
        await queue.close();
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
  );

  testWidgets(
    'Batch B: restart recovers pending status event monotonically and closed-while-killed shows Resolved without restarting mic',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('asap_batch_b_restart_');
      final queue = _InMemoryOfflineQueueService();
      await queue.upsertActiveSosSession(
        const ActiveSosSession(
          sessionKey: 'PRIMARY',
          localId: 'LOC_REST_B1',
          serverIncidentId: 'INC_REST_B1',
          userId: 'STU_101',
          isDuress: false,
          status: 'ACTIVE',
          baseUrl: 'http://localhost:8000',
          visualOtpCode: 'AMBER STAR',
          visualOtpColor: '#FFBF00',
          nextChunkIndex: 2,
          serverLifecycleState: 'triggered',
          createdAt: '2026-12-21T10:00:00Z',
          updatedAt: '2026-12-21T10:01:00Z',
        ),
      );

      final auth = AuthSessionService();
      await auth.saveSession(
        const AuthSession(
          accessToken: 'tok-restart-b',
          userId: 'STU_101',
          role: 'student',
          campusId: 'c1',
        ),
        baseUrl: 'http://localhost:8000',
      );
      final recorder1 = _FakeAudioRecorderClient(permissionGranted: true);
      final recorder2 = _FakeAudioRecorderClient(permissionGranted: true);

      bool simulateClosedWhileKilled = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (MethodCall call) async {
          if (call.method == 'consumePendingClosedIncident') {
            return simulateClosedWhileKilled;
          }
          if (call.method == 'consumePendingStatusEvent') {
            return {
              'incident_id': 'INC_REST_B1',
              'lifecycle_state': 'acknowledged',
              'status_message': 'Guard has seen your alert',
            };
          }
          return null;
        },
      );

      final offlineClient = MockClient(
        (req) async => http.Response(jsonEncode({'has_active_incident': false}), 200),
      );

      try {
        // 1. Restart with pending acknowledged status while killed -> advances to acknowledged
        await tester.pumpWidget(
          AsapApp(
            key: const ValueKey('mig_restart_active'),
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 90),
            offlineQueue: queue,
            audioRecorder: recorder1,
            audioDirectoryProvider: () async => tempDir,
            audioFileReader: (path) async => null,
            audioFileDeleter: (path) async {},
            httpClient: offlineClient,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Guard has seen your alert'), findsOneWidget);
        expect(
          (await queue.getActiveSosSession(sessionKey: 'PRIMARY'))
              ?.serverLifecycleState,
          'acknowledged',
        );
        expect(recorder1.isCurrentlyRecording, isTrue);

        // 2. Restart when closed while killed -> clears PRIMARY session, does NOT restart mic, shows Resolved banner
        await tester.pumpWidget(const SizedBox.shrink());
        simulateClosedWhileKilled = true;
        await tester.pumpWidget(
          AsapApp(
            key: const ValueKey('mig_restart_closed'),
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 90),
            offlineQueue: queue,
            audioRecorder: recorder2,
            audioDirectoryProvider: () async => tempDir,
            audioFileReader: (path) async => null,
            audioFileDeleter: (path) async {},
            httpClient: offlineClient,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('student_resolved_banner')),
          findsOneWidget,
        );
        expect(
          await queue.getActiveSosSession(sessionKey: 'PRIMARY'),
          isNull,
        );
        expect(recorder2.isCurrentlyRecording, isFalse);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.asap.mobile_app/emergency'),
          (MethodCall call) async => null,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  testWidgets(
    'Req 6 Option A (cancel path): closed signal before unsynced offline duress sync keeps covert recording and proof intact, flushes duress before audio, and hides UI',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('asap_req6_cancel_');
      final bundle = _buildTestOfflinePinBundle(
        userId: 'STU_101',
        realPin: '4821',
        duressPin: '7395',
      );
      final auth = AuthSessionService();
      await auth.saveSession(
        AuthSession(
          accessToken: 'tok-req6-c',
          userId: 'STU_101',
          role: 'student',
          campusId: 'c1',
          offlinePinBundle: bundle,
        ),
        baseUrl: 'http://localhost:8000',
      );

      final fgCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final openCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final regCtrl = StreamController<String>.broadcast();
      final fcmService = StudentFcmService(
        messagingClient: _FakeBatchAStudentMessagingClient(
          fgCtrl: fgCtrl,
          openCtrl: openCtrl,
          regCtrl: regCtrl,
          onRegister: () => regCtrl.add('fid-req6-c'),
        ),
        httpClient: MockClient(
          (req) async => http.Response(jsonEncode({'status': 'registered'}), 200),
        ),
      );
      final platformCalls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (MethodCall call) async {
          platformCalls.add(call);
          return null;
        },
      );

      final queue = _InMemoryOfflineQueueService();
      final recorder = _FakeAudioRecorderClient(
        permissionGranted: true,
        createAudioFileOnStart: true,
      );

      bool serverOnline = false;
      bool reopenedOnServer = false;
      bool adminClosedAfterReopen = false;
      final apiOrder = <String>[];

      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/sos/trigger') {
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_REQ6_C1',
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER PINE',
              'location_status': 'live',
            }),
            201,
          );
        }
        if (!serverOnline && req.url.path != '/api/v1/sos/trigger') {
          throw SocketException('Offline');
        }
        if (req.url.path == '/api/v1/sos/INC_REQ6_C1/cancel') {
          apiOrder.add('duress_cancel');
          reopenedOnServer = true;
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_REQ6_C1',
              'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
              'status': 'ACTIVE',
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/INC_REQ6_C1/audio') {
          apiOrder.add('audio_upload');
          return http.Response(
            jsonEncode({
              'status': 'saved',
              'incident_id': 'INC_REQ6_C1',
              'chunk_index': 1,
              'hash_verified': true,
              'incident_closed': !reopenedOnServer || adminClosedAfterReopen,
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/my-active') {
          if (!reopenedOnServer || adminClosedAfterReopen) {
            return http.Response(
              jsonEncode({
                'has_active_incident': false,
                'explicitly_closed': true,
                'closed_incident_id': 'INC_REQ6_C1',
              }),
              200,
            );
          }
          return http.Response(jsonEncode({'has_active_incident': false}), 200);
        }
        return http.Response('{}', 200);
      });

      try {
        await tester.pumpWidget(
          AsapApp(
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 85),
            offlineQueue: queue,
            audioRecorder: recorder,
            audioDirectoryProvider: () async => tempDir,
            audioFileReader: (path) async =>
                File(path).existsSync() ? File(path).readAsBytesSync() : null,
            audioFileDeleter: (path) async {
              if (File(path).existsSync()) File(path).deleteSync();
            },
            httpClient: client,
            locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
            studentFcmService: fcmService,
            myActivePollInterval: const Duration(milliseconds: 50),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Trigger SOS online, then go offline and record queued audio chunk
        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(find.text('INC_REQ6_C1'), findsOneWidget);

        await tester.pump(const Duration(seconds: 31));
        await tester.pumpAndSettle();
        expect(queue.statusNotifier.value.pendingAudioCount, 1);

        // 2. Enter Duress PIN offline -> queued in pending_cancels, calm idle screen
        final hold = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('active_incident_status_card'))),
        );
        await tester.pump(const Duration(seconds: 3, milliseconds: 100));
        await hold.up();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '7395');
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();

        expect(find.text('Alert Cancelled — System Normal'), findsAtLeastNWidgets(1));
        expect(find.byKey(const ValueKey('student_resolved_banner')), findsNothing);
        expect((await queue.debugDumpPendingCancels()).length, 1);

        final latestSyncArgs = platformCalls
            .where((c) => c.method == 'syncStudentPushState')
            .last
            .arguments as Map;
        expect(
          latestSyncArgs['unsynced_duress_ids'],
          contains('INC_REQ6_C1'),
        );

        // 3. Phone receives ASAP_SOS_CLOSED BEFORE duress proof syncs -> MUST NOT stop recording or delete proof
        platformCalls.clear();
        fgCtrl.add({
          'type': 'ASAP_SOS_CLOSED',
          'incident_id': 'INC_REQ6_C1',
          'lifecycle_state': 'resolved',
          'is_duress': '0',
          'status_message': 'Resolved',
        });
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpAndSettle();

        expect(recorder.isCurrentlyRecording, isTrue);
        expect(
          platformCalls.where((c) => c.method == 'stopForegroundService'),
          isEmpty,
        );
        expect((await queue.debugDumpPendingCancels()).length, 1);
        expect(find.byKey(const ValueKey('student_resolved_banner')), findsNothing);
        expect(find.text('Resolved'), findsNothing);

        // 4. Phone reconnects and flushes queue -> duress_cancel flushes BEFORE audio_upload!
        serverOnline = true;
        final synced = await queue.flushPending(
          baseUrl: 'http://localhost:8000',
          currentUserId: 'STU_101',
          client: client,
          onIncidentClosedByAudio: (_) {
            fail('onIncidentClosedByAudio should never fire on reopened duress');
          },
        );
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpAndSettle();

        expect(synced, 2);
        expect(reopenedOnServer, isTrue);
        expect(apiOrder, ['duress_cancel', 'audio_upload']);
        expect(await queue.debugDumpPendingCancels(), isEmpty);
        expect(await queue.debugDumpPendingAudio(), isEmpty);
        expect(recorder.isCurrentlyRecording, isTrue);
        expect(find.byKey(const ValueKey('student_resolved_banner')), findsNothing);

        // Next chunk rotation continues uploading silently
        await tester.pump(const Duration(seconds: 31));
        await tester.pumpAndSettle();
        expect(apiOrder.where((e) => e == 'audio_upload').length, greaterThanOrEqualTo(2));

        // 5. After admin later closes the reopened duress -> ASAP_SOS_CLOSED(is_duress: true) stops recording silently
        adminClosedAfterReopen = true;
        fgCtrl.add({
          'type': 'ASAP_SOS_CLOSED',
          'incident_id': 'INC_REQ6_C1',
          'lifecycle_state': 'resolved',
          'is_duress': 'true',
          'status_message': '',
        });
        await tester.pumpAndSettle();

        expect(recorder.isCurrentlyRecording, isFalse);
        expect(find.byKey(const ValueKey('student_resolved_banner')), findsNothing);
        expect(find.text('Resolved'), findsNothing);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.asap.mobile_app/emergency'),
          (MethodCall call) async => null,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await fcmService.dispose();
          await fgCtrl.close();
          await openCtrl.close();
          await regCtrl.close();
        });
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  testWidgets(
    'Req 6 Option A (resolve confirm path): closed signal before unsynced offline duress confirm preserves covert state across signal and restart',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('asap_req6_confirm_');
      final bundle = _buildTestOfflinePinBundle(
        userId: 'STU_101',
        realPin: '4821',
        duressPin: '7395',
      );
      final auth = AuthSessionService();
      await auth.saveSession(
        AuthSession(
          accessToken: 'tok-req6-r',
          userId: 'STU_101',
          role: 'student',
          campusId: 'c1',
          offlinePinBundle: bundle,
        ),
        baseUrl: 'http://localhost:8000',
      );

      final fgCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final openCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final regCtrl = StreamController<String>.broadcast();
      final fcmService = StudentFcmService(
        messagingClient: _FakeBatchAStudentMessagingClient(
          fgCtrl: fgCtrl,
          openCtrl: openCtrl,
          regCtrl: regCtrl,
          onRegister: () => regCtrl.add('fid-req6-r'),
        ),
        httpClient: MockClient(
          (req) async => http.Response(jsonEncode({'status': 'registered'}), 200),
        ),
      );
      bool nativePendingClosed = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.asap.mobile_app/emergency'),
        (MethodCall call) async {
          if (call.method == 'consumePendingClosedIncident') {
            return nativePendingClosed;
          }
          return null;
        },
      );

      final queue = _InMemoryOfflineQueueService();
      final recorder1 = _FakeAudioRecorderClient(permissionGranted: true);
      final recorder2 = _FakeAudioRecorderClient(permissionGranted: true);
      bool offlineMode = false;
      bool serverClosedBeforeSync = false;
      bool reopenedOnServer = false;

      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/sos/trigger') {
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_REQ6_R1',
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER HAWK',
              'location_status': 'live',
            }),
            201,
          );
        }
        if (req.url.path == '/api/v1/sos/INC_REQ6_R1/resolve-request/respond') {
          if (offlineMode) {
            throw SocketException('Offline');
          }
          reopenedOnServer = true;
          return http.Response(
            jsonEncode({
              'decision': 'confirm',
              'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
              'status': 'ACTIVE',
              'incident_id': 'INC_REQ6_R1',
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/sos/my-active') {
          if (serverClosedBeforeSync && !reopenedOnServer) {
            return http.Response(
              jsonEncode({
                'has_active_incident': false,
                'explicitly_closed': true,
                'closed_incident_id': 'INC_REQ6_R1',
              }),
              200,
            );
          }
          if (!reopenedOnServer) {
            return http.Response(
              jsonEncode({
                'has_active_incident': true,
                'incident_id': 'INC_REQ6_R1',
                'status': 'ACTIVE',
              }),
              200,
            );
          }
          return http.Response(jsonEncode({'has_active_incident': false}), 200);
        }
        return http.Response('{}', 200);
      });

      try {
        await tester.pumpWidget(
          AsapApp(
            key: const ValueKey('req6_confirm_app_1'),
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 85),
            offlineQueue: queue,
            audioRecorder: recorder1,
            audioDirectoryProvider: () async => tempDir,
            audioFileReader: (path) async => null,
            audioFileDeleter: (path) async {},
            httpClient: client,
            locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
            studentFcmService: fcmService,
            myActivePollInterval: const Duration(milliseconds: 50),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('TRIGGER SOS'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        // 1. Guard requests resolve -> dialog opens
        fgCtrl.add({
          'type': 'ASAP_RESOLVE_REQUEST',
          'incident_id': 'INC_REQ6_R1',
          'requested_by': 'GRD_01',
          'requested_at': '2026-12-21T10:00:00Z',
          'expires_at': DateTime.now()
              .toUtc()
              .add(const Duration(seconds: 120))
              .toIso8601String(),
        });
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('resolve_confirm_dialog')), findsOneWidget);

        // 2. Phone goes offline -> enters Duress PIN (7395) -> queued RESOLVE_CONFIRM_DURESS
        offlineMode = true;
        await tester.enterText(
          find.byKey(const ValueKey('resolve_confirm_pin_field')),
          '7395',
        );
        await tester.tap(find.byKey(const ValueKey('resolve_confirm_submit_btn')));
        await tester.pumpAndSettle();

        expect(find.text('Alert Cancelled — System Normal'), findsAtLeastNWidgets(1));
        final queuedCancels = await queue.debugDumpPendingCancels();
        expect(queuedCancels.length, 1);
        expect(queuedCancels.first['action'], 'RESOLVE_CONFIRM_DURESS');

        // 3. ASAP_SOS_CLOSED arrives BEFORE confirm duress syncs -> stays stealth recording!
        serverClosedBeforeSync = true;
        nativePendingClosed = true;
        fgCtrl.add({
          'type': 'ASAP_SOS_CLOSED',
          'incident_id': 'INC_REQ6_R1',
          'lifecycle_state': 'resolved',
          'is_duress': '0',
          'status_message': 'Resolved',
        });
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpAndSettle();

        expect(recorder1.isCurrentlyRecording, isTrue);
        expect((await queue.debugDumpPendingCancels()).length, 1);

        // 4. App restarts even though native consumePendingClosedIncident returns true ->
        // because RESOLVE_CONFIRM_DURESS is still unsynced, covert session restores, flushes on reconnect, and keeps recording!
        offlineMode = false;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          AsapApp(
            key: const ValueKey('req6_confirm_app_2'),
            authSession: auth,
            deviceStatus: DeviceStatusService(batteryReader: () async => 85),
            offlineQueue: queue,
            audioRecorder: recorder2,
            audioDirectoryProvider: () async => tempDir,
            audioFileReader: (path) async => null,
            audioFileDeleter: (path) async {},
            httpClient: client,
            locationProvider: () async => _fixtureLocationFix(26.78, 80.99),
          ),
        );
        await tester.pumpAndSettle();

        expect(reopenedOnServer, isTrue);
        expect(await queue.debugDumpPendingCancels(), isEmpty);
        expect(await queue.getActiveSosSession(sessionKey: 'PRIMARY'), isNotNull);
        expect(recorder2.isCurrentlyRecording, isTrue);
        expect(find.byKey(const ValueKey('student_resolved_banner')), findsNothing);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.asap.mobile_app/emergency'),
          (MethodCall call) async => null,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await fcmService.dispose();
          await fgCtrl.close();
          await openCtrl.close();
          await regCtrl.close();
        });
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  test(
    'Real SQLite Req 6: hasUnsyncedDuressForTarget matches linked IDs and flushPending sends duress proof before queued audio',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final tempDir = Directory.systemTemp.createTempSync('asap_req6_sql_');
      final dbPath = '${tempDir.path}/req6.db';
      final audioFile = File('${tempDir.path}/c1.m4a')
        ..writeAsBytesSync(utf8.encode('clip-req6'));
      final queue = OfflineQueueService(dbPathOverride: dbPath);

      try {
        await queue.init();
        await queue.upsertActiveSosSession(
          const ActiveSosSession(
            sessionKey: 'PRIMARY',
            localId: 'OFFLINE_SQL_D1',
            serverIncidentId: 'INC_SQL_D1',
            userId: 'STU_101',
            isDuress: true,
            status: 'DURESS_ACTIVE',
            createdAt: '2026-12-21T10:00:00Z',
            updatedAt: '2026-12-21T10:00:00Z',
          ),
        );
        await queue.enqueuePendingAudio(
          localSosId: 'OFFLINE_SQL_D1',
          incidentId: 'INC_SQL_D1',
          userId: 'STU_101',
          filePath: audioFile.path,
          chunkIndex: 1,
          sha256Hash: sha256.convert(utf8.encode('clip-req6')).toString(),
          recordedAt: '2026-12-21T10:00:30Z',
        );
        await queue.recordPendingOfflineCancel(
          targetId: 'OFFLINE_SQL_D1',
          clientSosId: 'OFFLINE_SQL_D1',
          userId: 'STU_101',
          proof: const OfflineCancelProof(
            targetId: 'OFFLINE_SQL_D1',
            action: 'FAKE_CANCEL_CONTINUE_SILENTLY',
            nonce: 'sql-n1',
            issuedAt: '2026-12-21T10:01:00Z',
            signature: 'sig-1',
          ),
        );

        final tracked = await queue.getUnsyncedDuressIncidentIds(
          userId: 'STU_101',
        );
        expect(tracked, containsAll(['OFFLINE_SQL_D1', 'INC_SQL_D1']));
        expect(
          await queue.hasUnsyncedDuressForTarget(incidentId: 'INC_SQL_D1'),
          isTrue,
        );

        final order = <String>[];
        bool reopened = false;
        final mockClient = MockClient((req) async {
          if (req.url.path == '/api/v1/sos/cancel-by-client') {
            order.add('cancel_by_client');
            reopened = true;
            return http.Response(
              jsonEncode({
                'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
                'status': 'ACTIVE',
                'incident_id': 'INC_SQL_D1',
              }),
              200,
            );
          }
          if (req.url.path == '/api/v1/sos/INC_SQL_D1/audio') {
            order.add('audio');
            return http.Response(
              jsonEncode({
                'status': 'saved',
                'incident_id': 'INC_SQL_D1',
                'chunk_index': 1,
                'hash_verified': true,
                'incident_closed': !reopened,
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        });

        final synced = await queue.flushPending(
          baseUrl: 'http://localhost:8000',
          currentUserId: 'STU_101',
          client: mockClient,
        );
        expect(synced, 2);
        expect(order, ['cancel_by_client', 'audio']);
        expect(
          await queue.hasUnsyncedDuressForTarget(incidentId: 'INC_SQL_D1'),
          isFalse,
        );
      } finally {
        await queue.close();
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      }
    },
  );
}

class _FakeBatchAStudentMessagingClient implements StudentMessagingClient {
  final StreamController<Map<String, dynamic>> fgCtrl;
  final StreamController<Map<String, dynamic>> openCtrl;
  final StreamController<String> regCtrl;
  final VoidCallback? onRegister;
  final VoidCallback? onUnregister;

  _FakeBatchAStudentMessagingClient({
    required this.fgCtrl,
    required this.openCtrl,
    required this.regCtrl,
    this.onRegister,
    this.onUnregister,
  });

  @override
  Stream<Map<String, dynamic>> get onForegroundMessageData => fgCtrl.stream;

  @override
  Stream<Map<String, dynamic>> get onMessageOpenedAppData => openCtrl.stream;

  @override
  Stream<String> get onRegistered => regCtrl.stream;

  @override
  Future<Map<String, dynamic>?> getInitialMessageData() async => null;

  @override
  Future<void> register() async {
    onRegister?.call();
  }

  @override
  Future<void> unregister() async {
    onUnregister?.call();
  }

  @override
  Future<void> requestPermission() async {}
}
