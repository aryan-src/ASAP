import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_app/services/api_service.dart';
import 'package:mobile_app/services/audio_evidence_service.dart';
import 'package:mobile_app/services/emergency_platform_service.dart';
import 'package:mobile_app/services/fcm_client_service.dart';
import 'package:mobile_app/services/local_geo_math.dart';
import 'package:mobile_app/services/location_service.dart';
import 'package:mobile_app/services/offline_queue_service.dart';
import 'package:url_launcher/url_launcher.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FcmClientService.initialize();
  runApp(const AsapApp());
}

enum SosScreenState { idle, countdown, sending, active }

enum AppRoleMode { student, guard }

class AsapApp extends StatelessWidget {
  const AsapApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ASAP Campus SOS',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0D1117),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFF3B30),
          surface: Color(0xFF161B22),
        ),
      ),
      home: const SosHomeScreen(),
    );
  }
}

class SosHomeScreen extends StatefulWidget {
  const SosHomeScreen({super.key});

  @override
  State<SosHomeScreen> createState() => _SosHomeScreenState();
}

class _SosHomeScreenState extends State<SosHomeScreen> {
  static const String _userId = 'STU_101';

  // Default to live Render backend; editable in UI for local dev (e.g. http://10.0.2.2:8000)
  final TextEditingController _urlController = TextEditingController(
    text: 'https://asap-campus-sos.onrender.com',
  );

  // Health check state
  bool _isTesting = false;
  bool? _isConnected;
  String _statusText = 'Not tested yet';

  // SOS workflow state
  SosScreenState _screenState = SosScreenState.idle;
  Timer? _countdownTimer;
  int _secondsRemaining = 5;
  double _cancelSlideValue = 0.0;

  // Active SOS response state
  SosTriggerResult? _activeResult;
  Position? _lastPosition;
  final AudioEvidenceService _audioService = AudioEvidenceService();
  AudioEvidenceState _audioState = const AudioEvidenceState();
  bool _isFakeIdleStealth = false;
  Timer? _devResetHoldTimer;

  // Guard / Haven Mode & Lock-Screen Alarm state
  AppRoleMode _roleMode = AppRoleMode.student;
  IncomingGuardAlert? _activeGuardAlert;
  bool _canUseFullScreenIntent = true;
  Timer? _guardTestCountdownTimer;
  int _guardTestSecondsLeft = 0;
  bool _isRegisteringFcm = false;
  bool _fcmRegistered = false;
  String _fcmStatusText = 'FCM not registered yet';

  @override
  void initState() {
    super.initState();
    EmergencyPlatformService.listenForIncomingAlerts(_handleIncomingGuardAlert);
    FcmClientService.listenForegroundMessages(_handleIncomingGuardAlert);
    unawaited(_initPlatformAlertState());
    if (Platform.environment['FLUTTER_TEST'] != 'true') {
      unawaited(_initOfflineQueue());
    }
  }

  Future<void> _initOfflineQueue() async {
    await OfflineQueueService.instance.startConnectivityMonitor(
      getBaseUrl: () => _urlController.text,
      onSosSynced: _handleOfflineSosSynced,
    );
    unawaited(_syncCachedSanctuaries());
    unawaited(
      OfflineQueueService.instance.flushPending(
        baseUrl: _urlController.text,
        onSosSynced: _handleOfflineSosSynced,
      ),
    );
  }

