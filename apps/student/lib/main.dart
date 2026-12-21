import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:asap_core/asap_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:mobile_app/screens/login_screen.dart';
import 'package:mobile_app/services/audio_evidence_service.dart';
import 'package:mobile_app/services/auth_session_service.dart';
import 'package:mobile_app/services/device_status_service.dart';
import 'package:mobile_app/services/emergency_platform_service.dart';
import 'package:mobile_app/services/location_service.dart';
import 'package:mobile_app/services/offline_pin_service.dart';
import 'package:mobile_app/services/offline_queue_service.dart';
import 'package:url_launcher/url_launcher.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final authSession = AuthSessionService();
  await authSession.load();
  runApp(AsapApp(authSession: authSession));
}

enum SosScreenState { idle, countdown, sending, active }

class AsapApp extends StatefulWidget {
  final AuthSessionService? authSession;
  final DeviceStatusService? deviceStatus;
  final OfflineQueueService? offlineQueue;
  final AudioRecorderClient? audioRecorder;
  final Future<Directory> Function()? audioDirectoryProvider;
  final Future<List<int>?> Function(String path)? audioFileReader;
  final Future<void> Function(String path)? audioFileDeleter;
  final http.Client? httpClient;
  final Future<SosLocationFix> Function()? locationProvider;
  final Future<bool> Function(Uri uri)? smsLauncher;
  final String? smsFallbackPhone;
  final Duration? myActivePollInterval;

  const AsapApp({
    super.key,
    this.authSession,
    this.deviceStatus,
    this.offlineQueue,
    this.audioRecorder,
    this.audioDirectoryProvider,
    this.audioFileReader,
    this.audioFileDeleter,
    this.httpClient,
    this.locationProvider,
    this.smsLauncher,
    this.smsFallbackPhone,
    this.myActivePollInterval,
  });

  @override
  State<AsapApp> createState() => _AsapAppState();
}

class _AsapAppState extends State<AsapApp> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  late final AuthSessionService _authSession =
      widget.authSession ?? AuthSessionService();
  late final DeviceStatusService _deviceStatus =
      widget.deviceStatus ?? DeviceStatusService();
  late final OfflineQueueService _offlineQueue =
      widget.offlineQueue ?? OfflineQueueService.instance;

  bool _sessionLoaded = false;
  bool _emergencyGuestMode = false;
  bool _autoStartEmergencyCountdown = false;
  bool _sessionExpiredNotice = false;
  bool _isEmergencyFlowActive = false;

  @override
  void initState() {
    super.initState();
    _sessionLoaded = _authSession.isLoaded;
    ApiService.tokenProvider = () async => _authSession.accessToken;
    ApiService.onUnauthorized = _handleUnauthorized;
    unawaited(_bootstrap());
  }

  Future<void> _bootstrap() async {
    if (!_authSession.isLoaded) {
      await _authSession.load();
    }
    if (!mounted) return;
    setState(() {
      _sessionLoaded = true;
    });
    if (Platform.environment['FLUTTER_TEST'] != 'true' ||
        widget.httpClient != null) {
      unawaited(_warmBackend());
    }
  }

  Future<void> _warmBackend() async {
    try {
      await ApiService.checkHealth(
        _authSession.baseUrl,
        client: widget.httpClient,
      );
    } catch (_) {
      // Non-blocking warm-up ping only
    }
  }

  void _handleUnauthorized(String source) {
    unawaited(_authSession.clearActiveToken());
    // Emergency trigger, audio upload, and any active emergency flow stay in-place on 401
    // so an active SOS or recording can never be aborted without PIN verification.
    if (source == 'sos_trigger' ||
        source == 'audio_upload' ||
        _isEmergencyFlowActive) {
      return;
    }
    if (!mounted) return;
    _navigatorKey.currentState?.popUntil((route) => route.isFirst);
    setState(() {
      _sessionExpiredNotice = true;
      _emergencyGuestMode = false;
      _autoStartEmergencyCountdown = false;
      _isEmergencyFlowActive = false;
    });
  }

  Future<void> _handleLoginSuccess(AuthSession session, String baseUrl) async {
    await _authSession.saveSession(session, baseUrl: baseUrl);
    if (!mounted) return;
    setState(() {
      _sessionExpiredNotice = false;
      _emergencyGuestMode = false;
      _autoStartEmergencyCountdown = false;
    });
  }

  void _enterEmergencyGuestMode() {
    setState(() {
      _emergencyGuestMode = true;
      _autoStartEmergencyCountdown = true;
    });
  }

  Future<void> _handleLogout() async {
    await _authSession.clearActiveToken();
    if (!mounted) return;
    setState(() {
      _sessionExpiredNotice = false;
      _emergencyGuestMode = false;
      _autoStartEmergencyCountdown = false;
      _isEmergencyFlowActive = false;
    });
  }

  @override
  void dispose() {
    if (identical(ApiService.onUnauthorized, _handleUnauthorized)) {
      ApiService.onUnauthorized = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigatorKey,
      title: 'ASAP Campus SOS',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0D1117),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFF3B30),
          surface: Color(0xFF161B22),
        ),
      ),
      home: !_sessionLoaded
          ? const Scaffold(
              body: Center(
                child: CircularProgressIndicator(color: Color(0xFFFF3B30)),
              ),
            )
          : (_authSession.isAuthenticated || _emergencyGuestMode)
              ? SosHomeScreen(
                  authSession: _authSession,
                  deviceStatus: _deviceStatus,
                  offlineQueue: _offlineQueue,
                  audioRecorder: widget.audioRecorder,
                  audioDirectoryProvider: widget.audioDirectoryProvider,
                  audioFileReader: widget.audioFileReader,
                  audioFileDeleter: widget.audioFileDeleter,
                  httpClient: widget.httpClient,
                  locationProvider: widget.locationProvider,
                  smsLauncher: widget.smsLauncher,
                  smsFallbackPhone: widget.smsFallbackPhone,
                  myActivePollInterval: widget.myActivePollInterval,
                  autoStartCountdown: _autoStartEmergencyCountdown,
                  onEmergencyStateChanged: (active) {
                    _isEmergencyFlowActive = active;
                  },
                  onSignOutRequested: _handleLogout,
                )
              : ValueListenableBuilder<OfflineQueueStatus>(
                  valueListenable: _offlineQueue.statusNotifier,
                  builder: (context, queueStatus, _) {
                    return LoginScreen(
                      initialBaseUrl: _authSession.baseUrl,
                      pendingQueueCount: queueStatus.pendingSosCount +
                          queueStatus.pendingAudioCount,
                      sessionExpiredNotice: _sessionExpiredNotice,
                      httpClient: widget.httpClient,
                      onLoginSuccess: _handleLoginSuccess,
                      onEmergencyTriggerRequested: _enterEmergencyGuestMode,
                    );
                  },
                ),
    );
  }
}

class SosHomeScreen extends StatefulWidget {
  final AuthSessionService authSession;
  final DeviceStatusService deviceStatus;
  final OfflineQueueService offlineQueue;
  final AudioRecorderClient? audioRecorder;
  final Future<Directory> Function()? audioDirectoryProvider;
  final Future<List<int>?> Function(String path)? audioFileReader;
  final Future<void> Function(String path)? audioFileDeleter;
  final http.Client? httpClient;
  final Future<SosLocationFix> Function()? locationProvider;
  final Future<bool> Function(Uri uri)? smsLauncher;
  final String? smsFallbackPhone;
  final Duration? myActivePollInterval;
  final bool autoStartCountdown;
  final void Function(bool isActive)? onEmergencyStateChanged;
  final Future<void> Function()? onSignOutRequested;

