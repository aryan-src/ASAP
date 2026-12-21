import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:asap_core/asap_core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_app/services/offline_queue_service.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

/// Injectable audio recorder abstraction so tests can supply a fake recorder
/// while production uses the real `record` plugin with zero silent suppression.
abstract class AudioRecorderClient {
  Future<bool> hasPermission();
  Future<void> start(RecordConfig config, {required String path});
  Future<bool> isRecording();
  Future<String?> stop();
  Future<void> dispose();
}

class _RealAudioRecorderClient implements AudioRecorderClient {
  final AudioRecorder _inner = AudioRecorder();

  @override
  Future<bool> hasPermission() => _inner.hasPermission();

  @override
  Future<void> start(RecordConfig config, {required String path}) =>
      _inner.start(config, path: path);

  @override
  Future<bool> isRecording() => _inner.isRecording();

  @override
  Future<String?> stop() => _inner.stop();

  @override
  Future<void> dispose() => _inner.dispose();
}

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

  bool get hasRecordingFailure => !isRecording && errorMessage != null;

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

  final AudioRecorderClient _recorder;
  final OfflineQueueService _offlineQueue;
  final http.Client? httpClient;
  final Future<Directory> Function() _directoryProvider;
  final Future<List<int>?> Function(String path) _fileReader;
  final Future<void> Function(String path) _fileDeleter;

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
  String? _userId;
  String? _authToken;
  void Function(AudioEvidenceState)? _onStatusChanged;
  void Function(int nextChunkIndex)? _onChunkIndexAdvanced;
  VoidCallback? _onIncidentClosed;

  AudioEvidenceService({
    OfflineQueueService? offlineQueue,
    AudioRecorderClient? recorder,
    this.httpClient,
    Future<Directory> Function()? directoryProvider,
    Future<List<int>?> Function(String path)? fileReader,
    Future<void> Function(String path)? fileDeleter,
  })  : _offlineQueue = offlineQueue ?? OfflineQueueService.instance,
        _recorder = recorder ?? _RealAudioRecorderClient(),
        _directoryProvider =
            directoryProvider ?? getApplicationDocumentsDirectory,
        _fileReader = fileReader ?? _defaultFileReader,
        _fileDeleter = fileDeleter ?? _defaultFileDeleter;

  static Future<List<int>?> _defaultFileReader(String path) async {
    final File file = File(path);
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  static Future<void> _defaultFileDeleter(String path) async {
    final File file = File(path);
    if (await file.exists()) {
      await file.delete();
    }
  }

  void _logAudioFailure(String contextLabel, Object error) {
    final errorSummary = error is PlatformException
        ? '${error.runtimeType}(${error.code})'
        : '${error.runtimeType}';
    developer.log('$contextLabel: $errorSummary', name: 'asap.audio');
  }

  bool get isRecording => _active;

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

  void updateAuthToken(String? authToken) {
    _authToken = (authToken != null && authToken.trim().isNotEmpty)
        ? authToken.trim()
        : null;
  }

  Future<void> start({
    required String baseUrl,
    required String incidentId,
    String? localSosId,
    String? userId,
    String? authToken,
    int initialChunkIndex = 1,
    required void Function(AudioEvidenceState) onStatusChanged,
    void Function(int nextChunkIndex)? onChunkIndexAdvanced,
    VoidCallback? onIncidentClosed,
  }) async {
    await stop();
    _onStatusChanged = onStatusChanged;
    _onChunkIndexAdvanced = onChunkIndexAdvanced;
    _onIncidentClosed = onIncidentClosed;

    final bool hasPermission;
    try {
      hasPermission = await _recorder.hasPermission();
    } catch (e) {
      _logAudioFailure('Microphone permission check failed', e);
      _active = false;
      _errorMessage = 'Audio not recording — Microphone permission error';
      _emit();
      return;
    }
    if (!hasPermission) {
      developer.log(
        'Microphone permission denied; SOS active without audio',
        name: 'asap.audio',
      );
      _active = false;
      _errorMessage = 'Audio not recording — Microphone permission denied';
      _emit();
      return;
    }

    _active = true;
    _rotating = false;
    _chunkIndex = initialChunkIndex < 1 ? 1 : initialChunkIndex;
    _elapsedSeconds = 0;
    _uploadedCount = 0;
    _verifiedCount = 0;
    _queuedOfflineCount = 0;
    _errorMessage = null;
    _baseUrl = baseUrl;
    _incidentId = incidentId;
    _localSosId = localSosId;
    _userId = userId;
    _authToken = (authToken != null && authToken.trim().isNotEmpty)
        ? authToken.trim()
        : null;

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
      _logAudioFailure('Audio recording failed to start', e);
      _active = false;
      _errorMessage = 'Audio not recording — Recorder unavailable';
      _emit();
    }
  }

  Future<void> _startChunk(int index) async {
    final Directory docsDir = await _directoryProvider();
    final Directory audioDir = Directory('${docsDir.path}/asap_audio');
    if (!audioDir.existsSync()) {
      audioDir.createSync(recursive: true);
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

      // Immediately start next 30-second clip to prevent gaps and persist next chunk index
      _chunkIndex++;
      _onChunkIndexAdvanced?.call(_chunkIndex);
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
      _logAudioFailure('Audio chunk rotation failed', e);
      _active = false;
      _errorMessage = 'Audio not recording — Recorder interrupted';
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
    } catch (e) {
      _logAudioFailure('Audio recorder stop failed', e);
      stoppedPath = null;
      _errorMessage ??= 'Audio not recording — Recorder halted';
    }
    _emit();

    if (stoppedPath != null) {
      if (secondsRecorded >= minStopUploadSeconds) {
        _onChunkIndexAdvanced?.call(finalChunk + 1);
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
      final List<int>? bytes = await _fileReader(path);
      if (bytes == null) return;
      if (bytes.isEmpty) {
        await _deleteFileQuietly(path);
        return;
      }

      sha256Hash = sha256.convert(bytes).toString();

      if (incidentId.startsWith('OFFLINE_')) {
        await _offlineQueue.enqueuePendingAudio(
          localSosId: _localSosId ?? incidentId,
          incidentId: null,
          userId: _userId,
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
        fileBytes: bytes,
        authToken: _authToken,
        client: httpClient,
      );

      _uploadedCount++;
      if (result.hashVerified) {
        _verifiedCount++;
      }
      _errorMessage = null;

      if (result.status == 'saved') {
        await _deleteFileQuietly(path);
      }
      if (result.incidentClosed) {
        _onIncidentClosed?.call();
      }
    } catch (_) {
      // Keep local .m4a clip and enqueue for auto-upload when signal returns
      if (sha256Hash != null) {
        await _offlineQueue.enqueuePendingAudio(
          localSosId: _localSosId,
          incidentId: incidentId.startsWith('OFFLINE_') ? null : incidentId,
          userId: _userId,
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
      await _fileDeleter(path);
    } catch (_) {
      // Ignore cleanup errors on files
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _active = false;
    _ticker?.cancel();
    _ticker = null;
    try {
      await _recorder.dispose();
    } catch (e) {
      _logAudioFailure('Audio recorder dispose failed', e);
      rethrow;
    }
  }
}
