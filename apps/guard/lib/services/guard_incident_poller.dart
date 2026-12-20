import 'dart:async';

import 'package:asap_core/asap_core.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

/// Foreground active-incident poller running every 5 seconds while the Guard app
/// is in the foreground (`AppLifecycleState.resumed`). Pauses immediately when
/// backgrounded and shuts down cleanly on logout or `401`.
class GuardIncidentPoller with WidgetsBindingObserver {
  static const Duration kPollInterval = Duration(seconds: 5);

  final Duration interval;
  final http.Client? httpClient;
  final bool observeLifecycle;

  Timer? _timer;
  bool _running = false;
  bool _isForeground = true;
  bool _inFlight = false;
  bool _observerAttached = false;
  int _generation = 0;

  String? _baseUrl;
  String? _authToken;
  void Function(List<ActiveIncident> incidents)? _onIncidents;
  FutureOr<void> Function(Object error)? _onError;

  GuardIncidentPoller({
    this.interval = kPollInterval,
    this.httpClient,
    this.observeLifecycle = true,
  });

  bool get isRunning => _running;
  bool get isForeground => _isForeground;
  bool get hasActiveTimer => _timer?.isActive ?? false;

  void start({
    required String baseUrl,
    required String authToken,
    required void Function(List<ActiveIncident> incidents) onIncidents,
    FutureOr<void> Function(Object error)? onError,
    bool triggerImmediatePoll = true,
  }) {
    stop();

    _generation++;
    _running = true;
    _isForeground = true;
    _baseUrl = baseUrl;
    _authToken = authToken;
    _onIncidents = onIncidents;
    _onError = onError;

    if (observeLifecycle && !_observerAttached) {
      WidgetsBinding.instance.addObserver(this);
      _observerAttached = true;
    }

    _armTimer();
    if (triggerImmediatePoll) {
      unawaited(pollOnce());
    }
  }

  void _armTimer() {
    _timer?.cancel();
    _timer = null;
    if (!_running || !_isForeground) return;
    _timer = Timer.periodic(interval, (_) {
      unawaited(pollOnce());
    });
  }

  Future<void> pollOnce() async {
    if (!_running || !_isForeground || _inFlight) return;
    final baseUrl = _baseUrl;
    final authToken = _authToken;
    if (baseUrl == null || authToken == null || authToken.isEmpty) return;

    final int gen = _generation;
    _inFlight = true;
    try {
      final incidents = await ApiService.fetchActiveIncidents(
        baseUrl,
        authToken: authToken,
        client: httpClient,
      );
      if (!_running || gen != _generation) return;
      _onIncidents?.call(incidents);
    } on ApiUnauthorizedException catch (e) {
      if (!_running || gen != _generation) return;
      await _onError?.call(e);
    } catch (e) {
      if (!_running || gen != _generation) return;
      await _onError?.call(e);
    } finally {
      _inFlight = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_running) return;
    final nextForeground = state == AppLifecycleState.resumed;
    if (nextForeground == _isForeground) return;
    _isForeground = nextForeground;
    if (_isForeground) {
      _armTimer();
      unawaited(pollOnce());
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void stop() {
    _running = false;
    _generation++;
    _timer?.cancel();
    _timer = null;
    _inFlight = false;
    _baseUrl = null;
    _authToken = null;
    _onIncidents = null;
    _onError = null;
    if (_observerAttached) {
      WidgetsBinding.instance.removeObserver(this);
      _observerAttached = false;
    }
  }
}