  const SosHomeScreen({
    super.key,
    required this.authSession,
    required this.deviceStatus,
    required this.offlineQueue,
    this.audioRecorder,
    this.audioDirectoryProvider,
    this.audioFileReader,
    this.audioFileDeleter,
    this.httpClient,
    this.locationProvider,
    this.smsLauncher,
    this.smsFallbackPhone,
    this.myActivePollInterval,
    this.autoStartCountdown = false,
    this.onEmergencyStateChanged,
    this.onSignOutRequested,
  });

  @override
  State<SosHomeScreen> createState() => _SosHomeScreenState();
}

class _SosHomeScreenState extends State<SosHomeScreen>
    with WidgetsBindingObserver {
  // Configurable via --dart-define=ASAP_API_BASE_URL=... or saved on LoginScreen
  late final TextEditingController _urlController = TextEditingController(
    text: widget.authSession.baseUrl,
  );

  // Health check & campus config state
  bool _isTesting = false;
  bool? _isConnected;
  String _statusText = 'Not tested yet';
  String? _campusName;

  // SOS workflow state
  SosScreenState _screenState = SosScreenState.idle;
  Timer? _countdownTimer;
  int _secondsRemaining = 5;
  double _cancelSlideValue = 0.0;

  // Active SOS response state
  String? _activeClientSosId;
  SosTriggerResult? _activeResult;
  SosLocationFix? _lastLocation;
  late final AudioEvidenceService _audioService = AudioEvidenceService(
    offlineQueue: widget.offlineQueue,
    recorder: widget.audioRecorder,
    directoryProvider: widget.audioDirectoryProvider,
    fileReader: widget.audioFileReader,
    fileDeleter: widget.audioFileDeleter,
  );
  AudioEvidenceState _audioState = const AudioEvidenceState();
  bool _isFakeIdleStealth = false;
  bool _showCancelledBanner = false;
  bool _isPinDialogOpen = false;
  bool _isResolveConfirmDialogOpen = false;
  bool _isMyActivePolling = false;
  Timer? _myActivePollTimer;
  String? _lastHandledResolveRequestedAt;
  String? _smsFallbackStatusMessage;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _campusName = widget.authSession.campusName;
    if (Platform.environment['FLUTTER_TEST'] != 'true' ||
        widget.offlineQueue.dbPathOverride != null) {
      unawaited(_initOfflineQueue());
    } else if (widget.authSession.isAuthenticated &&
        widget.httpClient != null) {
      unawaited(_syncCampusConfig());
    }
    if (widget.autoStartCountdown) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _screenState == SosScreenState.idle) {
          _startCountdown();
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_pollMyActive());
    }
  }

  Future<void> _initOfflineQueue() async {
    await widget.offlineQueue.startConnectivityMonitor(
      getBaseUrl: () => _urlController.text,
      getCurrentUserId: () => widget.authSession.userId,
      hasActiveToken: () => widget.authSession.isAuthenticated,
      onSosSynced: _handleOfflineSosSynced,
      onReconnected: () {
        unawaited(_pollMyActive());
      },
    );
    if (widget.authSession.isAuthenticated) {
      unawaited(_syncCampusConfig());
      unawaited(
        widget.offlineQueue.flushPending(
          baseUrl: _urlController.text,
          currentUserId: widget.authSession.userId,
          hasActiveToken: widget.authSession.isAuthenticated,
          client: widget.httpClient,
          onSosSynced: _handleOfflineSosSynced,
        ),
      );
    }
  }

  Future<void> _syncCampusConfig() async {
    if (!widget.authSession.isAuthenticated) return;
    try {
      final config = await ApiService.fetchCampusConfig(
        _urlController.text,
        client: widget.httpClient,
      );
      await widget.authSession.saveCampusConfig(config);
      if (mounted) {
        setState(() {
          _campusName = config.name;
        });
      }
      try {
        await widget.offlineQueue.cacheSanctuaries(config.sanctuaries);
      } catch (_) {
        // Ignore if SQLite is uninitialized in isolated widget tests
      }
    } catch (_) {
      // Keep cached campus name and sanctuaries when offline
    }
  }

  void _handleOfflineSosSynced(String localId, SosTriggerResult syncedResult) {
    _audioService.updateSyncedIncidentId(syncedResult.incidentId);
    if (!mounted) return;
    if (_activeResult?.incidentId == localId) {
      setState(() {
        _activeResult = syncedResult;
      });
    }
    _startMyActivePoller();
    unawaited(_pollMyActive());
    if (!_isFakeIdleStealth) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Back online! Synced SOS (${syncedResult.incidentId}) & evidence.',
          ),
          backgroundColor: const Color(0xFF1F6F3D),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  Future<void> _manualRetrySync() async {
    if (!widget.authSession.isAuthenticated) {
      if (_screenState == SosScreenState.idle && !_isFakeIdleStealth) {
        await widget.onSignOutRequested?.call();
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Queued locally — sign in later when safe to sync.'),
            backgroundColor: Color(0xFF9A6700),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    final synced = await widget.offlineQueue.flushPending(
      baseUrl: _urlController.text,
      currentUserId: widget.authSession.userId,
      hasActiveToken: widget.authSession.isAuthenticated,
      client: widget.httpClient,
      onSosSynced: _handleOfflineSosSynced,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          synced > 0
              ? 'Synced $synced queued item(s) to server.'
              : 'Still unable to reach backend — items remain safely queued.',
        ),
        backgroundColor:
            synced > 0 ? const Color(0xFF1F6F3D) : const Color(0xFF9A6700),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _startMyActivePoller() {
    if (Platform.environment['FLUTTER_TEST'] == 'true' &&
        widget.myActivePollInterval == null) {
      return;
    }
    _myActivePollTimer?.cancel();
    final interval = widget.myActivePollInterval ?? const Duration(seconds: 5);
    _myActivePollTimer = Timer.periodic(interval, (_) {
      unawaited(_pollMyActive());
    });
  }

  void _stopMyActivePoller({bool resetDedup = true}) {
    _myActivePollTimer?.cancel();
    _myActivePollTimer = null;
    if (resetDedup) {
      _lastHandledResolveRequestedAt = null;
    }
  }

  Future<void> _handleExplicitClosedByServer() async {
    if (!mounted) return;
    _stopMyActivePoller();
    if (_isResolveConfirmDialogOpen || _isPinDialogOpen) {
      Navigator.of(context).popUntil((route) => route.isFirst);
      _isResolveConfirmDialogOpen = false;
      _isPinDialogOpen = false;
    }
    await _audioService.stop();
    await EmergencyPlatformService.stopForegroundService();
    widget.onEmergencyStateChanged?.call(false);
    if (!mounted) return;
    final wasStealth = _isFakeIdleStealth;
    setState(() {
      _screenState = SosScreenState.idle;
      _isFakeIdleStealth = false;
      _showCancelledBanner = true;
      _smsFallbackStatusMessage = null;
      _activeClientSosId = null;
      _activeResult = null;
      _lastLocation = null;
      _audioState = const AudioEvidenceState();
      _cancelSlideValue = 0.0;
    });
    if (!wasStealth) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Alert Closed — System Normal'),
          backgroundColor: Color(0xFF1F6F3D),
          duration: Duration(seconds: 3),
        ),
      );
    }
  }

  Future<void> _pollMyActive() async {
    if (_isMyActivePolling || !mounted || !widget.authSession.isAuthenticated) {
      return;
    }
    final activeRes = _activeResult;
    if (activeRes == null || activeRes.incidentId.startsWith('OFFLINE_')) {
      return;
    }
    if (_screenState != SosScreenState.active && !_isFakeIdleStealth) {
      return;
    }

    _isMyActivePolling = true;
    try {
      final res = await ApiService.fetchMyActiveSos(
        _urlController.text,
        currentIncidentId: activeRes.incidentId,
        client: widget.httpClient,
      );
      if (!mounted) return;

      // Never stop recording or clear state when my-active merely reports no active
      // incident (which is expected for covert duress). Only an explicit closed signal may stop.
      if (res.explicitlyClosed &&
          res.closedIncidentId != null &&
          res.closedIncidentId == activeRes.incidentId) {
        await _handleExplicitClosedByServer();
        return;
      }

      if (!res.hasActiveIncident || _isFakeIdleStealth) {
        return;
      }

      final req = res.resolveRequest;
      if (req != null && req.isPending) {
        final targetIncidentId = res.incidentId ?? activeRes.incidentId;
        final reqKey = req.requestedAt ?? 'pending:$targetIncidentId';
        if (!_isResolveConfirmDialogOpen &&
            !_isPinDialogOpen &&
            _lastHandledResolveRequestedAt != reqKey) {
          unawaited(
            _showResolveConfirmDialog(
              incidentId: targetIncidentId,
              reqKey: reqKey,
              resolveRequest: req,
            ),
          );
        }
      }
    } catch (_) {
      // Network/transient poll failure never disrupts active SOS or audio recording.
    } finally {
      _isMyActivePolling = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopMyActivePoller();
    widget.onEmergencyStateChanged?.call(false);
    _countdownTimer?.cancel();
    if (identical(widget.offlineQueue, OfflineQueueService.instance)) {
      unawaited(widget.offlineQueue.close());
    }
    unawaited(_audioService.dispose());
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _testBackendConnection() async {
    setState(() {
      _isTesting = true;
      _statusText = 'Connecting...';
    });

    try {
      await widget.authSession.saveBaseUrl(_urlController.text);
      final status = await ApiService.checkHealth(
        _urlController.text,
        client: widget.httpClient,
      );
      if (!mounted) return;
      setState(() {
        _isConnected = true;
        _statusText = status;
      });
      if (widget.authSession.isAuthenticated) {
        unawaited(_syncCampusConfig());
        unawaited(
          widget.offlineQueue.flushPending(
            baseUrl: _urlController.text,
            currentUserId: widget.authSession.userId,
            hasActiveToken: widget.authSession.isAuthenticated,
            client: widget.httpClient,
            onSosSynced: _handleOfflineSosSynced,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isConnected = false;
        _statusText = 'Unreachable (check uvicorn & URL)';
      });
    } finally {
      if (mounted) {
        setState(() => _isTesting = false);
      }
    }
  }

  void _startCountdown() {
    _countdownTimer?.cancel();
    HapticFeedback.heavyImpact();
    widget.onEmergencyStateChanged?.call(true);

    setState(() {
      _isFakeIdleStealth = false;
      _showCancelledBanner = false;
      _smsFallbackStatusMessage = null;
      _screenState = SosScreenState.countdown;
      _secondsRemaining = 5;
      _cancelSlideValue = 0.0;
    });

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }

      if (_secondsRemaining > 1) {
        HapticFeedback.heavyImpact();
        setState(() {
          _secondsRemaining--;
        });
      } else {
        timer.cancel();
        _executeSosTrigger();
      }
    });
  }

  void _abortCountdown() {
    _countdownTimer?.cancel();
    HapticFeedback.mediumImpact();
    widget.onEmergencyStateChanged?.call(false);

    setState(() {
      _screenState = SosScreenState.idle;
      _secondsRemaining = 5;
      _cancelSlideValue = 0.0;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('SOS cancelled safely before alert was sent.'),
        backgroundColor: Color(0xFF1F6F3D),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _executeSosTrigger() async {
    widget.onEmergencyStateChanged?.call(true);
    setState(() {
      _screenState = SosScreenState.sending;
    });

    SosLocationFix loc;
    try {
      loc = await (widget.locationProvider ?? LocationService.getCurrentLocation)();
    } catch (_) {
      loc = SosLocationFix(
        latitude: null,
        longitude: null,
        source: SosLocationFix.sourceUnavailable,
        capturedAt: DateTime.now().toUtc().toIso8601String(),
      );
    }

    final int? batteryLevel = await widget.deviceStatus.readBatteryLevel();
    final String? queueOwnerId = widget.authSession.lastKnownUserId;
    final String clientSosId =
        'OFFLINE_${DateTime.now().millisecondsSinceEpoch}_${math.Random().nextInt(999999).toString().padLeft(6, '0')}';

    if (widget.authSession.isAuthenticated) {
      try {
        final SosTriggerResult result = await ApiService.triggerSos(
          rawBaseUrl: _urlController.text,
          clientSosId: clientSosId,
          latitude: loc.hasCoordinates ? loc.latitude : null,
          longitude: loc.hasCoordinates ? loc.longitude : null,
          locationSource: loc.source,
          locationAccuracyM: loc.accuracyM,
          locationAgeSeconds: loc.ageSeconds,
          batteryLevel: batteryLevel,
          client: widget.httpClient,
        );

        if (!mounted) return;
        HapticFeedback.vibrate();

        setState(() {
          _lastLocation = loc;
          _activeClientSosId = clientSosId;
          _activeResult = result;
          _screenState = SosScreenState.active;
        });

        unawaited(
          _startAudioAndForegroundService(
            result.incidentId,
            userId: widget.authSession.userId,
          ),
        );
        _startMyActivePoller();
        return;
      } catch (_) {
        // Offline, server unreachable, or expired token (401):
        // fall through cleanly to SQLite queue + local SMS routing.
      }
    }

    NearestHaven? localHaven;
    if (loc.hasCoordinates) {
      List<CachedSanctuary> sanctuaries = const [];
      try {
        sanctuaries = await widget.offlineQueue.getCachedSanctuaries();
      } catch (_) {}

      localHaven = LocalGeoMath.findNearestHaven(
        loc.latitude!,
        loc.longitude!,
        sanctuaries,
        maxRadiusM: widget.authSession.campusRadiusM ?? 500.0,
      );
    }
    final String localId = clientSosId;

    try {
      await widget.offlineQueue.enqueuePendingSos(
        localId: localId,
        userId: queueOwnerId,
        latitude: loc.hasCoordinates ? loc.latitude : null,
        longitude: loc.hasCoordinates ? loc.longitude : null,
        locationSource: loc.source,
        locationAgeSeconds: loc.ageSeconds,
        locationAccuracyM: loc.accuracyM,
        locationCapturedAt: loc.capturedAt,
        batteryLevel: batteryLevel,
        isDuress: false,
        createdAt: DateTime.now().toUtc().toIso8601String(),
      );
    } catch (_) {}

    if (!mounted) return;
    HapticFeedback.vibrate();

    final String offlineLocStatus = loc.isUnavailable
        ? 'unavailable'
        : (loc.source == SosLocationFix.sourceLastKnown ||
                (loc.ageSeconds != null && loc.ageSeconds! > 60)
            ? 'stale'
            : 'live');

    final offlineResult = SosTriggerResult(
      incidentId: localId,
      status: 'QUEUED_OFFLINE',
      visualOtpColor: '#D29922',
      visualOtpCode: 'OFFLINE QUEUED',
      nearestHaven: localHaven,
      locationStatus: offlineLocStatus,
      locationAgeSeconds: loc.ageSeconds,
    );

    setState(() {
      _lastLocation = loc;
      _activeClientSosId = clientSosId;
      _activeResult = offlineResult;
      _screenState = SosScreenState.active;
    });

    unawaited(
      _startAudioAndForegroundService(
        localId,
        localSosId: localId,
        userId: queueOwnerId,
      ),
    );
  }

  Future<void> _startAudioAndForegroundService(
    String incidentId, {
    String? localSosId,
    String? userId,
  }) async {
    await _audioService.start(
      baseUrl: _urlController.text,
      incidentId: incidentId,
      localSosId: localSosId,
      userId: userId,
      onStatusChanged: (state) {
        if (mounted) {
          setState(() => _audioState = state);
        }
      },
      onIncidentClosed: () {
        unawaited(_handleExplicitClosedByServer());
      },
    );
    await EmergencyPlatformService.startForegroundService();
  }

  Future<void> _sendOfflineSmsFallback() async {
    final loc = _lastLocation ??
        SosLocationFix(
          latitude: null,
          longitude: null,
          source: SosLocationFix.sourceUnavailable,
          capturedAt: DateTime.now().toUtc().toIso8601String(),
        );
    final haven = loc.hasCoordinates ? _activeResult?.nearestHaven : null;
    final smsOwner = widget.authSession.lastKnownUserId ?? 'DEVICE';
    final smsBody = LocalGeoMath.buildOfflineSmsBody(
      studentLabel: smsOwner,
      location: loc,
      haven: haven,
    );

    List<CachedSanctuary> sanctuaries = const [];
    if (haven != null && (haven.contactPhone == null || haven.contactPhone!.isEmpty)) {
      try {
        sanctuaries = await widget.offlineQueue.getCachedSanctuaries();
      } catch (_) {}
    }

    final String? recipientPhone = LocalGeoMath.resolveSmsRecipient(
      haven: haven,
      sanctuaries: sanctuaries,
      fallbackPhone: widget.smsFallbackPhone ?? kFallbackSmsGatewayNumber,
    );
    if (recipientPhone == null || recipientPhone.isEmpty) {
      if (!mounted) return;
      setState(() {
        _smsFallbackStatusMessage = 'No SMS contact configured';
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No SMS contact configured'),
          backgroundColor: Color(0xFF9A6700),
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }

    if (mounted && _smsFallbackStatusMessage != null) {
      setState(() => _smsFallbackStatusMessage = null);
    }

    final smsUri = LocalGeoMath.buildOfflineSmsUri(
      recipientPhone: recipientPhone,
      smsBody: smsBody,
    );

    try {
      final launched = widget.smsLauncher != null
          ? await widget.smsLauncher!(smsUri)
          : await launchUrl(
              smsUri,
              mode: LaunchMode.externalApplication,
            );
      if (!launched) {
        await _copySmsFallbackAndNotify(recipientPhone, smsBody);
      }
    } catch (_) {
      await _copySmsFallbackAndNotify(recipientPhone, smsBody);
    }
  }

  Future<void> _copySmsFallbackAndNotify(
    String recipientPhone,
    String smsBody,
  ) async {
    await Clipboard.setData(
      ClipboardData(text: 'To: $recipientPhone\n$smsBody'),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'No SMS app available. Copied SOS text & gateway ($recipientPhone) to clipboard.',
        ),
        backgroundColor: const Color(0xFF9A6700),
      ),
    );
  }

  void _handleActiveStatusLongPress() {
    if (_isPinDialogOpen || _screenState != SosScreenState.active) return;
    unawaited(HapticFeedback.selectionClick());
    unawaited(_showDeactivatePinDialog());
  }

  Future<void> _showDeactivatePinDialog() async {
    final result = _activeResult;
    if (result == null || _isPinDialogOpen) return;

    _isPinDialogOpen = true;
    SosCancelResult? cancelRes;
    try {
      cancelRes = await showDialog<SosCancelResult>(
        context: context,
        barrierDismissible: true,
        builder: (_) => _DeactivatePinDialog(
          baseUrl: _urlController.text,
          incidentId: result.incidentId,
          clientSosId: _activeClientSosId,
          authSession: widget.authSession,
          offlineQueue: widget.offlineQueue,
          httpClient: widget.httpClient,
        ),
      );
    } finally {
      _isPinDialogOpen = false;
    }

    if (!mounted || cancelRes == null) return;

    final String? syncedServerId = result.incidentId.startsWith('OFFLINE_')
        ? (cancelRes.incidentId ??
            widget.offlineQueue.resolveSyncedIncidentId(result.incidentId))
        : null;

    if (cancelRes.isStopAll) {
      _stopMyActivePoller();
      if (result.incidentId.startsWith('OFFLINE_')) {
        widget.offlineQueue.markLocalSosCancelled(result.incidentId);
      }
      await _audioService.stop();
      await EmergencyPlatformService.stopForegroundService();
      if (result.incidentId.startsWith('OFFLINE_')) {
        try {
          await widget.offlineQueue
              .cancelPendingSosAndDeleteAudio(result.incidentId);
        } catch (_) {}
      }
      widget.onEmergencyStateChanged?.call(false);
      if (!mounted) return;
      setState(() {
        _screenState = SosScreenState.idle;
        _isFakeIdleStealth = false;
        _showCancelledBanner = true;
        _smsFallbackStatusMessage = null;
        _activeClientSosId = null;
        _activeResult = null;
        _lastLocation = null;
        _audioState = const AudioEvidenceState();
        _cancelSlideValue = 0.0;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Alert Cancelled — System Normal'),
          backgroundColor: Color(0xFF1F6F3D),
          duration: Duration(seconds: 3),
        ),
      );
    } else if (cancelRes.isDuressStealth) {
      _stopMyActivePoller();
      if (result.incidentId.startsWith('OFFLINE_')) {
        if (syncedServerId != null) {
          _audioService.updateSyncedIncidentId(syncedServerId);
          try {
            await widget.offlineQueue.markLocalSosSynced(
              result.incidentId,
              syncedServerId,
              userId: widget.authSession.lastKnownUserId,
            );
          } catch (_) {}
        } else {
          try {
            await widget.offlineQueue.markPendingSosDuress(result.incidentId);
          } catch (_) {}
        }
      }
      if (!mounted) return;
      // Duress PIN: identical calm idle screen while covert audio & Foreground Service continue!
      setState(() {
        _screenState = SosScreenState.idle;
        _isFakeIdleStealth = true;
        _showCancelledBanner = true;
        _cancelSlideValue = 0.0;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Alert Cancelled — System Normal'),
          backgroundColor: Color(0xFF1F6F3D),
          duration: Duration(seconds: 3),
        ),
      );
    }
  }

  Future<void> _showResolveConfirmDialog({
    required String incidentId,
    required String reqKey,
    required StudentResolveRequest resolveRequest,
  }) async {
    if (_isResolveConfirmDialogOpen || !mounted) return;
    _isResolveConfirmDialogOpen = true;
    ResolveRespondResult? respondRes;
    try {
      respondRes = await showDialog<ResolveRespondResult>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _ResolveConfirmDialog(
          baseUrl: _urlController.text,
          incidentId: incidentId,
          clientSosId: _activeClientSosId,
          remainingSeconds: resolveRequest.remainingSeconds,
          authSession: widget.authSession,
          offlineQueue: widget.offlineQueue,
          httpClient: widget.httpClient,
        ),
      );
    } finally {
      _isResolveConfirmDialogOpen = false;
    }

    if (!mounted || respondRes == null) return;

    _lastHandledResolveRequestedAt = reqKey;

    if (respondRes.isRejected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'SOS stays ACTIVE — campus responders alerted for admin review.',
          ),
          backgroundColor: Color(0xFF9A3412),
          duration: Duration(seconds: 4),
        ),
      );
      return;
    }

    if (respondRes.isStopAll) {
      _stopMyActivePoller();
      await _audioService.stop();
      await EmergencyPlatformService.stopForegroundService();
      widget.onEmergencyStateChanged?.call(false);
      if (!mounted) return;
      setState(() {
        _screenState = SosScreenState.idle;
        _isFakeIdleStealth = false;
        _showCancelledBanner = true;
        _smsFallbackStatusMessage = null;
        _activeClientSosId = null;
        _activeResult = null;
        _lastLocation = null;
        _audioState = const AudioEvidenceState();
        _cancelSlideValue = 0.0;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Alert Cancelled — System Normal'),
          backgroundColor: Color(0xFF1F6F3D),
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }

    if (respondRes.isDuressStealth) {
      // Identical screen & snackbar to a real confirm while covert recording & Foreground Service continue.
      _stopMyActivePoller();
      setState(() {
        _screenState = SosScreenState.idle;
        _isFakeIdleStealth = true;
        _showCancelledBanner = true;
        _cancelSlideValue = 0.0;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Alert Cancelled — System Normal'),
          backgroundColor: Color(0xFF1F6F3D),
          duration: Duration(seconds: 3),
        ),
      );
    }
  }

  void _openFullScreenVisualOtp() {
    final result = _activeResult;
    if (result == null) return;
    final otpColor = _parseHexColor(result.visualOtpColor);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => FullScreenVisualOtpScreen(
          incidentId: result.incidentId,
          otpColor: otpColor,
          otpCode: result.visualOtpCode,
        ),
      ),
    );
  }

  Color _parseHexColor(String hex) {
    final cleaned = hex.replaceFirst('#', '').trim();
    if (cleaned.length == 6) {
      final value = int.tryParse('FF$cleaned', radix: 16);
      if (value != null) return Color(value);
    }
    return const Color(0xFFFFBF00);
  }

  @override
  Widget build(BuildContext context) {
    final badgeText = widget.authSession.isAuthenticated
        ? '${widget.authSession.userId} — Student'
        : 'Offline Emergency';

    final Widget bodyContent = switch (_screenState) {
      SosScreenState.idle => _buildIdleBody(),
      SosScreenState.countdown => _buildCountdownBody(),
      SosScreenState.sending => _buildSendingBody(),
      SosScreenState.active => _buildActiveBody(),
    };

    return PopScope(
      canPop: _screenState == SosScreenState.idle && !_isFakeIdleStealth,
      child: Scaffold(
        appBar: AppBar(
        backgroundColor: const Color(0xFF161B22),
        title: const Text(
          'PROJECT ASAP',
          style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 1.5),
        ),
        actions: [
          Container(
            margin: const EdgeInsets.only(right: 8),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0xFF21262D),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white24),
            ),
            child: Text(
              badgeText,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
          if (_screenState == SosScreenState.idle &&
              widget.onSignOutRequested != null)
            IconButton(
              key: const ValueKey('logout_button'),
              tooltip: widget.authSession.isAuthenticated
                  ? 'Sign out'
                  : 'Back to Sign In',
              icon: const Icon(Icons.logout, size: 18),
              onPressed: () {
                unawaited(widget.onSignOutRequested!.call());
              },
            ),
        ],
      ),
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: bodyContent,
          ),
        ),
      ),
    );
  }

  Widget _buildOfflineQueueBanner() {
    if (_isFakeIdleStealth || _showCancelledBanner) {
      return const SizedBox.shrink();
    }
    return ValueListenableBuilder<OfflineQueueStatus>(
      valueListenable: widget.offlineQueue.statusNotifier,
      builder: (context, status, _) {
        if (!status.hasPending) return const SizedBox.shrink();
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(top: 12),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF3A240B),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: const Color(0xFFD29922)),
          ),
          child: Row(
            children: [
              const Icon(Icons.cloud_off, color: Color(0xFFFFD33D), size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  status.badgeLabel,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFFFD33D),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: status.isSyncing ? null : _manualRetrySync,
                style: TextButton.styleFrom(
                  foregroundColor: Colors.black,
                  backgroundColor: const Color(0xFFD29922),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                ),
                child: const Text(
                  'Retry Sync Now',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildIdleBody() {
    final Color pillColor = _isConnected == null
        ? Colors.grey.shade700
        : (_isConnected! ? const Color(0xFF1F6F3D) : const Color(0xFF8E2222));

    return Column(
      children: [
        if (_campusName?.isNotEmpty ?? false) ...[
          Container(
            key: const ValueKey('campus_name_pill'),
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: const Color(0xFF161B22),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white12),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.location_city_outlined,
                  size: 15,
                  color: Color(0xFF58A6FF),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _campusName!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.white70,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF161B22),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _urlController,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: 'Backend URL',
                  hintText: ApiService.defaultBaseUrl,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  ElevatedButton.icon(
                    onPressed: _isTesting ? null : _testBackendConnection,
                    icon: _isTesting
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.wifi_tethering, size: 18),
                    label: const Text('Test Connection'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF21262D),
                      foregroundColor: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: pillColor,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        _statusText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        _buildOfflineQueueBanner(),
        if (_showCancelledBanner) ...[
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF123524),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFF2EA043)),
            ),
            child: const Row(
              children: [
                Icon(Icons.check_circle_outline, color: Color(0xFF3FB950), size: 18),
                SizedBox(width: 8),
                Text(
                  'Alert Cancelled — System Normal',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
        ],
        Expanded(
          child: Center(
            child: GestureDetector(
              onTap: _startCountdown,
              child: Container(
                width: 220,
                height: 220,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xFFD32F2F),
                  border: Border.all(
                    color: const Color(0xFFFF6659),
                    width: 6,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFFFF3B30).withValues(alpha: 0.45),
                      blurRadius: 36,
                      spreadRadius: 8,
                    ),
                  ],
                ),
                child: const Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.emergency_share, size: 54, color: Colors.white),
                    SizedBox(height: 10),
                    Text(
                      'TRIGGER SOS',
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.5,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const Text(
          'Tap TRIGGER SOS to start a 5-second silent haptic countdown.',
          style: TextStyle(color: Colors.white54, fontSize: 12),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _buildCountdownBody() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        const Column(
          children: [
            SizedBox(height: 16),
            Text(
              'DISPATCHING SOS IN',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                letterSpacing: 2,
                color: Color(0xFFFF6659),
              ),
            ),
            SizedBox(height: 6),
            Text(
              'Silent haptic pulse active — slide below to abort',
              style: TextStyle(color: Colors.white60, fontSize: 13),
            ),
          ],
        ),
        Container(
          width: 210,
          height: 210,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: const Color(0xFF2B1215),
            border: Border.all(color: const Color(0xFFFF3B30), width: 6),
          ),
          alignment: Alignment.center,
          child: Text(
            '$_secondsRemaining',
            style: const TextStyle(
              fontSize: 88,
              fontWeight: FontWeight.w900,
              color: Colors.white,
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF161B22),
            borderRadius: BorderRadius.circular(40),
            border: Border.all(color: Colors.white24),
          ),
          child: Column(
            children: [
              const Text(
                'SLIDE RIGHT TO CANCEL SOS >>>',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 1.2,
                  color: Colors.white70,
                ),
              ),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 16,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 16),
                  activeTrackColor: const Color(0xFF1F6F3D),
                  inactiveTrackColor: const Color(0xFF21262D),
                  thumbColor: Colors.white,
                ),
                child: Slider(
                  value: _cancelSlideValue,
                  onChanged: (value) {
                    if (value >= 0.85) {
                      _abortCountdown();
                    } else {
                      setState(() => _cancelSlideValue = value);
                    }
                  },
                  onChangeEnd: (value) {
                    if (value < 0.85 && mounted) {
                      setState(() => _cancelSlideValue = 0.0);
                    }
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSendingBody() {
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircularProgressIndicator(color: Color(0xFFFF3B30)),
          SizedBox(height: 20),
          Text(
            'Locking GPS & Alerting Campus Security...',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  String _formatActiveLocationLine(
    SosTriggerResult result,
    SosLocationFix loc,
  ) {
    if (loc.isUnavailable || result.locationStatus == 'unavailable') {
      return 'Location unavailable — Audio & alert dispatched';
    }
    final coords =
        '${loc.latitude!.toStringAsFixed(6)}, ${loc.longitude!.toStringAsFixed(6)}';
    final int? age = result.locationAgeSeconds ?? loc.ageSeconds;
    if (result.locationStatus == 'stale' ||
        loc.source == SosLocationFix.sourceLastKnown) {
      final ageLabel = age != null ? ' (${age}s old)' : '';
      return 'Last-known GPS$ageLabel: $coords';
    }
    return 'Live GPS: $coords';
  }

  Widget _buildActiveBody() {
    final result = _activeResult!;
    final haven = result.nearestHaven;
    final otpColor = _parseHexColor(result.visualOtpColor);
    final otpTextColor =
        otpColor.computeLuminance() > 0.5 ? Colors.black : Colors.white;

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Active Incident Header (neutral long-press target — 3s hold opens verification dialog)
          Semantics(
            label: 'Incident Status Details',
            container: true,
            excludeSemantics: false,
            child: RawGestureDetector(
              behavior: HitTestBehavior.opaque,
              gestures: <Type, GestureRecognizerFactory>{
                LongPressGestureRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                        LongPressGestureRecognizer>(
                  () => LongPressGestureRecognizer(
                    duration: const Duration(seconds: 3),
                  ),
                  (LongPressGestureRecognizer instance) {
                    instance.onLongPress = _handleActiveStatusLongPress;
                  },
                ),
              },
              child: Container(
                key: const ValueKey('active_incident_status_card'),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: const Color(0xFF331114),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: const Color(0xFFFF3B30),
                    width: 1.5,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFF3B30),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(
                            'SOS ${result.status}',
                            style: const TextStyle(
                              fontWeight: FontWeight.w900,
                              fontSize: 12,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        Text(
                          result.incidentId,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                    if (_lastLocation != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _formatActiveLocationLine(result, _lastLocation!),
                        style: TextStyle(
                          color: _lastLocation!.isUnavailable ||
                                  result.locationStatus == 'stale'
                              ? const Color(0xFFFFD33D)
                              : Colors.white70,
                          fontSize: 12,
                          fontWeight: _lastLocation!.isUnavailable ||
                                  result.locationStatus == 'stale'
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          _buildOfflineQueueBanner(),

          const SizedBox(height: 16),

          // Asymmetric Routing Safe-Haven Card
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: const Color(0xFF161B22),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFF2EA043), width: 1.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(Icons.directions_run, color: Color(0xFF3FB950)),
                    SizedBox(width: 8),
                    Text(
                      'ASYMMETRIC ROUTING — MOVE TO SAFETY',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1,
                        color: Color(0xFF3FB950),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (haven != null) ...[
                  Text(
                    'Move to ${haven.name}',
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${haven.distanceM.toStringAsFixed(1)}m away  •  ${haven.id} alerted',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: Colors.white70,
                    ),
                  ),
                ] else if (result.locationStatus == 'unavailable' ||
                    (_lastLocation?.isUnavailable ?? false)) ...[
                  const Text(
                    'Location unavailable',
                    style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFFFFD33D),
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Campus Security Dispatch received your SOS and audio without GPS.',
                    style: TextStyle(color: Colors.white70),
                  ),
                ] else ...[
                  const Text(
                    'No Safe Haven within 500m',
                    style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Campus Security Dispatch has your location.',
                    style: TextStyle(color: Colors.white70),
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 16),

          // Visual OTP Handshake Card (tap to expand full-screen for 10m verification)
          GestureDetector(
            onTap: _openFullScreenVisualOtp,
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 18),
              decoration: BoxDecoration(
                color: otpColor,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                children: [
                  Text(
                    'VISUAL OTP HANDSHAKE (10m VERIFICATION)',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.1,
                      color: otpTextColor.withValues(alpha: 0.8),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    result.visualOtpCode,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 32,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 2,
                      color: otpTextColor,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.fullscreen,
                        size: 16,
                        color: otpTextColor.withValues(alpha: 0.85),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'Tap to expand full-screen',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: otpTextColor.withValues(alpha: 0.85),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 16),

          // Live Audio Evidence Status Strip
          Container(
            key: const ValueKey('audio_status_strip'),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: _audioState.hasRecordingFailure
                  ? const Color(0xFF3A240B)
                  : const Color(0xFF161B22),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: _audioState.isRecording
                    ? const Color(0xFFFF3B30)
                    : (_audioState.hasRecordingFailure
                        ? const Color(0xFFD29922)
                        : Colors.white24),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _audioState.isRecording ? Icons.mic : Icons.mic_off,
                  color: _audioState.isRecording
                      ? const Color(0xFFFF3B30)
                      : (_audioState.hasRecordingFailure
                          ? const Color(0xFFFFD33D)
                          : Colors.white54),
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_audioState.hasRecordingFailure)
                        const Text(
                          'Audio not recording',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFFFFD33D),
                          ),
                        ),
                      Text(
                        _audioState.statusSummary,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: _audioState.hasRecordingFailure
                              ? Colors.white70
                              : Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 14),

          // 1-Tap Offline SMS Fallback Button
          if (result.incidentId.startsWith('OFFLINE_')) ...[
            ElevatedButton.icon(
              onPressed: _sendOfflineSmsFallback,
              icon: const Icon(Icons.sms_outlined),
              label: const Text('Send Offline SOS via SMS'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF9A6700),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                textStyle: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            if (_smsFallbackStatusMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                _smsFallbackStatusMessage!,
                key: const ValueKey('sms_fallback_status_message'),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFFFFD33D),
                ),
              ),
            ],
            const SizedBox(height: 12),
          ],
        ],
      ),
    );
  }
}

class FullScreenVisualOtpScreen extends StatelessWidget {
  final String incidentId;
  final Color otpColor;
  final String otpCode;

  const FullScreenVisualOtpScreen({
    super.key,
    required this.incidentId,
    required this.otpColor,
    required this.otpCode,
  });

  @override
  Widget build(BuildContext context) {
    final Color textColor =
        otpColor.computeLuminance() > 0.5 ? Colors.black : Colors.white;

    return Scaffold(
      backgroundColor: otpColor,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    incidentId,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      color: textColor.withValues(alpha: 0.85),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close, color: textColor, size: 30),
                    tooltip: 'Close',
                  ),
                ],
              ),
              Column(
                children: [
                  Text(
                    'HOLD UP TO GUARD AT 10 METERS',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.5,
                      color: textColor.withValues(alpha: 0.8),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    otpCode,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 52,
                      height: 1.1,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 3,
                      color: textColor,
                    ),
                  ),
                ],
              ),
              ElevatedButton.icon(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close),
                label: const Text('Close Full-Screen Beacon'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: textColor,
                  foregroundColor: otpColor,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  textStyle: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeactivatePinDialog extends StatefulWidget {
  final String baseUrl;
  final String incidentId;
  final String? clientSosId;
  final AuthSessionService authSession;
  final OfflineQueueService offlineQueue;
  final http.Client? httpClient;

  const _DeactivatePinDialog({
    required this.baseUrl,
    required this.incidentId,
    this.clientSosId,
    required this.authSession,
    required this.offlineQueue,
    this.httpClient,
  });

  @override
  State<_DeactivatePinDialog> createState() => _DeactivatePinDialogState();
}

class _DeactivatePinDialogState extends State<_DeactivatePinDialog> {
  final TextEditingController _pinController = TextEditingController();
  String? _inlineError;
  bool _isSubmitting = false;

  @override
  void dispose() {
    _pinController.dispose();
    super.dispose();
  }

  Future<void> _saveEnrolledBundleIfPresent(String? bundle) async {
    if (bundle == null || bundle.isEmpty) return;
    final ownerId = widget.authSession.lastKnownUserId;
    if (ownerId == null || ownerId.isEmpty) return;
    await widget.authSession.saveOfflinePinBundle(ownerId, bundle);
  }

  Future<bool> _tryOfflinePinFallback({
    required String targetId,
    String? clientSosId,
    String? serverIncidentId,
    required String enteredPin,
  }) async {
    final ownerId = widget.authSession.lastKnownUserId?.trim() ?? '';
    final bundleJson =
        ownerId.isNotEmpty ? widget.authSession.getOfflinePinBundle(ownerId) : null;
    if (ownerId.isEmpty || bundleJson == null) {
      return false;
    }

    if (widget.authSession.isOfflinePinLockedOut(ownerId)) {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
          _inlineError = 'Too many failed PIN attempts. Please try again later.';
        });
      }
      return true;
    }

    final checkRes = OfflinePinService.verifyPinAndCreateProof(
      userId: ownerId,
      targetId: targetId,
      candidatePin: enteredPin,
      bundleJson: bundleJson,
    );
    if (checkRes == null) {
      final lockedOut =
          await widget.authSession.recordOfflinePinFailure(ownerId);
      if (mounted) {
        setState(() {
          _isSubmitting = false;
          _inlineError = lockedOut
              ? 'Too many failed PIN attempts. Please try again later.'
              : 'Invalid PIN';
        });
      }
      return true;
    }

    await widget.authSession.resetOfflinePinFailures(ownerId);
    await widget.offlineQueue.recordPendingOfflineCancel(
      targetId: targetId,
      clientSosId: clientSosId,
      serverIncidentId: serverIncidentId,
      userId: ownerId,
      proof: checkRes.proof,
    );

    if (mounted) {
      Navigator.of(context).pop(
        SosCancelResult(
          action: checkRes.action,
          status: checkRes.isStopAll ? 'RESOLVED' : 'ACTIVE',
          incidentId: serverIncidentId,
        ),
      );
    }
    return true;
  }

  Future<void> _submitPin() async {
    final enteredPin = _pinController.text.trim();
    if (enteredPin.length != 4) {
      setState(() => _inlineError = 'Enter your 4-digit PIN.');
      return;
    }

    setState(() {
      _isSubmitting = true;
      _inlineError = null;
    });

    String targetIncidentId = widget.incidentId;
    String? heldOfflineId;

    Future<void> handleFallbackOrError({
      required String fallbackMessage,
      required bool allowOfflinePinFallback,
    }) async {
      if (allowOfflinePinFallback) {
        final isOfflineLocal = targetIncidentId.startsWith('OFFLINE_');
        final handled = await _tryOfflinePinFallback(
          targetId: targetIncidentId,
          clientSosId: widget.clientSosId ??
              (isOfflineLocal ? targetIncidentId : null),
          serverIncidentId: isOfflineLocal ? null : targetIncidentId,
          enteredPin: enteredPin,
        );
        if (handled) {
          if (heldOfflineId != null && _inlineError != null) {
            widget.offlineQueue.endPinVerification(heldOfflineId);
          }
          return;
        }
      }
      if (heldOfflineId != null) {
        widget.offlineQueue.endPinVerification(heldOfflineId);
      }
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineError = fallbackMessage;
      });
    }

    try {
      if (targetIncidentId.startsWith('OFFLINE_')) {
        final syncedId =
            await widget.offlineQueue.beginPinVerification(targetIncidentId);
        if (syncedId != null) {
          widget.offlineQueue.endPinVerification(targetIncidentId);
          targetIncidentId = syncedId;
        } else {
          heldOfflineId = targetIncidentId;
        }
      }

      if (targetIncidentId.startsWith('OFFLINE_')) {
        SosCancelResult? cancelResult;
        try {
          cancelResult = await ApiService.cancelSosByClient(
            baseUrl: widget.baseUrl,
            clientSosId: targetIncidentId,
            pin: enteredPin,
            client: widget.httpClient,
          );
          await _saveEnrolledBundleIfPresent(
            cancelResult.enrolledOfflinePinBundle,
          );
        } on ApiHttpException catch (e) {
          if (e.statusCode != 404) {
            rethrow;
          }
          final verifyRes = await ApiService.verifyPin(
            rawBaseUrl: widget.baseUrl,
            pin: enteredPin,
            client: widget.httpClient,
          );
          await _saveEnrolledBundleIfPresent(
            verifyRes.enrolledOfflinePinBundle,
          );
          cancelResult = SosCancelResult(
            action: verifyRes.action,
            status: verifyRes.isStopAll ? 'RESOLVED' : 'ACTIVE',
          );
        }

        if (cancelResult.isStopAll) {
          widget.offlineQueue.markLocalSosCancelled(targetIncidentId);
        } else if (cancelResult.isDuressStealth) {
          if (cancelResult.incidentId != null) {
            await widget.offlineQueue.markLocalSosSynced(
              targetIncidentId,
              cancelResult.incidentId!,
              userId: widget.authSession.lastKnownUserId,
            );
          } else {
            await widget.offlineQueue.markPendingSosDuress(targetIncidentId);
          }
          widget.offlineQueue.endPinVerification(targetIncidentId);
        }
        heldOfflineId = null;
        if (!mounted) return;
        Navigator.of(context).pop(cancelResult);
        return;
      }

      final result = await ApiService.cancelSos(
        baseUrl: widget.baseUrl,
        incidentId: targetIncidentId,
        pin: enteredPin,
        client: widget.httpClient,
      );
      await _saveEnrolledBundleIfPresent(result.enrolledOfflinePinBundle);
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } on ApiUnauthorizedException {
      await handleFallbackOrError(
        fallbackMessage: 'Unable to verify right now. SOS remains active.',
        allowOfflinePinFallback: false,
      );
    } on ApiHttpException catch (e) {
      final String message = (e.statusCode == 400 ||
              e.statusCode == 403 ||
              e.statusCode == 429)
          ? e.message
          : 'Cannot reach server right now. SOS remains active.';
      await handleFallbackOrError(
        fallbackMessage: message,
        allowOfflinePinFallback: e.statusCode >= 500,
      );
    } catch (_) {
      await handleFallbackOrError(
        fallbackMessage: 'Cannot reach server right now. SOS remains active.',
        allowOfflinePinFallback: true,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF161B22),
      title: const Text('Deactivate SOS'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Enter your 4-digit security PIN to stand down this alert.',
            style: TextStyle(fontSize: 13, color: Colors.white70),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _pinController,
            keyboardType: TextInputType.number,
            maxLength: 4,
            obscureText: true,
            autofocus: true,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              labelText: '4-Digit PIN',
              errorText: _inlineError,
              border: const OutlineInputBorder(),
              counterText: '',
            ),
            onSubmitted: (_) => _isSubmitting ? null : _submitPin(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _isSubmitting ? null : () => Navigator.of(context).pop(),
          child: const Text('Back'),
        ),
        ElevatedButton(
          onPressed: _isSubmitting ? null : _submitPin,
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFFD32F2F),
            foregroundColor: Colors.white,
          ),
          child: _isSubmitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Text('Confirm'),
        ),
      ],
    );
  }
}

