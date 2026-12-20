import 'dart:async';

import 'package:asap_core/asap_core.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'guard_alert_deduplicator.dart';
import 'guard_fcm_service.dart';
import 'guard_incident_poller.dart';
import 'guard_session_service.dart';

/// Central state coordinator for ASAP Guard Part 1:
/// - Session persistence (`guard` role only)
/// - FCM registration on login, app start, and refresh; full unregister on logout
/// - 5-second foreground polling + deduplicated urgent banners
/// - Complete poller + FCM teardown on logout or any 401 expiry
class GuardAppController extends ChangeNotifier {
  final GuardSessionService session;
  final GuardFcmService fcmService;
  final GuardIncidentPoller poller;
  final GuardAlertDeduplicator deduplicator;
  final http.Client? httpClient;

  bool _initializing = true;
  bool _busy = false;
  bool _isLoggingOut = false;

  CampusConfig? _campusConfig;
  List<ActiveIncident> _incidents = const <ActiveIncident>[];
  GuardAlertBanner? _activeBanner;
  String? _pendingOpenIncidentId;
  String? _pollError;
  String? _campusError;
  String? _sessionNotice;

  GuardAppController({
    required this.session,
    required this.fcmService,
    required this.poller,
    GuardAlertDeduplicator? deduplicator,
    this.httpClient,
  }) : deduplicator = deduplicator ?? GuardAlertDeduplicator();

  bool get isInitializing => _initializing;
  bool get isBusy => _busy;
  bool get isAuthenticated => session.isAuthenticated;
  CampusConfig? get campusConfig => _campusConfig;
  List<ActiveIncident> get incidents => _incidents;
  GuardAlertBanner? get activeBanner => _activeBanner;
  String? get pendingOpenIncidentId => _pendingOpenIncidentId;
  String? get pollError => _pollError;
  String? get campusError => _campusError;
  String? get sessionNotice => _sessionNotice;

  String get campusDisplayName =>
      _campusConfig?.name ?? session.campusName ?? session.campusId ?? 'Campus';

  void wireApiCallbacks() {
    ApiService.tokenProvider = () async => session.accessToken;
    ApiService.onUnauthorized = (_) {
      unawaited(handleUnauthorized());
    };
  }

  /// Loads saved guard session and, when already authenticated, starts FCM
  /// token registration, campus config sync, and foreground polling immediately.
  Future<void> initialize() async {
    _initializing = true;
    wireApiCallbacks();
    notifyListeners();

    await session.load();
    _initializing = false;
    notifyListeners();

    if (session.isAuthenticated) {
      await _activateAuthenticatedSession();
    }
  }

