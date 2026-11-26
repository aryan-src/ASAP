import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'package:mobile_app/services/api_service.dart';
import 'package:mobile_app/services/local_geo_math.dart';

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
  Database? _db;
  bool _isFlushing = false;
  bool _isOffline = false;
  String? _lastSyncNote;

  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  final Map<String, String> _syncedLocalToServerIds = {};
  final ValueNotifier<OfflineQueueStatus> statusNotifier =
      ValueNotifier(const OfflineQueueStatus());

  OfflineQueueService({this.dbPathOverride});

  Future<Database> _database() async {
    if (_db != null && _db!.isOpen) {
      return _db!;
    }

    final dbPath =
        dbPathOverride ?? p.join(await getDatabasesPath(), 'asap_offline.db');

    _db = await openDatabase(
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

    // Seed default sanctuaries on initial creation if table is empty
    final count = Sqflite.firstIntValue(
          await _db!.rawQuery('SELECT COUNT(*) FROM cached_sanctuaries'),
        ) ??
        0;
    if (count == 0) {
      await cacheSanctuaries(LocalGeoMath.defaultSeedSanctuaries);
    }

    return _db!;
  }

  Future<void> init() async {
    await _database();
    await _refreshStatus();
  }

  Future<void> cacheSanctuaries(List<CachedSanctuary> sanctuaries) async {
    final db = await _database();
    final batch = db.batch();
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
    if (rows.isEmpty) {
      return LocalGeoMath.defaultSeedSanctuaries;
    }
    return rows.map(CachedSanctuary.fromDbMap).toList();
  }

  Future<void> enqueuePendingSos({
    required String localId,
    required String userId,
    required double latitude,
    required double longitude,
    int batteryLevel = 85,
    bool isDuress = false,
    required String createdAt,
  }) async {
    final db = await _database();
    await db.insert(
      'pending_sos',
      {
        'local_id': localId,
        'user_id': userId,
        'latitude': latitude,
        'longitude': longitude,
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

  Future<void> discardPendingSosIfEmpty(String localId) async {
    final db = await _database();
    final audioCount = Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM pending_audio WHERE local_sos_id = ?',
            [localId],
          ),
        ) ??
        0;
    if (audioCount == 0) {
      await db.delete(
        'pending_sos',
        where: 'local_id = ?',
        whereArgs: [localId],
      );
      await _refreshStatus();
    }
  }

  Future<void> enqueuePendingAudio({
    String? localSosId,
    String? incidentId,
    required String filePath,
    required int chunkIndex,
    required String sha256Hash,
    required String recordedAt,
  }) async {
    final resolvedIncidentId = incidentId ??
        (localSosId != null ? _syncedLocalToServerIds[localSosId] : null);
    final db = await _database();
    await db.insert('pending_audio', {
      'local_sos_id': localSosId,
      'incident_id': resolvedIncidentId,
      'file_path': filePath,
      'chunk_index': chunkIndex,
      'sha256_hash': sha256Hash,
      'recorded_at': recordedAt,
    });
    await _refreshStatus();
  }

  Future<void> startConnectivityMonitor({
    required String Function() getBaseUrl,
    void Function(String localId, SosTriggerResult result)? onSosSynced,
  }) async {
    await init();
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
        unawaited(
          flushPending(
            baseUrl: getBaseUrl(),
            onSosSynced: onSosSynced,
          ),
        );
      }
    });
  }

  Future<int> flushPending({
    required String baseUrl,
    http.Client? client,
    void Function(String localId, SosTriggerResult result)? onSosSynced,
  }) async {
    if (_isFlushing) return 0;
    _isFlushing = true;
    int syncedCount = 0;

    await _refreshStatus();

    try {
      final db = await _database();

      // 1. Flush queued SOS triggers first so queued audio clips get real incident_ids
      final pendingSosRows = await db.query(
        'pending_sos',
        where: 'server_incident_id IS NULL',
      );

      for (final row in pendingSosRows) {
        final localId = row['local_id'] as String;
        try {
          final result = await ApiService.triggerSos(
            rawBaseUrl: baseUrl,
            userId: row['user_id'] as String,
            latitude: (row['latitude'] as num).toDouble(),
            longitude: (row['longitude'] as num).toDouble(),
            batteryLevel: (row['battery_level'] as num).toInt(),
            isDuress: ((row['is_duress'] as num?) ?? 0) == 1,
            client: client,
          );

          _syncedLocalToServerIds[localId] = result.incidentId;

          final batch = db.batch();
          batch.update(
            'pending_audio',
            {'incident_id': result.incidentId},
            where: 'local_sos_id = ?',
            whereArgs: [localId],
          );
          batch.delete(
            'pending_sos',
            where: 'local_id = ?',
            whereArgs: [localId],
          );
          await batch.commit(noResult: true);

          syncedCount++;
          onSosSynced?.call(localId, result);
        } catch (_) {
          // Stop flushing if backend is still unreachable
          break;
        }
      }

      // 2. Flush all pending audio chunks that now have a real server incident_id
      final pendingAudioRows = await db.query(
        'pending_audio',
        where: 'incident_id IS NOT NULL',
        orderBy: 'id ASC',
      );

      for (final row in pendingAudioRows) {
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
          // Keep file & SQLite row intact for next reconnect retry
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