class _ResolveConfirmDialog extends StatefulWidget {
  final String baseUrl;
  final String incidentId;
  final String? clientSosId;
  final int? remainingSeconds;
  final AuthSessionService authSession;
  final OfflineQueueService offlineQueue;
  final http.Client? httpClient;

  const _ResolveConfirmDialog({
    required this.baseUrl,
    required this.incidentId,
    this.clientSosId,
    this.remainingSeconds,
    required this.authSession,
    required this.offlineQueue,
    this.httpClient,
  });

  @override
  State<_ResolveConfirmDialog> createState() => _ResolveConfirmDialogState();
}

class _ResolveConfirmDialogState extends State<_ResolveConfirmDialog> {
  final TextEditingController _pinController = TextEditingController();
  String? _inlineError;
  bool _isSubmitting = false;

  @override
  void dispose() {
    _pinController.dispose();
    super.dispose();
  }

  Future<void> _saveEnrolledBundleIfPresent(String? bundle) async {
    if (bundle == null || bundle.isEmpty) return;
    final ownerId = widget.authSession.lastKnownUserId;
    if (ownerId == null || ownerId.isEmpty) return;
    await widget.authSession.saveOfflinePinBundle(ownerId, bundle);
  }

  Future<void> _handleReject() async {
    if (_isSubmitting) return;
    setState(() {
      _isSubmitting = true;
      _inlineError = null;
    });
    try {
      final res = await ApiService.respondToResolveRequest(
        baseUrl: widget.baseUrl,
        incidentId: widget.incidentId,
        decision: 'reject',
        client: widget.httpClient,
      );
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } on ApiHttpException catch (e) {
      if (e.statusCode == 409) {
        if (!mounted) return;
        Navigator.of(context).pop(
          ResolveRespondResult(
            decision: 'reject',
            action: 'REJECTED',
            status: 'ACTIVE',
            incidentId: widget.incidentId,
          ),
        );
        return;
      }
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineError =
            'Unable to reach server right now — alert stays ACTIVE and recording continues.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineError =
            'Offline — alert stays ACTIVE and recording continues.';
      });
    }
  }

  Future<void> _handleConfirmOfflineOrError({
    required String enteredPin,
  }) async {
    final ownerId = widget.authSession.lastKnownUserId?.trim() ?? '';
    final bundleJson =
        ownerId.isNotEmpty ? widget.authSession.getOfflinePinBundle(ownerId) : null;
    if (ownerId.isEmpty || bundleJson == null) {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineError =
            'Offline — alert is NOT closed yet. Connection required to confirm safe; your SOS and recording remain active.';
      });
      return;
    }

    if (widget.authSession.isOfflinePinLockedOut(ownerId)) {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineError = 'Too many failed PIN attempts. Please try again later.';
      });
      return;
    }

    final checkRes = OfflinePinService.verifyPinAndCreateProof(
      userId: ownerId,
      targetId: widget.incidentId,
      candidatePin: enteredPin,
      bundleJson: bundleJson,
    );
    if (checkRes == null) {
      final lockedOut =
          await widget.authSession.recordOfflinePinFailure(ownerId);
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineError = lockedOut
            ? 'Too many failed PIN attempts. Please try again later.'
            : 'Invalid PIN';
      });
      return;
    }

    await widget.authSession.resetOfflinePinFailures(ownerId);

    if (checkRes.isDuressStealth) {
      await widget.offlineQueue.recordPendingOfflineCancel(
        targetId: widget.incidentId,
        clientSosId: widget.clientSosId,
        serverIncidentId: widget.incidentId,
        userId: ownerId,
        proof: checkRes.proof,
        isResolveConfirmDuress: true,
      );
      if (!mounted) return;
      Navigator.of(context).pop(
        ResolveRespondResult(
          decision: 'confirm',
          action: 'FAKE_CANCEL_CONTINUE_SILENTLY',
          status: 'ACTIVE',
          incidentId: widget.incidentId,
        ),
      );
      return;
    }

    // Real PIN while offline: NEVER close locally; tell the student explicitly.
    if (!mounted) return;
    setState(() {
      _isSubmitting = false;
      _inlineError =
          'Offline — alert is NOT closed yet. Connect to server and tap Confirm Safe again; SOS and recording remain active.';
    });
  }

  Future<void> _submitConfirm() async {
    final enteredPin = _pinController.text.trim();
    if (enteredPin.length != 4) {
      setState(() => _inlineError = 'Enter your 4-digit PIN.');
      return;
    }

    setState(() {
      _isSubmitting = true;
      _inlineError = null;
    });

    try {
      final res = await ApiService.respondToResolveRequest(
        baseUrl: widget.baseUrl,
        incidentId: widget.incidentId,
        decision: 'confirm',
        pin: enteredPin,
        client: widget.httpClient,
      );
      await _saveEnrolledBundleIfPresent(res.enrolledOfflinePinBundle);
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } on ApiUnauthorizedException {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineError =
            'Session error — alert is NOT closed yet. SOS remains active.';
      });
    } on ApiHttpException catch (e) {
      if (e.statusCode == 400 || e.statusCode == 403 || e.statusCode == 429) {
        if (!mounted) return;
        setState(() {
          _isSubmitting = false;
          _inlineError = e.message;
        });
        return;
      }
      if (e.statusCode == 409) {
        if (!mounted) return;
        setState(() {
          _isSubmitting = false;
          _inlineError = e.message;
        });
        return;
      }
      await _handleConfirmOfflineOrError(enteredPin: enteredPin);
    } catch (_) {
      await _handleConfirmOfflineOrError(enteredPin: enteredPin);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const ValueKey('resolve_confirm_dialog'),
      backgroundColor: const Color(0xFF161B22),
      title: const Text('Confirm Safety Verification'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.remainingSeconds != null
                  ? 'Safety responders asked if this emergency can be closed (~${widget.remainingSeconds}s to respond). Enter your 4-digit PIN only if you are safe, or tap "I still need help".'
                  : 'Safety responders asked if this emergency can be closed. Enter your 4-digit PIN only if you are safe, or tap "I still need help".',
              style: const TextStyle(fontSize: 13, color: Colors.white70),
            ),
            const SizedBox(height: 14),
            TextField(
              key: const ValueKey('resolve_confirm_pin_field'),
              controller: _pinController,
              keyboardType: TextInputType.number,
              maxLength: 4,
              obscureText: true,
              autofocus: true,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                labelText: '4-Digit PIN',
                errorText: _inlineError,
                errorMaxLines: 4,
                border: const OutlineInputBorder(),
                counterText: '',
              ),
              onSubmitted: (_) => _isSubmitting ? null : _submitConfirm(),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              key: const ValueKey('resolve_confirm_reject_btn'),
              onPressed: _isSubmitting ? null : _handleReject,
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFFFCA5A5),
                side: const BorderSide(color: Color(0xFFEF4444)),
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
              icon: const Icon(Icons.warning_amber_rounded),
              label: const Text('I still need help'),
            ),
          ],
        ),
      ),
      actions: [
        if (_inlineError != null)
          TextButton(
            key: const ValueKey('resolve_confirm_keep_active_btn'),
            onPressed: _isSubmitting ? null : () => Navigator.of(context).pop(),
            child: const Text('Keep SOS Active'),
          ),
        ElevatedButton(
          key: const ValueKey('resolve_confirm_submit_btn'),
          onPressed: _isSubmitting ? null : _submitConfirm,
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF1F6F3D),
            foregroundColor: Colors.white,
          ),
          child: _isSubmitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Text('Confirm Safe'),
        ),
      ],
    );
  }
}
