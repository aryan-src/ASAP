import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import 'package:mobile_app/services/api_service.dart';
import 'package:mobile_app/services/offline_queue_service.dart';

class AudioEvidenceState {
  final bool isRecording;
  final int currentChunkIndex;
  final int elapsedSeconds;
  final int chunkDurationSeconds;
  final int uploadedCount;
  final int verifiedCount;
  final int queuedOfflineCount;
  final String? errorMessage;

  const AudioEvidenceState({
    this.isRecording = false,
    this.currentChunkIndex = 1,
    this.elapsedSeconds = 0,
    this.chunkDurationSeconds = 30,
    this.uploadedCount = 0,
    this.verifiedCount = 0,
    this.queuedOfflineCount = 0,
    this.errorMessage,
  });

  String get statusSummary {
    if (errorMessage != null && !isRecording) {
      return errorMessage!;
    }
    if (isRecording) {
      final base =
          'Recording Clip #$currentChunkIndex (${elapsedSeconds}s / ${chunkDurationSeconds}s) '
          '• Verified: $verifiedCount';
      final queuedSuffix =
          queuedOfflineCount > 0 ? ' • Queued Offline: $queuedOfflineCount' : '';
      return errorMessage != null
          ? '$base$queuedSuffix ($errorMessage)'
          : '$base$queuedSuffix';
    }
    if (uploadedCount > 0 || queuedOfflineCount > 0) {
      return 'Audio stopped • Verified: $verifiedCount • Queued: $queuedOfflineCount';
    }
    return 'Audio standby';
  }
}

class AudioEvidenceService {
  static const int chunkSeconds = 30;
  static const int minStopUploadSeconds = 2;

  final AudioRecorder _recorder = AudioRecorder();
  final OfflineQueueService _offlineQueue;

  Timer? _ticker;
  bool _active = false;
  bool _rotating = false;
  bool _disposed = false;

  int _chunkIndex = 1;
  int _elapsedSeconds = 0;
  int _uploadedCount = 0;
  int _verifiedCount = 0;
  int _queuedOfflineCount = 0;
  String? _errorMessage;

  String? _baseUrl;
  String? _incidentId;
  String? _localSosId;
  void Function(AudioEvidenceState)? _onStatusChanged;

  AudioEvidenceService({OfflineQueueService? offlineQueue})
      : _offlineQueue = offlineQueue ?? OfflineQueueService.instance;

  AudioEvidenceState _snapshot() {
    return AudioEvidenceState(
      isRecording: _active,
      currentChunkIndex: _chunkIndex,
      elapsedSeconds: _elapsedSeconds,
      chunkDurationSeconds: chunkSeconds,
      uploadedCount: _uploadedCount,
      verifiedCount: _verifiedCount,
      queuedOfflineCount: _queuedOfflineCount,
      errorMessage: _errorMessage,
    );
  }

  void _emit() {
    if (!_disposed) {
      _onStatusChanged?.call(_snapshot());
    }
  }

  /// Updates the active incident ID once an offline SOS syncs with FastAPI.
  void updateSyncedIncidentId(String newIncidentId) {
    _incidentId = newIncidentId;
    _emit();
  }

