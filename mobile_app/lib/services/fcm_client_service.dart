import 'dart:async';
import 'dart:io';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:mobile_app/services/api_service.dart';
import 'package:mobile_app/services/emergency_platform_service.dart';

class FcmClientService {
  static bool _initialized = false;
  static StreamSubscription<RemoteMessage>? _foregroundSub;
  static StreamSubscription<String>? _registeredSub;

  /// Safe one-time Firebase init (no-op in widget tests without native plugins).
  static Future<bool> initialize() async {
    if (_initialized) return true;
    if (Platform.environment['FLUTTER_TEST'] == 'true') {
      return false;
    }
    try {
      await Firebase.initializeApp().timeout(const Duration(seconds: 5));
      _initialized = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  static void listenForegroundMessages(
    void Function(IncomingGuardAlert alert) onAlert,
  ) {
    if (!_initialized) return;
    _foregroundSub?.cancel();
    _foregroundSub = FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      final data = message.data;
      if (data['type'] == 'ASAP_SOS') {
        final alert = IncomingGuardAlert(
          incidentId: data['incident_id']?.toString() ?? 'INC_LIVE',
          studentId: data['student_id']?.toString() ?? 'STU_101',
          havenName:
              data['nearest_haven_name']?.toString() ?? 'Campus Security Dispatch',
          distanceM: data['distance_m']?.toString() ?? '0',
          visualOtpColor: data['visual_otp_color']?.toString() ?? '#FFBF00',
          visualOtpCode: data['visual_otp_code']?.toString() ?? 'AMBER FALCON',
        );
        unawaited(EmergencyPlatformService.triggerEmergencyAlarmNow(alert));
        onAlert(alert);
      }
    });
  }

  /// Registers the app instance with FCM (FID via register/onRegistered, with
  /// classic token fallback) and saves the target on FastAPI -> Supabase.
  static Future<String> fetchAndRegisterToken({
    required String baseUrl,
    required String campusRegId,
    String role = 'guard',
  }) async {
    final ok = await initialize();
    if (!ok) {
      throw Exception('Firebase not initialized on this device');
    }

    final messaging = FirebaseMessaging.instance;
    await messaging.requestPermission(
      alert: true,
      sound: true,
      badge: true,
    );
    await EmergencyPlatformService.requestNotificationPermission();

    _registeredSub?.cancel();
    _registeredSub = messaging.onRegistered.listen((fid) {
      unawaited(
        ApiService.registerFcmToken(
          baseUrl: baseUrl,
          campusRegId: campusRegId,
          fcmToken: fid,
          role: role,
        ).catchError((_) {}),
      );
    });

    String? targetId;
    try {
      final nextFid = messaging.onRegistered.first.timeout(
        const Duration(seconds: 3),
      );
      await messaging.register();
      targetId = await nextFid;
    } catch (_) {
      // Fallback for older Play Services emulators that still return classic FCM tokens
      // ignore: deprecated_member_use
      targetId = await messaging.getToken();
    }

    if (targetId == null || targetId.trim().isEmpty) {
      throw Exception('Could not obtain FCM registration (check Google Play Services)');
    }

    await ApiService.registerFcmToken(
      baseUrl: baseUrl,
      campusRegId: campusRegId,
      fcmToken: targetId,
      role: role,
    );

    final preview =
        targetId.length > 12 ? '${targetId.substring(0, 12)}...' : targetId;
    return preview;
  }

  static Future<void> dispose() async {
    await _foregroundSub?.cancel();
    _foregroundSub = null;
    await _registeredSub?.cancel();
    _registeredSub = null;
  }
}
