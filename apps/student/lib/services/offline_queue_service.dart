import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'package:asap_core/asap_core.dart';

const int _offlineDbVersion = 4;

class OfflineQueueStatus {
  final int pendingSosCount;
  final int pendingAudioCount;
  final bool isSyncing;
  final bool isOffline;
  final String? lastSyncNote;

  const OfflineQueueStatus({
    this.pendingSosCount = 0,
    this.pendingAudioCount = 0,
    this.isSyncing = false,
    this.isOffline = false,
    this.lastSyncNote,
  });

  bool get hasPending => pendingSosCount > 0 || pendingAudioCount > 0;

  String get badgeLabel {
    if (isSyncing) {
      return 'Syncing $pendingSosCount SOS • $pendingAudioCount Audio...';
    }
    final audioLabel =
        pendingAudioCount == 1 ? '1 Audio Clip' : '$pendingAudioCount Audio Clips';
    return 'Offline Queue: $pendingSosCount SOS • $audioLabel — Waiting for Signal';
  }
}

class OfflineQueueService {
  static final OfflineQueueService instance = OfflineQueueService();

  final String? dbPathOverride;
  final DateTime Function() _nowProvider;
  Database? _db;
  bool _isFlushing = false;
  bool _isOffline = false;
  String? _lastSyncNote;

  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  final Map<String, String> _syncedLocalToServerIds = {};
  final Set<String> _pausedForCancelLocalIds = {};
  final Set<String> _cancelledLocalIds = {};
  String? _inFlightTriggerLocalId;
  Completer<void>? _inFlightTriggerCompleter;
  final ValueNotifier<OfflineQueueStatus> statusNotifier =
      ValueNotifier(const OfflineQueueStatus());

  OfflineQueueService({this.dbPathOverride, DateTime Function()? nowProvider})
      : _nowProvider = nowProvider ?? (() => DateTime.now().toUtc());

