import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import 'package:mobile_app/services/api_service.dart';

class AudioEvidenceState {
  final bool isRecording;
  final int currentChunkIndex;
  final int elapsedSeconds;
  final int chunkDurationSeconds;
  final int uploadedCount;
  final int verifiedCount;
  final String? errorMessage;

  const AudioEvidenceState({
    this.isRecording = false,
    this.currentChunkIndex = 1,
    this.elapsedSeconds = 0,
    this.chunkDurationSeconds = 30,
    this.uploadedCount = 0,
    this.verifiedCount = 0,
    this.errorMessage,
  });

  String get statusSummary {
    if (errorMessage != null && !isRecording) {
      return errorMessage!;
    }
    if (isRecording) {
      final base =
          'Recording Clip #$currentChunkIndex (${elapsedSeconds}s / ${chunkDurationSeconds}s) '
          '• Uploaded & Verified: $verifiedCount';
      return errorMessage != null ? '$base ($errorMessage)' : base;
    }
    if (uploadedCount > 0) {
      return 'Audio stopped • Uploaded & Verified: $verifiedCount';
    }
    return 'Audio standby';
  }
}

class AudioEvidenceService {
  static const int chunkSeconds = 30;
  static const int minStopUploadSeconds = 2;

  final AudioRecorder _recorder = AudioRecorder();

  Timer? _ticker;
  bool _active = false;
  bool _rotating = false;
  bool _disposed = false;

  int _chunkIndex = 1;
  int _elapsedSeconds = 0;
  int _uploadedCount = 0;
  int _verifiedCount = 0;
  String? _errorMessage;

  String? _baseUrl;
  String? _incidentId;
  void Function(AudioEvidenceState)? _onStatusChanged;

  AudioEvidenceState _snapshot() {
    return AudioEvidenceState(
      isRecording: _active,
      currentChunkIndex: _chunkIndex,
      elapsedSeconds: _elapsedSeconds,
      chunkDurationSeconds: chunkSeconds,
      uploadedCount: _uploadedCount,
      verifiedCount: _verifiedCount,
      errorMessage: _errorMessage,
    );
  }

  void _emit() {
    if (!_disposed) {
      _onStatusChanged?.call(_snapshot());
    }
  }

  Future<void> start({
    required String baseUrl,
    required String incidentId,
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
    _errorMessage = null;
    _baseUrl = baseUrl;
    _incidentId = incidentId;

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
      _errorMessage = 'Audio start failed: ${e.toString().replaceFirst('Exception: ', '')}';
      _emit();
    }
  }

  Future<void> _startChunk(int index) async {
    final Directory tempDir = await getTemporaryDirectory();
    final String path =
        '${tempDir.path}/asap_${_incidentId}_chunk_$index.m4a';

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
          await _hashUploadAndCleanup(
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

      // Hash & upload completed clip in the background
      if (stoppedPath != null) {
        unawaited(
          _hashUploadAndCleanup(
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
        await _hashUploadAndCleanup(
          path: stoppedPath,
          chunkIndex: finalChunk,
          recordedAt: recordedAt,
        );
      } else {
        await _deleteFileQuietly(stoppedPath);
      }
    }
  }

  Future<void> _hashUploadAndCleanup({
    required String path,
    required int chunkIndex,
    required String recordedAt,
  }) async {
    final String? baseUrl = _baseUrl;
    final String? incidentId = _incidentId;
    if (baseUrl == null || incidentId == null) return;

    try {
      final File file = File(path);
      if (!await file.exists()) return;

      final List<int> bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        await _deleteFileQuietly(path);
        return;
      }

      final String sha256Hash = sha256.convert(bytes).toString();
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
    } catch (e) {
      _errorMessage = 'Upload failed (clip #$chunkIndex)';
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
      // Ignore cleanup errors on temp files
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