  Future<void> _syncCachedSanctuaries() async {
    try {
      final havens = await ApiService.fetchSanctuaries(_urlController.text);
      await OfflineQueueService.instance.cacheSanctuaries(havens);
    } catch (_) {
      // Keep local cached/seed sanctuaries when offline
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
    final synced = await OfflineQueueService.instance.flushPending(
      baseUrl: _urlController.text,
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

  Future<void> _refreshFullScreenPermission() async {
    final allowed = await EmergencyPlatformService.canUseFullScreenIntent();
    if (!mounted) return;
    setState(() => _canUseFullScreenIntent = allowed);
  }

  Future<void> _initPlatformAlertState() async {
    final canFullScreen =
        await EmergencyPlatformService.canUseFullScreenIntent();
    final pendingAlert =
        await EmergencyPlatformService.consumePendingEmergencyAlert();
    if (!mounted) return;
    setState(() {
      _canUseFullScreenIntent = canFullScreen;
      if (pendingAlert != null) {
        _roleMode = AppRoleMode.guard;
        _activeGuardAlert = pendingAlert;
      }
    });
  }

  void _handleIncomingGuardAlert(IncomingGuardAlert alert) {
    if (!mounted) return;
    _guardTestCountdownTimer?.cancel();
    setState(() {
      _guardTestSecondsLeft = 0;
      _roleMode = AppRoleMode.guard;
      _activeGuardAlert = alert;
    });
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _devResetHoldTimer?.cancel();
    _guardTestCountdownTimer?.cancel();
    unawaited(FcmClientService.dispose());
    unawaited(OfflineQueueService.instance.close());
    unawaited(_audioService.dispose());
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _registerGuardFcmToken() async {
    if (_isRegisteringFcm) return;
    setState(() {
      _isRegisteringFcm = true;
      _fcmStatusText = 'Registering FCM token...';
    });

    try {
      final tokenPreview = await FcmClientService.fetchAndRegisterToken(
        baseUrl: _urlController.text,
        campusRegId: 'GRD_01',
        role: 'guard',
      );
      if (!mounted) return;
      setState(() {
        _fcmRegistered = true;
        _fcmStatusText = 'FCM Ready • GRD_01 ($tokenPreview)';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fcmRegistered = false;
        _fcmStatusText = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) {
        setState(() => _isRegisteringFcm = false);
      }
    }
  }

  Future<void> _testBackendConnection() async {
    setState(() {
      _isTesting = true;
      _statusText = 'Connecting...';
    });

    try {
      final status = await ApiService.checkHealth(_urlController.text);
      if (!mounted) return;
      setState(() {
        _isConnected = true;
        _statusText = status;
      });
      unawaited(_syncCachedSanctuaries());
      unawaited(
        OfflineQueueService.instance.flushPending(
          baseUrl: _urlController.text,
          onSosSynced: _handleOfflineSosSynced,
        ),
      );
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

    setState(() {
      _isFakeIdleStealth = false;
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
    setState(() {
      _screenState = SosScreenState.sending;
    });

    final Position pos;
    try {
      pos = await LocationService.getCurrentLocation();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _screenState = SosScreenState.idle;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: const Color(0xFF8E2222),
          duration: const Duration(seconds: 4),
        ),
      );
      return;
    }

    try {
      final SosTriggerResult result = await ApiService.triggerSos(
        rawBaseUrl: _urlController.text,
        userId: _userId,
        latitude: pos.latitude,
        longitude: pos.longitude,
      );

      if (!mounted) return;
      HapticFeedback.vibrate();

      setState(() {
        _lastPosition = pos;
        _activeResult = result;
        _screenState = SosScreenState.active;
      });

      unawaited(_startAudioAndForegroundService(result.incidentId));
    } catch (_) {
      // Network unreachable / Airplane Mode: queue in SQLite & route locally via Haversine
      final sanctuaries =
          await OfflineQueueService.instance.getCachedSanctuaries();
      final NearestHaven? localHaven = LocalGeoMath.findNearestHaven(
        pos.latitude,
        pos.longitude,
        sanctuaries,
      );
      final String localId = 'OFFLINE_${DateTime.now().millisecondsSinceEpoch}';

      await OfflineQueueService.instance.enqueuePendingSos(
        localId: localId,
        userId: _userId,
        latitude: pos.latitude,
        longitude: pos.longitude,
        batteryLevel: 85,
        isDuress: false,
        createdAt: DateTime.now().toUtc().toIso8601String(),
      );

      if (!mounted) return;
      HapticFeedback.vibrate();

      final offlineResult = SosTriggerResult(
        incidentId: localId,
        status: 'QUEUED_OFFLINE',
        visualOtpColor: '#D29922',
        visualOtpCode: 'OFFLINE QUEUED',
        nearestHaven: localHaven,
      );

      setState(() {
        _lastPosition = pos;
        _activeResult = offlineResult;
        _screenState = SosScreenState.active;
      });

      unawaited(
        _startAudioAndForegroundService(localId, localSosId: localId),
      );
    }
  }

  Future<void> _startAudioAndForegroundService(
    String incidentId, {
    String? localSosId,
  }) async {
    await _audioService.start(
      baseUrl: _urlController.text,
      incidentId: incidentId,
      localSosId: localSosId,
      onStatusChanged: (state) {
        if (mounted) {
          setState(() => _audioState = state);
        }
      },
    );
    await EmergencyPlatformService.startForegroundService();
  }

  Future<void> _sendOfflineSmsFallback() async {
    final pos = _lastPosition;
    final haven = _activeResult?.nearestHaven;
    final latStr = pos != null ? pos.latitude.toStringAsFixed(6) : '0.000000';
    final lonStr = pos != null ? pos.longitude.toStringAsFixed(6) : '0.000000';
    final moveTarget = haven?.id ?? 'DISPATCH';
    final smsBody = 'ASAP_SOS|$_userId|$latStr,$lonStr|MoveTo:$moveTarget';

    List<CachedSanctuary> sanctuaries = const [];
    if (haven != null && (haven.contactPhone == null || haven.contactPhone!.isEmpty)) {
      sanctuaries = await OfflineQueueService.instance.getCachedSanctuaries();
    }

    final recipientPhone = LocalGeoMath.resolveSmsRecipient(
      haven: haven,
      sanctuaries: sanctuaries,
    );
    final smsUri = LocalGeoMath.buildOfflineSmsUri(
      recipientPhone: recipientPhone,
      smsBody: smsBody,
    );

    try {
      final launched = await launchUrl(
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

  void _startDevHoldTimer() {
    _devResetHoldTimer?.cancel();
    _devResetHoldTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) {
        unawaited(_forceDevStopStealth());
      }
    });
  }

  void _cancelDevHoldTimer() {
    _devResetHoldTimer?.cancel();
    _devResetHoldTimer = null;
  }

  Future<void> _forceDevStopStealth() async {
    _countdownTimer?.cancel();
    await _audioService.stop();
    await EmergencyPlatformService.stopForegroundService();
    if (!mounted) return;
    HapticFeedback.mediumImpact();
    setState(() {
      _screenState = SosScreenState.idle;
      _isFakeIdleStealth = false;
      _activeResult = null;
      _lastPosition = null;
      _audioState = const AudioEvidenceState();
      _cancelSlideValue = 0.0;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Dev Escape Hatch: Background recording stopped.'),
        backgroundColor: Color(0xFF21262D),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _showDeactivatePinDialog() async {
    final result = _activeResult;
    if (result == null) return;

    final cancelRes = await showDialog<SosCancelResult>(
      context: context,
      barrierDismissible: true,
      builder: (_) => _DeactivatePinDialog(
        baseUrl: _urlController.text,
        incidentId: result.incidentId,
        userId: _userId,
      ),
    );

    if (!mounted || cancelRes == null) return;

    if (cancelRes.isStopAll) {
      await _audioService.stop();
      await EmergencyPlatformService.stopForegroundService();
      if (result.incidentId.startsWith('OFFLINE_')) {
        await OfflineQueueService.instance
            .discardPendingSosIfEmpty(result.incidentId);
      }
      if (!mounted) return;
      setState(() {
        _screenState = SosScreenState.idle;
        _isFakeIdleStealth = false;
        _activeResult = null;
        _lastPosition = null;
        _audioState = const AudioEvidenceState();
        _cancelSlideValue = 0.0;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('SOS resolved safely.'),
          backgroundColor: Color(0xFF1F6F3D),
          duration: Duration(seconds: 3),
        ),
      );
    } else if (cancelRes.isDuressStealth) {
      if (result.incidentId.startsWith('OFFLINE_')) {
        await OfflineQueueService.instance
            .markPendingSosDuress(result.incidentId);
      }
      if (!mounted) return;
      // Duress PIN: Fake calm idle screen while covert audio & Foreground Service continue!
      setState(() {
        _screenState = SosScreenState.idle;
        _isFakeIdleStealth = true;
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

  Future<void> _startLockScreenAlarmTest() async {
    await EmergencyPlatformService.requestNotificationPermission();
    final canFullScreen =
        await EmergencyPlatformService.canUseFullScreenIntent();
    if (!mounted) return;

    setState(() {
      _canUseFullScreenIntent = canFullScreen;
      _guardTestSecondsLeft = 5;
    });

    const sampleAlert = IncomingGuardAlert(
      incidentId: 'INC_LOCK_TEST',
      studentId: 'STU_101',
      havenName: '24/7 Library Desk',
      distanceM: '116.4',
      visualOtpColor: '#FFBF00',
      visualOtpCode: 'AMBER FALCON',
    );

    await EmergencyPlatformService.scheduleLockScreenAlarm(
      delay: const Duration(seconds: 5),
      alert: sampleAlert,
    );

    _guardTestCountdownTimer?.cancel();
    _guardTestCountdownTimer = Timer.periodic(
      const Duration(seconds: 1),
      (timer) {
        if (!mounted) {
          timer.cancel();
          return;
        }
        if (_guardTestSecondsLeft > 1) {
          setState(() => _guardTestSecondsLeft--);
        } else {
          timer.cancel();
          setState(() => _guardTestSecondsLeft = 0);
        }
      },
    );
  }

  Future<void> _acknowledgeAndSilenceAlert() async {
    await EmergencyPlatformService.silenceEmergencyAlarm();
    if (!mounted) return;
    setState(() {
      _activeGuardAlert = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Emergency alert acknowledged & silenced.'),
        backgroundColor: Color(0xFF1F6F3D),
        duration: Duration(seconds: 2),
      ),
    );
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
    final badgeText = _roleMode == AppRoleMode.student
        ? 'STU_101 — Student'
        : 'GRD_01 — Responder';

    Widget bodyContent;
    if (_activeGuardAlert != null) {
      bodyContent = _buildGuardAlertBody(_activeGuardAlert!);
    } else if (_screenState == SosScreenState.idle &&
        _roleMode == AppRoleMode.guard) {
      bodyContent = _buildGuardModeBody();
    } else {
      bodyContent = switch (_screenState) {
        SosScreenState.idle => _buildIdleBody(),
        SosScreenState.countdown => _buildCountdownBody(),
        SosScreenState.sending => _buildSendingBody(),
        SosScreenState.active => _buildActiveBody(),
      };
    }

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF161B22),
        title: const Text(
          'PROJECT ASAP',
          style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 1.5),
        ),
        actions: [
          GestureDetector(
            onTapDown: (_) => _startDevHoldTimer(),
            onTapUp: (_) => _cancelDevHoldTimer(),
            onTapCancel: _cancelDevHoldTimer,
            child: Container(
              margin: const EdgeInsets.only(right: 12),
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
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: bodyContent,
        ),
      ),
    );
  }

  Widget _buildRoleToggle() {
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: const Color(0xFF161B22),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        children: [
          Expanded(
            child: _roleSegmentButton(
              label: 'Student Mode',
              icon: Icons.person_outline,
              selected: _roleMode == AppRoleMode.student,
              onTap: () => setState(() => _roleMode = AppRoleMode.student),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _roleSegmentButton(
              label: 'Guard / Haven Mode',
              icon: Icons.shield_outlined,
              selected: _roleMode == AppRoleMode.guard,
              onTap: () {
                setState(() => _roleMode = AppRoleMode.guard);
                unawaited(_refreshFullScreenPermission());
                if (!_fcmRegistered && !_isRegisteringFcm) {
                  unawaited(_registerGuardFcmToken());
                }
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _roleSegmentButton({
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF21262D) : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
          border: selected ? Border.all(color: Colors.white24) : null,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 16,
              color: selected ? Colors.white : Colors.white54,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.bold : FontWeight.w500,
                  color: selected ? Colors.white : Colors.white60,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGuardModeBody() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildRoleToggle(),
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: const Color(0xFF161B22),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFF388BFD), width: 1.5),
          ),
          child: const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.security, color: Color(0xFF58A6FF)),
                  SizedBox(width: 8),
                  Text(
                    'RESPONDER STANDBY ACTIVE',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.1,
                      color: Color(0xFF58A6FF),
                    ),
                  ),
                ],
              ),
              SizedBox(height: 10),
              Text(
                'Ready for High-Priority SOS Alerts',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
              SizedBox(height: 6),
              Text(
                'Alerts route via Android STREAM_ALARM to ring over silent mode and wake the lock screen.',
                style: TextStyle(color: Colors.white70, fontSize: 13),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF161B22),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _fcmRegistered
                  ? const Color(0xFF2EA043)
                  : Colors.white24,
            ),
          ),
          child: Row(
            children: [
              Icon(
                _fcmRegistered ? Icons.cloud_done : Icons.cloud_upload_outlined,
                color: _fcmRegistered
                    ? const Color(0xFF3FB950)
                    : Colors.white60,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _fcmStatusText,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton(
                onPressed: _isRegisteringFcm ? null : _registerGuardFcmToken,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF21262D),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
                child: _isRegisteringFcm
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Sync FCM', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
        if (!_canUseFullScreenIntent) ...[
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: const Color(0xFF3A240B),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFD29922)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Lock-screen wake permission disabled on this device.',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFFFD33D),
                  ),
                ),
                const SizedBox(height: 8),
                ElevatedButton(
                  onPressed:
                      EmergencyPlatformService.openFullScreenIntentSettings,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFD29922),
                    foregroundColor: Colors.black,
                  ),
                  child: const Text('Allow Full-Screen Lock Display'),
                ),
              ],
            ),
          ),
        ],
        const Spacer(),
        if (_guardTestSecondsLeft > 0) ...[
          Container(
            padding: const EdgeInsets.all(14),
            margin: const EdgeInsets.only(bottom: 14),
            decoration: BoxDecoration(
              color: const Color(0xFF2B1215),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFFF3B30)),
            ),
            child: Text(
              'Lock your emulator screen now! Waking in ${_guardTestSecondsLeft}s...',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.bold,
                color: Colors.white,
              ),
            ),
          ),
        ],
        ElevatedButton.icon(
          onPressed:
              _guardTestSecondsLeft > 0 ? null : _startLockScreenAlarmTest,
          icon: const Icon(Icons.notifications_active, size: 22),
          label: const Text('Test Lock-Screen Alarm (5s Delay)'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFFD32F2F),
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(vertical: 18),
            textStyle: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        const SizedBox(height: 10),
        const Text(
          'Tap the button, then press Power on your phone/emulator to test locked-screen alarm override.',
          style: TextStyle(color: Colors.white54, fontSize: 12),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _buildGuardAlertBody(IncomingGuardAlert alert) {
    final otpColor = _parseHexColor(alert.visualOtpColor);
    final otpTextColor =
        otpColor.computeLuminance() > 0.5 ? Colors.black : Colors.white;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: const Color(0xFF490B0E),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFFFF3B30), width: 2),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.warning_amber_rounded,
                          color: Colors.white, size: 24),
                      SizedBox(width: 8),
                      Text(
                        'INCOMING CAMPUS SOS',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 1.2,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                  Text(
                    alert.incidentId,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      color: Colors.white70,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'Student ${alert.studentId} requires assistance',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Nearest Safe Haven: ${alert.havenName} (${alert.distanceM}m away)',
                style: const TextStyle(color: Colors.white70, fontSize: 14),
              ),
            ],
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(vertical: 34, horizontal: 20),
          decoration: BoxDecoration(
            color: otpColor,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            children: [
              Text(
                'MATCH THIS VISUAL OTP WITH STUDENT',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 1.3,
                  color: otpTextColor.withValues(alpha: 0.85),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                alert.visualOtpCode,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 40,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 2.5,
                  color: otpTextColor,
                ),
              ),
            ],
          ),
        ),
        ElevatedButton.icon(
          onPressed: _acknowledgeAndSilenceAlert,
          icon: const Icon(Icons.volume_off, size: 24),
          label: const Text('Acknowledge & Silence'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF1F6F3D),
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(vertical: 18),
            textStyle: const TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildOfflineQueueBanner() {
    if (_isFakeIdleStealth) return const SizedBox.shrink();
    return ValueListenableBuilder<OfflineQueueStatus>(
      valueListenable: OfflineQueueService.instance.statusNotifier,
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
        if (!_isFakeIdleStealth) _buildRoleToggle(),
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
                decoration: const InputDecoration(
                  labelText: 'Backend URL',
                  hintText: 'https://asap-campus-sos.onrender.com',
                  border: OutlineInputBorder(),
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
        if (_isFakeIdleStealth) ...[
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
          // Active Incident Header
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF331114),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFFF3B30), width: 1.5),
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
                if (_lastPosition != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    'GPS Sent: ${_lastPosition!.latitude.toStringAsFixed(6)}, '
                    '${_lastPosition!.longitude.toStringAsFixed(6)}',
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ],
              ],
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
                    'Campus Security Dispatch has your live GPS.',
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
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: const Color(0xFF161B22),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: _audioState.isRecording
                    ? const Color(0xFFFF3B30)
                    : Colors.white24,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _audioState.isRecording ? Icons.mic : Icons.mic_off,
                  color: _audioState.isRecording
                      ? const Color(0xFFFF3B30)
                      : Colors.white54,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _audioState.statusSummary,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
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
            const SizedBox(height: 12),
          ] else ...[
            const SizedBox(height: 6),
          ],