  Future<Database> _database() async {
    if (_db != null && _db!.isOpen) {
      return _db!;
    }

    final dbPath =
        dbPathOverride ?? p.join(await getDatabasesPath(), 'asap_offline.db');

    _db = await openDatabase(
      dbPath,
      version: _offlineDbVersion,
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
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          // Non-destructive v1 -> v2 migration: preserve every queued SOS and audio row
          // while relaxing pending_sos.user_id and battery_level to nullable and adding
          // pending_audio.user_id for per-user queue isolation.
          await db.execute('''
            CREATE TABLE pending_sos_v2 (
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
            INSERT INTO pending_sos_v2 (
              local_id, user_id, latitude, longitude, battery_level,
              is_duress, created_at, server_incident_id
            )
            SELECT
              local_id,
              CASE WHEN TRIM(user_id) = '' THEN NULL ELSE user_id END,
              latitude,
              longitude,
              battery_level,
              is_duress,
              created_at,
              server_incident_id
            FROM pending_sos
          ''');
          await db.execute('DROP TABLE pending_sos');
          await db.execute('ALTER TABLE pending_sos_v2 RENAME TO pending_sos');

          final audioCols = await db.rawQuery('PRAGMA table_info(pending_audio)');
          final hasUserIdCol = audioCols.any((c) => c['name'] == 'user_id');
          if (!hasUserIdCol) {
            await db.execute('ALTER TABLE pending_audio ADD COLUMN user_id TEXT');
          }
          await db.execute('''
            UPDATE pending_audio
            SET user_id = (
              SELECT pending_sos.user_id
              FROM pending_sos
              WHERE pending_sos.local_id = pending_audio.local_sos_id
            )
            WHERE user_id IS NULL AND local_sos_id IS NOT NULL
          ''');
        }
        if (oldVersion < 3) {
          // Non-destructive v2 -> v3 migration: preserve every queued SOS row, relax
          // latitude/longitude to nullable (never invent coords), and add honest location metadata.
          await db.execute('''
            CREATE TABLE pending_sos_v3 (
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
            INSERT INTO pending_sos_v3 (
              local_id, user_id, latitude, longitude, location_source,
              location_age_seconds, location_accuracy_m, location_captured_at,
              battery_level, is_duress, created_at, server_incident_id
            )
            SELECT
              local_id,
              user_id,
              CASE WHEN latitude = 0.0 AND longitude = 0.0 THEN NULL ELSE latitude END,
              CASE WHEN latitude = 0.0 AND longitude = 0.0 THEN NULL ELSE longitude END,
              CASE
                WHEN latitude IS NOT NULL AND longitude IS NOT NULL
                  AND NOT (latitude = 0.0 AND longitude = 0.0)
                THEN 'last_known'
                ELSE 'unavailable'
              END,
              NULL,
              NULL,
              CASE
                WHEN latitude IS NOT NULL AND longitude IS NOT NULL
                  AND NOT (latitude = 0.0 AND longitude = 0.0)
                THEN created_at
                ELSE NULL
              END,
              battery_level,
              is_duress,
              created_at,
              server_incident_id
            FROM pending_sos
          ''');
          await db.execute('DROP TABLE pending_sos');
          await db.execute('ALTER TABLE pending_sos_v3 RENAME TO pending_sos');
        }
        if (oldVersion < 4) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS pending_cancels (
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
        }
      },
    );

    return _db!;
  }

  Future<void> init() async {
    await _database();
    await _refreshStatus();
  }

  Future<void> cacheSanctuaries(List<CachedSanctuary> sanctuaries) async {
    final db = await _database();
    final batch = db.batch();
    batch.delete('cached_sanctuaries');
    for (final s in sanctuaries) {
      batch.insert(
        'cached_sanctuaries',
        s.toDbMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  Future<List<CachedSanctuary>> getCachedSanctuaries() async {
    final db = await _database();
    final rows = await db.query(
      'cached_sanctuaries',
      where: 'is_active = ?',
      whereArgs: [1],
    );
    return rows.map(CachedSanctuary.fromDbMap).toList();
  }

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
    final normalizedUserId =
        (userId != null && userId.trim().isNotEmpty) ? userId.trim() : null;
    final bool hasCoords = latitude != null &&
        longitude != null &&
        latitude.isFinite &&
        longitude.isFinite &&
        !(latitude == 0.0 && longitude == 0.0) &&
        locationSource != SosLocationFix.sourceUnavailable;

    final double? storedLat = hasCoords ? latitude : null;
    final double? storedLon = hasCoords ? longitude : null;
    final String storedSource =
        hasCoords ? locationSource : SosLocationFix.sourceUnavailable;
    final int? storedAge = hasCoords ? locationAgeSeconds : null;
    final double? storedAcc = hasCoords ? locationAccuracyM : null;

    final db = await _database();
    await db.insert(
      'pending_sos',
      {
        'local_id': localId,
        'user_id': normalizedUserId,
        'latitude': storedLat,
        'longitude': storedLon,
        'location_source': storedSource,
        'location_age_seconds': storedAge,
        'location_accuracy_m': storedAcc,
        'location_captured_at': locationCapturedAt,
        'battery_level': batteryLevel,
        'is_duress': isDuress ? 1 : 0,
        'created_at': createdAt,
        'server_incident_id': null,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await _refreshStatus();
  }

  Future<void> markPendingSosDuress(String localId) async {
    final db = await _database();
    await db.update(
      'pending_sos',
      {'is_duress': 1},
      where: 'local_id = ?',
      whereArgs: [localId],
    );
  }

  /// Links a previously unconfirmed local SOS ID to a known [serverIncidentId]
  /// (e.g. when cancel-by-client under duress reveals the server already had it).
  Future<void> markLocalSosSynced(
    String localId,
    String serverIncidentId, {
    String? userId,
  }) async {
    _syncedLocalToServerIds[localId] = serverIncidentId;
    final db = await _database();
    final batch = db.batch();
    if (userId != null && userId.trim().isNotEmpty) {
      batch.update(
        'pending_audio',
        {'incident_id': serverIncidentId},
        where: 'local_sos_id = ? AND user_id = ?',
        whereArgs: [localId, userId.trim()],
      );
      batch.delete(
        'pending_sos',
        where: 'local_id = ? AND user_id = ?',
        whereArgs: [localId, userId.trim()],
      );
    } else {
      batch.update(
        'pending_audio',
        {'incident_id': serverIncidentId},
        where: 'local_sos_id = ?',
        whereArgs: [localId],
      );
      batch.delete(
        'pending_sos',
        where: 'local_id = ?',
        whereArgs: [localId],
      );
    }
    await batch.commit(noResult: true);
    await _refreshStatus();
  }

  /// Persists an offline real-cancel or duress decision using an incident-scoped
  /// HMAC [OfflineCancelProof] (never storing the plaintext PIN) so reconnect sync
  /// applies the exact state even if the server already has the incident.
  Future<void> recordPendingOfflineCancel({
    required String targetId,
    String? clientSosId,
    String? serverIncidentId,
    required String userId,
    required OfflineCancelProof proof,
    bool isResolveConfirmDuress = false,
  }) async {
    final normalizedUserId = userId.trim();
    if (normalizedUserId.isEmpty) return;

    final String? effectiveClientSosId =
        clientSosId ?? (targetId.startsWith('OFFLINE_') ? targetId : null);

    if (proof.action == 'STOP_ALL') {
      _cancelledLocalIds.add(targetId);
      if (effectiveClientSosId != null) {
        _cancelledLocalIds.add(effectiveClientSosId);
      }
      _pausedForCancelLocalIds.remove(targetId);
      if (effectiveClientSosId != null) {
        _pausedForCancelLocalIds.remove(effectiveClientSosId);
      }
    }

    final inFlightCompleter = (_inFlightTriggerLocalId == targetId ||
            (effectiveClientSosId != null &&
                _inFlightTriggerLocalId == effectiveClientSosId))
        ? _inFlightTriggerCompleter
        : null;
    if (inFlightCompleter != null && !inFlightCompleter.isCompleted) {
      await inFlightCompleter.future;
    }

    final String? resolvedServerId = serverIncidentId ??
        _syncedLocalToServerIds[targetId] ??
        (effectiveClientSosId != null
            ? _syncedLocalToServerIds[effectiveClientSosId]
            : null);

    if (proof.action == 'FAKE_CANCEL_CONTINUE_SILENTLY' &&
        effectiveClientSosId != null) {
      await markPendingSosDuress(effectiveClientSosId);
      endPinVerification(effectiveClientSosId);
    }

    final db = await _database();
    final String dbAction = isResolveConfirmDuress
        ? 'RESOLVE_CONFIRM_DURESS'
        : proof.action;
    await db.insert(
      'pending_cancels',
      {
        'target_id': targetId,
        'client_sos_id': effectiveClientSosId,
        'server_incident_id': resolvedServerId,
        'user_id': normalizedUserId,
        'action': dbAction,
        'proof_nonce': proof.nonce,
        'proof_issued_at': proof.issuedAt,
        'proof_signature': proof.signature,
        'created_at': _nowProvider().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    if (proof.action == 'STOP_ALL' && effectiveClientSosId != null) {
      await cancelPendingSosAndDeleteAudio(effectiveClientSosId);
    } else {
      await _refreshStatus();
    }
  }

  /// Returns the server `incident_id` if [localId] has already flushed.
  String? resolveSyncedIncidentId(String localId) =>
      _syncedLocalToServerIds[localId];

  /// Pauses background flushing for [localId] while the user verifies a PIN,
  /// awaiting any already-in-flight trigger HTTP request for [localId] first.
  /// Returns the resolved server `incident_id` if the trigger already synced,
  /// or `null` if [localId] remains queued locally.
  Future<String?> beginPinVerification(String localId) async {
    _pausedForCancelLocalIds.add(localId);
    final inFlightCompleter = _inFlightTriggerLocalId == localId
        ? _inFlightTriggerCompleter
        : null;
    if (inFlightCompleter != null && !inFlightCompleter.isCompleted) {
      await inFlightCompleter.future;
    }
    final syncedId = _syncedLocalToServerIds[localId];
    if (syncedId != null) {
      _pausedForCancelLocalIds.remove(localId);
      return syncedId;
    }
    return null;
  }

  /// Releases the cancel hold for [localId] (e.g. wrong PIN, unreachable server,
  /// or duress PIN) so queued items can resume syncing normally.
  void endPinVerification(String localId) {
    if (!_cancelledLocalIds.contains(localId)) {
      _pausedForCancelLocalIds.remove(localId);
    }
  }

  /// Prevents [localId] from being flushed or accepting late final audio chunks
  /// while [AudioEvidenceService.stop] winds down prior to atomic DB deletion.
  void markLocalSosCancelled(String localId) {
    _cancelledLocalIds.add(localId);
    _pausedForCancelLocalIds.remove(localId);
  }

  /// Atomically deletes a cancelled `OFFLINE_` SOS and all its queued audio
  /// chunks (both `pending_audio` rows and `.m4a` files on disk), then refreshes
  /// `statusNotifier`. Used when a real-PIN cancel stops a queued SOS.
  Future<void> cancelPendingSosAndDeleteAudio(String localId) async {
    _cancelledLocalIds.add(localId);
    _pausedForCancelLocalIds.remove(localId);

    final inFlightCompleter = _inFlightTriggerLocalId == localId
        ? _inFlightTriggerCompleter
        : null;
    if (inFlightCompleter != null && !inFlightCompleter.isCompleted) {
      await inFlightCompleter.future;
    }

    final db = await _database();
    final List<String> filePaths = await db.transaction((txn) async {
      final audioRows = await txn.query(
        'pending_audio',
        columns: ['file_path'],
        where: 'local_sos_id = ?',
        whereArgs: [localId],
      );
      final paths = audioRows
          .map((row) => row['file_path']?.toString())
          .whereType<String>()
          .toList();

      await txn.delete(
        'pending_audio',
        where: 'local_sos_id = ?',
        whereArgs: [localId],
      );
      await txn.delete(
        'pending_sos',
        where: 'local_id = ?',
        whereArgs: [localId],
      );
      return paths;
    });

    for (final path in filePaths) {
      try {
        final file = File(path);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
    await _refreshStatus();
  }

  Future<void> enqueuePendingAudio({
    String? localSosId,
    String? incidentId,
    String? userId,
    required String filePath,
    required int chunkIndex,
    required String sha256Hash,
    required String recordedAt,
  }) async {
    if (localSosId != null && _cancelledLocalIds.contains(localSosId)) {
      try {
        final file = File(filePath);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
      return;
    }

    final resolvedIncidentId = incidentId ??
        (localSosId != null ? _syncedLocalToServerIds[localSosId] : null);
    final db = await _database();

    String? resolvedUserId =
        (userId != null && userId.trim().isNotEmpty) ? userId.trim() : null;
    if (resolvedUserId == null && localSosId != null) {
      final matches = await db.query(
        'pending_sos',
        columns: ['user_id'],
        where: 'local_id = ?',
        whereArgs: [localSosId],
        limit: 1,
      );
      if (matches.isNotEmpty) {
        final raw = matches.first['user_id']?.toString().trim() ?? '';
        if (raw.isNotEmpty) resolvedUserId = raw;
      }
    }

    await db.insert('pending_audio', {
      'local_sos_id': localSosId,
      'incident_id': resolvedIncidentId,
      'user_id': resolvedUserId,
      'file_path': filePath,
      'chunk_index': chunkIndex,
      'sha256_hash': sha256Hash,
      'recorded_at': recordedAt,
    });
    await _refreshStatus();
  }

  Future<void> startConnectivityMonitor({
    required String Function() getBaseUrl,
    required String? Function() getCurrentUserId,
    required bool Function() hasActiveToken,
    void Function(String localId, SosTriggerResult result)? onSosSynced,
    VoidCallback? onReconnected,
  }) async {
    await init();
    if (Platform.environment['FLUTTER_TEST'] == 'true') {
      return;
    }
    try {
      final current = await Connectivity().checkConnectivity();
      _isOffline = current.every((r) => r == ConnectivityResult.none);
      await _refreshStatus();
    } catch (_) {
      // Ignore in widget tests where connectivity platform channel is mocked/absent
    }

    await _connectivitySub?.cancel();
    _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
      final offline = results.every((r) => r == ConnectivityResult.none);
      _isOffline = offline;
      unawaited(_refreshStatus());

      if (!offline) {
        onReconnected?.call();
        unawaited(
          flushPending(
            baseUrl: getBaseUrl(),
            currentUserId: getCurrentUserId(),
            hasActiveToken: hasActiveToken(),
            onSosSynced: onSosSynced,
          ),
        );
      }
    });
  }

  Future<int> flushPending({
    required String baseUrl,
    String? currentUserId,
    bool hasActiveToken = true,
    http.Client? client,
    void Function(String localId, SosTriggerResult result)? onSosSynced,
  }) async {
    final normalizedUserId = currentUserId?.trim() ?? '';
    if (normalizedUserId.isEmpty || !hasActiveToken) {
      await _refreshStatus();
      return 0;
    }
    if (_isFlushing) return 0;
    _isFlushing = true;
    int syncedCount = 0;

    await _refreshStatus();

    try {
      final db = await _database();

      // 1. Flush queued SOS triggers ONLY for the currently authenticated student.
      // Rows with NULL user_id (triggered before any login) or belonging to a different
      // student are left untouched in SQLite and never reassigned.
      final pendingSosRows = await db.query(
        'pending_sos',
        where: 'server_incident_id IS NULL AND user_id = ?',
        whereArgs: [normalizedUserId],
      );

      for (final row in pendingSosRows) {
        final localId = row['local_id'] as String;
        if (_pausedForCancelLocalIds.contains(localId) ||
            _cancelledLocalIds.contains(localId)) {
          continue;
        }
        final triggerCompleter = Completer<void>();
        _inFlightTriggerLocalId = localId;
        _inFlightTriggerCompleter = triggerCompleter;
        try {
          final rawBattery = row['battery_level'] as num?;
          final rawLat = row['latitude'] as num?;
          final rawLon = row['longitude'] as num?;
          final bool rowHasCoords = rawLat != null &&
              rawLon != null &&
              !(rawLat.toDouble() == 0.0 && rawLon.toDouble() == 0.0);
          final String rowSource = rowHasCoords
              ? ((row['location_source'] as String?) ?? SosLocationFix.sourceLastKnown)
              : SosLocationFix.sourceUnavailable;

          int? resolvedAge = (row['location_age_seconds'] as num?)?.toInt();
          final rawCaptured = row['location_captured_at'] as String?;
          if (rowHasCoords && rawCaptured != null) {
            final parsedCapture = DateTime.tryParse(rawCaptured);
            if (parsedCapture != null) {
              resolvedAge = math.max(
                resolvedAge ?? 0,
                math.max(0, _nowProvider().difference(parsedCapture.toUtc()).inSeconds),
              );
            }
          }

          final result = await ApiService.triggerSos(
            rawBaseUrl: baseUrl,
            clientSosId: localId,
            latitude: rowHasCoords ? rawLat.toDouble() : null,
            longitude: rowHasCoords ? rawLon.toDouble() : null,
            locationSource: rowSource,
            locationAccuracyM: (row['location_accuracy_m'] as num?)?.toDouble(),
            locationAgeSeconds: rowHasCoords ? resolvedAge : null,
            batteryLevel: rawBattery?.toInt(),
            timestamp: row['created_at'] as String?,
            isDuress: ((row['is_duress'] as num?) ?? 0) == 1,
            client: client,
          );

          _syncedLocalToServerIds[localId] = result.incidentId;

          final batch = db.batch();
          batch.update(
            'pending_audio',
            {'incident_id': result.incidentId},
            where: 'local_sos_id = ? AND user_id = ?',
            whereArgs: [localId, normalizedUserId],
          );
          batch.delete(
            'pending_sos',
            where: 'local_id = ? AND user_id = ?',
            whereArgs: [localId, normalizedUserId],
          );
          await batch.commit(noResult: true);

          syncedCount++;
          onSosSynced?.call(localId, result);
        } catch (_) {
          // Stop flushing on network error or 401 while keeping queued rows intact
          break;
        } finally {
          if (_inFlightTriggerLocalId == localId) {
            _inFlightTriggerLocalId = null;
            _inFlightTriggerCompleter = null;
          }
          if (!triggerCompleter.isCompleted) {
            triggerCompleter.complete();
          }
        }
      }

      // 2. Flush pending audio chunks ONLY for the currently authenticated student
      final pendingAudioRows = await db.query(
        'pending_audio',
        where: 'incident_id IS NOT NULL AND user_id = ?',
        whereArgs: [normalizedUserId],
        orderBy: 'id ASC',
      );

      for (final row in pendingAudioRows) {
        final localSosId = row['local_sos_id'] as String?;
        if (localSosId != null &&
            (_pausedForCancelLocalIds.contains(localSosId) ||
                _cancelledLocalIds.contains(localSosId))) {
          continue;
        }
        final rowId = row['id'] as int;
        final incidentId = row['incident_id'] as String;
        final filePath = row['file_path'] as String;
        final chunkIndex = (row['chunk_index'] as num).toInt();
        final sha256Hash = row['sha256_hash'] as String;
        final recordedAt = row['recorded_at'] as String;

        final file = File(filePath);
        if (!await file.exists()) {
          await db.delete('pending_audio', where: 'id = ?', whereArgs: [rowId]);
          continue;
        }

        try {
          final uploadRes = await ApiService.uploadAudioChunk(
            rawBaseUrl: baseUrl,
            incidentId: incidentId,
            filePath: filePath,
            chunkIndex: chunkIndex,
            sha256Hash: sha256Hash,
            recordedAt: recordedAt,
            client: client,
          );

          if (uploadRes.status == 'saved') {
            await db.delete(
              'pending_audio',
              where: 'id = ?',
              whereArgs: [rowId],
            );
            try {
              if (await file.exists()) await file.delete();
            } catch (_) {}
            syncedCount++;
          }
        } catch (_) {
          // Keep file & SQLite row intact for next reconnect/re-login retry
          break;
        }
      }

      // 3. Flush persisted offline real-cancel and duress state cleanly via scoped HMAC proofs
      final pendingCancelRows = await db.query(
        'pending_cancels',
        where: 'user_id = ?',
        whereArgs: [normalizedUserId],
        orderBy: 'created_at ASC',
      );

      for (final row in pendingCancelRows) {
        final targetId = row['target_id'] as String;
        final clientSosId = row['client_sos_id'] as String?;
        final serverIncidentId = row['server_incident_id'] as String?;
        final rowAction = row['action'] as String;
        final bool isResolveConfirmDuress =
            rowAction == 'RESOLVE_CONFIRM_DURESS';
        final String proofAction = isResolveConfirmDuress
            ? 'FAKE_CANCEL_CONTINUE_SILENTLY'
            : rowAction;

        // If a queued duress SOS failed to trigger in step 1, wait until step 1
        // delivers it before sending a cancel-by-client duress sync.
        if (proofAction == 'FAKE_CANCEL_CONTINUE_SILENTLY' &&
            serverIncidentId == null &&
            clientSosId != null) {
          final stillQueued = await db.query(
            'pending_sos',
            columns: ['local_id'],
            where: 'local_id = ? AND user_id = ?',
            whereArgs: [clientSosId, normalizedUserId],
            limit: 1,
          );
          if (stillQueued.isNotEmpty) {
            continue;
          }
        }

        final proof = OfflineCancelProof(
          targetId: targetId,
          action: proofAction,
          nonce: row['proof_nonce'] as String,
          issuedAt: row['proof_issued_at'] as String,
          signature: row['proof_signature'] as String,
        );

        try {
          if (isResolveConfirmDuress) {
            final targetInc = (serverIncidentId != null &&
                    serverIncidentId.trim().isNotEmpty)
                ? serverIncidentId
                : targetId;
            await ApiService.respondToResolveRequest(
              baseUrl: baseUrl,
              incidentId: targetInc,
              decision: 'confirm',
              offlineProof: proof,
              client: client,
            );
          } else if (serverIncidentId != null &&
              serverIncidentId.trim().isNotEmpty &&
              targetId == serverIncidentId) {
            await ApiService.cancelSos(
              baseUrl: baseUrl,
              incidentId: serverIncidentId,
              offlineProof: proof,
              client: client,
            );
          } else {
            final targetClientId =
                (clientSosId != null && targetId == clientSosId)
                    ? clientSosId
                    : targetId;
            await ApiService.cancelSosByClient(
              baseUrl: baseUrl,
              clientSosId: targetClientId,
              offlineProof: proof,
              client: client,
            );
          }

          await db.delete(
            'pending_cancels',
            where: 'target_id = ? AND user_id = ?',
            whereArgs: [targetId, normalizedUserId],
          );
          syncedCount++;
        } on ApiHttpException catch (e) {
          if (proofAction == 'STOP_ALL' && (e.statusCode == 404 || e.statusCode == 409)) {
            await db.delete(
              'pending_cancels',
              where: 'target_id = ? AND user_id = ?',
              whereArgs: [targetId, normalizedUserId],
            );
          } else {
            break;
          }
        } catch (_) {
          break;
        }
      }

      if (syncedCount > 0) {
        _lastSyncNote = 'Synced $syncedCount queued item(s) cleanly';
      }
    } finally {
      _isFlushing = false;
      await _refreshStatus();
    }

    return syncedCount;
  }

  @visibleForTesting
  Future<List<Map<String, dynamic>>> debugDumpPendingSos() async {
    final db = await _database();
    return db.query('pending_sos', orderBy: 'created_at ASC');
  }

  @visibleForTesting
  Future<List<Map<String, dynamic>>> debugDumpPendingAudio() async {
    final db = await _database();
    return db.query('pending_audio', orderBy: 'id ASC');
  }

  @visibleForTesting
  Future<List<Map<String, dynamic>>> debugDumpPendingCancels() async {
    final db = await _database();
    return db.query('pending_cancels', orderBy: 'created_at ASC');
  }

  Future<void> _refreshStatus() async {
    final db = await _database();
    final sosCount = Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM pending_sos'),
        ) ??
        0;
    final audioCount = Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM pending_audio'),
        ) ??
        0;

    statusNotifier.value = OfflineQueueStatus(
      pendingSosCount: sosCount,
      pendingAudioCount: audioCount,
      isSyncing: _isFlushing,
      isOffline: _isOffline,
      lastSyncNote: _lastSyncNote,
    );
  }

  Future<void> close() async {
    await _connectivitySub?.cancel();
    _connectivitySub = null;
    if (_db != null && _db!.isOpen) {
      await _db!.close();
      _db = null;
    }
  }
}