  Future<void> start({
    required String baseUrl,
    required String incidentId,
    String? localSosId,
    required void Function(AudioEvidenceState) onStatusChanged,
  }) async {
    await stop();
    _onStatusChanged = onStatusChanged;

    final bool hasPermission = await _recorder.hasPermission();
    if (!hasPermission) {
      _active = false;
      _errorMessage = 'Mic permission denied — SOS active without audio';
      _emit();
      return;
    }

    _active = true;
    _rotating = false;
    _chunkIndex = 1;
    _elapsedSeconds = 0;
    _uploadedCount = 0;
    _verifiedCount = 0;
    _queuedOfflineCount = 0;
    _errorMessage = null;
    _baseUrl = baseUrl;
    _incidentId = incidentId;
    _localSosId = localSosId;

    try {
      await _startChunk(_chunkIndex);
      _emit();

      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!_active || _rotating || _disposed) return;
        _elapsedSeconds++;
        if (_elapsedSeconds >= chunkSeconds) {
          unawaited(_rotateChunk());
        } else {
          _emit();
        }
      });
    } catch (e) {
      _active = false;
      _errorMessage =
          'Audio start failed: ${e.toString().replaceFirst('Exception: ', '')}';
      _emit();
    }
  }

  Future<void> _startChunk(int index) async {
    final Directory docsDir = await getApplicationDocumentsDirectory();
    final Directory audioDir = Directory('${docsDir.path}/asap_audio');
    if (!await audioDir.exists()) {
      await audioDir.create(recursive: true);
    }

    final String safePrefix =
        (_incidentId ?? _localSosId ?? 'sos').replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final String path =
        '${audioDir.path}/asap_${safePrefix}_chunk_${index}_${DateTime.now().millisecondsSinceEpoch}.m4a';

    await _recorder.start(
      const RecordConfig(
        encoder: AudioEncoder.aacLc,
        bitRate: 64000,
        sampleRate: 44100,
        numChannels: 1,
      ),
      path: path,
    );
  }

  Future<void> _rotateChunk() async {
    if (_rotating || !_active) return;
    _rotating = true;

    try {
      final int finishedChunk = _chunkIndex;
      final String recordedAt = DateTime.now().toUtc().toIso8601String();
      final String? stoppedPath = await _recorder.stop();

      if (!_active || _disposed) {
        if (stoppedPath != null && _elapsedSeconds >= minStopUploadSeconds) {
          await _hashUploadOrQueue(
            path: stoppedPath,
            chunkIndex: finishedChunk,
            recordedAt: recordedAt,
          );
        } else {
          await _deleteFileQuietly(stoppedPath);
        }
        return;
      }

      // Immediately start next 30-second clip to prevent gaps
      _chunkIndex++;
      _elapsedSeconds = 0;
      await _startChunk(_chunkIndex);
      _emit();

      // Hash & upload (or store offline) in the background
      if (stoppedPath != null) {
        unawaited(
          _hashUploadOrQueue(
            path: stoppedPath,
            chunkIndex: finishedChunk,
            recordedAt: recordedAt,
          ),
        );
      }
    } catch (e) {
      _errorMessage = 'Chunk rotate error: $e';
      _emit();
    } finally {
      _rotating = false;
    }
  }

  Future<void> stop() async {
    _ticker?.cancel();
    _ticker = null;

    if (!_active) {
      return;
    }

    _active = false;
    final int secondsRecorded = _elapsedSeconds;
    final int finalChunk = _chunkIndex;
    final String recordedAt = DateTime.now().toUtc().toIso8601String();

    String? stoppedPath;
    try {
      if (await _recorder.isRecording()) {
        stoppedPath = await _recorder.stop();
      }
    } catch (_) {
      stoppedPath = null;
    }
    _emit();

    if (stoppedPath != null) {
      if (secondsRecorded >= minStopUploadSeconds) {
        await _hashUploadOrQueue(
          path: stoppedPath,
          chunkIndex: finalChunk,
          recordedAt: recordedAt,
        );
      } else {
        await _deleteFileQuietly(stoppedPath);
      }
    }
  }

  Future<void> _hashUploadOrQueue({
    required String path,
    required int chunkIndex,
    required String recordedAt,
  }) async {
    final String? baseUrl = _baseUrl;
    final String? incidentId = _incidentId;
    if (baseUrl == null || incidentId == null) return;

    String? sha256Hash;
    try {
      final File file = File(path);
      if (!await file.exists()) return;

      final List<int> bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        await _deleteFileQuietly(path);
        return;
      }

      sha256Hash = sha256.convert(bytes).toString();

      if (incidentId.startsWith('OFFLINE_')) {
        await _offlineQueue.enqueuePendingAudio(
          localSosId: _localSosId ?? incidentId,
          incidentId: null,
          filePath: path,
          chunkIndex: chunkIndex,
          sha256Hash: sha256Hash,
          recordedAt: recordedAt,
        );
        _queuedOfflineCount++;
        _errorMessage = null;
        return;
      }

      final AudioUploadResult result = await ApiService.uploadAudioChunk(
        rawBaseUrl: baseUrl,
        incidentId: incidentId,
        filePath: path,
        chunkIndex: chunkIndex,
        sha256Hash: sha256Hash,
        recordedAt: recordedAt,
      );

      _uploadedCount++;
      if (result.hashVerified) {
        _verifiedCount++;
      }
      _errorMessage = null;

      if (result.status == 'saved') {
        await _deleteFileQuietly(path);
      }
    } catch (_) {
      // Keep local .m4a clip and enqueue for auto-upload when signal returns
      if (sha256Hash != null) {
        await _offlineQueue.enqueuePendingAudio(
          localSosId: _localSosId,
          incidentId: incidentId.startsWith('OFFLINE_') ? null : incidentId,
          filePath: path,
          chunkIndex: chunkIndex,
          sha256Hash: sha256Hash,
          recordedAt: recordedAt,
        );
        _queuedOfflineCount++;
        _errorMessage = 'Queued offline';
      } else {
        _errorMessage = 'Upload failed (clip #$chunkIndex)';
      }
    } finally {
      _emit();
    }
  }

  Future<void> _deleteFileQuietly(String? path) async {
    if (path == null) return;
    try {
      final File file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {
      // Ignore cleanup errors on files
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _active = false;
    _ticker?.cancel();
    _ticker = null;
    await _recorder.dispose();
  }
}