          // Deactivate SOS via Real or Duress PIN
          ElevatedButton.icon(
            onPressed: _showDeactivatePinDialog,
            icon: const Icon(Icons.lock_outline),
            label: const Text('Deactivate SOS (Enter PIN)'),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF21262D),
              foregroundColor: Colors.white,
              side: const BorderSide(color: Colors.white24),
              padding: const EdgeInsets.symmetric(vertical: 15),
            ),
          ),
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
  final String userId;

  const _DeactivatePinDialog({
    required this.baseUrl,
    required this.incidentId,
    required this.userId,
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

    try {
      if (widget.incidentId.startsWith('OFFLINE_')) {
        if (enteredPin == '1234') {
          if (!mounted) return;
          Navigator.of(context).pop(
            const SosCancelResult(action: 'STOP_ALL', status: 'RESOLVED'),
          );
          return;
        }
        if (enteredPin == '9999') {
          if (!mounted) return;
          Navigator.of(context).pop(
            const SosCancelResult(
              action: 'FAKE_CANCEL_CONTINUE_SILENTLY',
              status: 'ACTIVE',
            ),
          );
          return;
        }
        throw Exception('Invalid PIN');
      }

      final result = await ApiService.cancelSos(
        baseUrl: widget.baseUrl,
        incidentId: widget.incidentId,
        pin: enteredPin,
        userId: widget.userId,
      );
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _inlineError = e.toString().replaceFirst('Exception: ', '');
      });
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