  Future<void> login({
    required String userId,
    required String password,
    required String baseUrl,
  }) async {
    _busy = true;
    _sessionNotice = null;
    notifyListeners();

    try {
      final normalizedUrl = ApiService.normalizeBaseUrl(baseUrl);
      if (normalizedUrl.isEmpty) {
        throw Exception('Enter a valid backend URL first.');
      }

      final authSession = await ApiService.login(
        rawBaseUrl: normalizedUrl,
        userId: userId,
        password: password,
        client: httpClient,
      );

      // Enforces guard-only policy before persisting any credentials.
      await session.saveSession(authSession, baseUrl: normalizedUrl);
      deduplicator.reset();
      _incidents = const <ActiveIncident>[];
      _activeBanner = null;
      _pollError = null;
      _campusError = null;
      _pendingOpenIncidentId = null;

      await _activateAuthenticatedSession();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> _activateAuthenticatedSession() async {
    final token = session.accessToken;
    final guardId = session.userId;
    final baseUrl = session.baseUrl;
    if (token == null || guardId == null || !session.isAuthenticated) return;

    // 1. Register FCM token on login and on every app start while logged in.
    unawaited(
      fcmService.start(
        baseUrl: baseUrl,
        userId: guardId,
        authToken: token,
        onForegroundAlert: _handleForegroundPush,
        onOpenIncident: requestOpenIncident,
      ),
    );

    // 2. Load campus configuration (tile provider, Safe Havens, center).
    unawaited(refreshCampusConfig());

    // 3. Start 5-second foreground polling + immediate poll.
    poller.start(
      baseUrl: baseUrl,
      authToken: token,
      onIncidents: _handlePolledIncidents,
      onError: _handlePollError,
    );
  }

  Future<void> refreshCampusConfig() async {
    final token = session.accessToken;
    if (!session.isAuthenticated || token == null) return;
    try {
      final config = await ApiService.fetchCampusConfig(
        session.baseUrl,
        authToken: token,
        client: httpClient,
      );
      if (!session.isAuthenticated) return;
      _campusConfig = config;
      _campusError = null;
      await session.saveCampusConfig(config);
    } on ApiUnauthorizedException {
      // Handled centrally by handleUnauthorized().
    } catch (e) {
      _campusError = 'Unable to load campus map config (${e.runtimeType}).';
    }
    notifyListeners();
  }

  Future<void> refreshIncidentsNow() => poller.pollOnce();

  void _handleForegroundPush(GuardPushAlert alert) {
    if (!session.isAuthenticated) return;
    final banner = deduplicator.onPushReceived(alert);
    if (banner != null) {
      _activeBanner = banner;
      notifyListeners();
    }
    // Kick an immediate poll to hydrate full incident metadata (coords, audio).
    unawaited(poller.pollOnce());
  }

  void _handlePolledIncidents(List<ActiveIncident> fetched) {
    if (!session.isAuthenticated) return;
    _incidents = fetched;
    _pollError = null;

    final newBanners = deduplicator.onPolledIncidents(fetched);
    if (newBanners.isNotEmpty) {
      _activeBanner = newBanners.last;
    }
    notifyListeners();
  }

  Future<void> _handlePollError(Object error) async {
    if (!session.isAuthenticated) return;
    if (error is ApiUnauthorizedException) {
      await handleUnauthorized();
      return;
    }
    _pollError = error.toString();
    notifyListeners();
  }

  void dismissBanner() {
    if (_activeBanner == null) return;
    _activeBanner = null;
    notifyListeners();
  }

  void requestOpenIncident(String incidentId) {
    final trimmed = incidentId.trim();
    if (trimmed.isEmpty || !session.isAuthenticated) return;
    _pendingOpenIncidentId = trimmed;
    notifyListeners();
    unawaited(poller.pollOnce());
  }

  void clearPendingOpenIncident() {
    if (_pendingOpenIncidentId == null) return;
    _pendingOpenIncidentId = null;
    notifyListeners();
  }

  ActiveIncident? findIncidentById(String incidentId) {
    for (final inc in _incidents) {
      if (inc.incidentId == incidentId) return inc;
    }
    return null;
  }

  Future<void> logout() async {
    if (_isLoggingOut) return;
    _isLoggingOut = true;
    _busy = true;
    notifyListeners();

    final baseUrl = session.baseUrl;
    final authToken = session.accessToken;

    try {
      poller.stop();
      await fcmService.stop(
        unregisterFromBackend: true,
        baseUrl: baseUrl,
        authToken: authToken,
      );
      await session.clearSession();
      _resetVolatileState();
      _sessionNotice = 'Signed out cleanly.';
    } finally {
      _isLoggingOut = false;
      _busy = false;
      notifyListeners();
    }
  }

  Future<void>? _unauthorizedFuture;

  Future<void> handleUnauthorized() {
    if (_isLoggingOut) return Future<void>.value();
    if (_unauthorizedFuture != null) return _unauthorizedFuture!;
    if (!session.isAuthenticated && _incidents.isEmpty && !poller.isRunning) {
      return Future<void>.value();
    }

    // Stop polling and lock out authenticated state synchronously before awaiting
    // async stream/storage cleanup so no concurrent request or route remains active.
    poller.stop();
    session.clearInMemory();
    _resetVolatileState();
    _sessionNotice = 'Session expired. Please sign in again.';
    notifyListeners();

    final future = () async {
      try {
        await fcmService.stop(unregisterFromBackend: false);
        await session.clearSession();
      } finally {
        _unauthorizedFuture = null;
      }
    }();
    _unauthorizedFuture = future;
    return future;
  }

  void clearSessionNotice() {
    if (_sessionNotice == null) return;
    _sessionNotice = null;
    notifyListeners();
  }

  void _resetVolatileState() {
    deduplicator.reset();
    _incidents = const <ActiveIncident>[];
    _campusConfig = null;
    _activeBanner = null;
    _pendingOpenIncidentId = null;
    _pollError = null;
    _campusError = null;
  }

  @override
  void dispose() {
    poller.stop();
    unawaited(fcmService.stop(unregisterFromBackend: false));
    super.dispose();
  }
}
