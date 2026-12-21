import 'dart:async';

import 'package:asap_core/asap_core.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';

/// Thin adapter around `just_audio.AudioPlayer` so signed-URL refresh and
/// playback retries can be unit-tested cleanly without native platform channels.
abstract class GuardAudioPlayerAdapter {
  Stream<bool> get playingStream;
  Stream<Duration> get positionStream;
  Stream<Duration?> get durationStream;
  Stream<void> get completedStream;
  bool get isPlaying;

  Future<void> setUrl(String url);
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> dispose();
}

class JustAudioPlayerAdapter implements GuardAudioPlayerAdapter {
  final AudioPlayer _player;

  JustAudioPlayerAdapter({AudioPlayer? player})
      : _player = player ?? AudioPlayer();

  @override
  Stream<bool> get playingStream => _player.playingStream;

  @override
  Stream<Duration> get positionStream => _player.positionStream;

  @override
  Stream<Duration?> get durationStream => _player.durationStream;

  @override
  Stream<void> get completedStream => _player.processingStateStream
      .where((state) => state == ProcessingState.completed)
      .map((_) {});

  @override
  bool get isPlaying => _player.playing;

  @override
  Future<void> setUrl(String url) => _player.setUrl(url);

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> dispose() => _player.dispose();
}

/// Manages private audio evidence fetching (10-minute signed URLs), proactive
/// refresh before expiry, single retry on expired-URL playback failure, and
/// playback state for an incident detail view. Never logs signed URLs.
class GuardAudioController extends ChangeNotifier {
  final String baseUrl;
  final String incidentId;
  final Future<String?> Function() authTokenProvider;
  final GuardAudioPlayerAdapter _player;
  final http.Client? httpClient;
  final DateTime Function() _nowUtc;

  final List<StreamSubscription<dynamic>> _subs = <StreamSubscription<dynamic>>[];

  List<AudioSignedChunk> _chunks = const <AudioSignedChunk>[];
  bool _loading = false;
  bool _disposed = false;
  int? _activeChunkIndex;
  bool _isPlaying = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  String? _error;

  GuardAudioController({
    required this.baseUrl,
    required this.incidentId,
    required this.authTokenProvider,
    GuardAudioPlayerAdapter? player,
    this.httpClient,
    DateTime Function()? nowUtc,
  })  : _player = player ?? JustAudioPlayerAdapter(),
        _nowUtc = nowUtc ?? (() => DateTime.now().toUtc()) {
    _subs.add(
      _player.playingStream.listen((playing) {
        if (_disposed) return;
        _isPlaying = playing;
        notifyListeners();
      }),
    );
    _subs.add(
      _player.positionStream.listen((pos) {
        if (_disposed) return;
        _position = pos;
        notifyListeners();
      }),
    );
    _subs.add(
      _player.durationStream.listen((dur) {
        if (_disposed || dur == null) return;
        _duration = dur;
        notifyListeners();
      }),
    );
    _subs.add(
      _player.completedStream.listen((_) {
        if (_disposed) return;
        _isPlaying = false;
        _position = Duration.zero;
        notifyListeners();
      }),
    );
  }

  List<AudioSignedChunk> get chunks => _chunks;
  bool get loading => _loading;
  int? get activeChunkIndex => _activeChunkIndex;
  bool get isPlaying => _isPlaying;
  Duration get position => _position;
  Duration get duration => _duration;
  String? get error => _error;

  bool isChunkExpiringSoon(AudioSignedChunk chunk) =>
      chunk.isExpiredOrExpiring(nowUtc: _nowUtc());

  Future<List<AudioSignedChunk>> refreshChunks() async {
    if (_disposed) return _chunks;
    _loading = true;
    _error = null;
    notifyListeners();

    try {
      final token = await authTokenProvider();
      final fetched = await ApiService.fetchIncidentAudio(
        baseUrl,
        incidentId: incidentId,
        authToken: token,
        client: httpClient,
      );
      final stampedAt = _nowUtc();
      if (!_disposed) {
        _chunks =
            fetched.map((c) => c.copyWith(fetchedAtUtc: stampedAt)).toList();
      }
      return _chunks;
    } on ApiUnauthorizedException {
      if (!_disposed) {
        _error = 'Session expired. Please sign in again.';
      }
      rethrow;
    } catch (e) {
      if (!_disposed) {
        _error = 'Unable to load audio evidence (${e.runtimeType}).';
      }
      return _chunks;
    } finally {
      if (!_disposed) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  Future<void> toggleChunkPlayback(AudioSignedChunk chunk) async {
    if (_disposed) return;
    _error = null;

    if (_activeChunkIndex == chunk.chunkIndex) {
      if (_isPlaying) {
        await _player.pause();
        return;
      }
      // Resume if signed URL is still valid; otherwise refresh cleanly below.
      if (!isChunkExpiringSoon(chunk)) {
        try {
          await _player.play();
          return;
        } catch (_) {
          // Fall through to signed-URL refresh + retry below.
        }
      }
    }

    var targetChunk = chunk;
    if (isChunkExpiringSoon(targetChunk)) {
      final refreshed = await refreshChunks();
      targetChunk = refreshed.firstWhere(
        (c) => c.chunkIndex == chunk.chunkIndex,
        orElse: () => targetChunk,
      );
    }

    if (targetChunk.signedUrl.trim().isEmpty) {
      _error = 'Signed audio link is unavailable for chunk #${chunk.chunkIndex}.';
      notifyListeners();
      return;
    }

    _activeChunkIndex = targetChunk.chunkIndex;
    _position = Duration.zero;
    notifyListeners();

    try {
      await _player.setUrl(targetChunk.signedUrl);
      await _player.play();
    } catch (_) {
      // Signed link may have expired early; refresh once and retry playback.
      try {
        final refreshed = await refreshChunks();
        final retryChunk = refreshed.firstWhere(
          (c) => c.chunkIndex == chunk.chunkIndex,
          orElse: () => targetChunk,
        );
        if (retryChunk.signedUrl.trim().isEmpty) {
          throw StateError('Missing refreshed signed URL');
        }
        await _player.setUrl(retryChunk.signedUrl);
        await _player.play();
      } catch (e) {
        if (!_disposed) {
          _isPlaying = false;
          _error =
              'Audio playback failed for chunk #${chunk.chunkIndex} (${e.runtimeType}).';
          notifyListeners();
        }
      }
    }
  }

  Future<void> stopPlayback() async {
    await _player.stop();
    if (!_disposed) {
      _isPlaying = false;
      _activeChunkIndex = null;
      _position = Duration.zero;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    unawaited(_player.dispose());
    super.dispose();
  }
}
