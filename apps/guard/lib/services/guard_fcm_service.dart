import 'dart:async';

import 'package:asap_core/asap_core.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;

const String kGuardSosNotificationChannelId = 'asap_guard_sos_alerts';
const String kGuardSosNotificationChannelName = 'ASAP SOS Emergency Alerts';
const String kGuardSosNotificationChannelDescription =
    'Urgent campus SOS alerts for patrolling guards';

/// Abstraction over FirebaseMessaging so tests can verify token registration,
/// refresh, push delivery, and complete shutdown on logout or 401.
abstract class GuardMessagingClient {
  Stream<Map<String, dynamic>> get onForegroundMessageData;
  Stream<Map<String, dynamic>> get onMessageOpenedAppData;
  Stream<String> get onRegistered;
  Future<Map<String, dynamic>?> getInitialMessageData();
  Future<void> register();
  Future<void> unregister();
  Future<void> requestPermission();
}

class FirebaseGuardMessagingClient implements GuardMessagingClient {
  final FirebaseMessaging _messaging;

  FirebaseGuardMessagingClient({FirebaseMessaging? messaging})
      : _messaging = messaging ?? FirebaseMessaging.instance;

  @override
  Stream<Map<String, dynamic>> get onForegroundMessageData =>
      FirebaseMessaging.onMessage.map((msg) => msg.data);

  @override
  Stream<Map<String, dynamic>> get onMessageOpenedAppData =>
      FirebaseMessaging.onMessageOpenedApp.map((msg) => msg.data);

  @override
  Stream<String> get onRegistered => _messaging.onRegistered;

  @override
  Future<Map<String, dynamic>?> getInitialMessageData() async {
    final msg = await _messaging.getInitialMessage();
    return msg?.data;
  }

  @override
  Future<void> register() => _messaging.register();

  @override
  Future<void> unregister() => _messaging.unregister();

  @override
  Future<void> requestPermission() async {
    await _messaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );
  }
}

/// Abstraction over local notifications so background alerts and tap routing
/// stay clean and unit-testable without native Android channels in tests.
abstract class GuardLocalNotifier {
  Future<void> initialize({
    required void Function(String incidentId) onNotificationTap,
  });

  Future<String?> getLaunchIncidentId();

  Future<void> showEmergencyNotification(GuardPushAlert alert);

  Future<void> cancelAll();
}

class FlutterGuardLocalNotifier implements GuardLocalNotifier {
  final FlutterLocalNotificationsPlugin _plugin;
  bool _initialized = false;

  FlutterGuardLocalNotifier({FlutterLocalNotificationsPlugin? plugin})
      : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  @override
  Future<void> initialize({
    required void Function(String incidentId) onNotificationTap,
  }) async {
    if (_initialized) return;
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
      onDidReceiveNotificationResponse: (response) {
        final payload = response.payload?.trim() ?? '';
        if (payload.isNotEmpty) {
          onNotificationTap(payload);
        }
      },
    );

    final androidPlugin = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin != null) {
      await androidPlugin.createNotificationChannel(
        const AndroidNotificationChannel(
          kGuardSosNotificationChannelId,
          kGuardSosNotificationChannelName,
          description: kGuardSosNotificationChannelDescription,
          importance: Importance.max,
          playSound: true,
          enableVibration: true,
        ),
      );
      await androidPlugin.requestNotificationsPermission();
    }
    _initialized = true;
  }

  @override
  Future<String?> getLaunchIncidentId() async {
    final details = await _plugin.getNotificationAppLaunchDetails();
    if (details == null || !details.didNotificationLaunchApp) {
      return null;
    }
    final payload = details.notificationResponse?.payload?.trim() ?? '';
    return payload.isEmpty ? null : payload;
  }

  @override
  Future<void> showEmergencyNotification(GuardPushAlert alert) async {
    final notificationId = alert.incidentId.hashCode & 0x7fffffff;
    await _plugin.show(
      id: notificationId,
      title: alert.notificationTitle,
      body: alert.notificationBody,
      payload: alert.incidentId,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          kGuardSosNotificationChannelId,
          kGuardSosNotificationChannelName,
          channelDescription: kGuardSosNotificationChannelDescription,
          importance: Importance.max,
          priority: Priority.high,
          category: AndroidNotificationCategory.alarm,
        ),
      ),
    );
  }

  @override
  Future<void> cancelAll() => _plugin.cancelAll();
}

/// Top-level background FCM handler executed when `apps/guard` receives a
/// data-only high-priority SOS push while backgrounded or terminated.
/// Displays a non-coordinate notification showing student ID, nearest Safe
/// Haven, and location status text so Step 8's locked-screen alarm pipeline can
/// build cleanly on the same data-only backend payload.
@pragma('vm:entry-point')
Future<void> guardFirebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp();
    }
  } catch (_) {}
  // On Android, native AsapGuardMessagingService starts/stops GuardAlarmForegroundService
  // directly (full-screen intent + USAGE_ALARM audio + persistent state) before
  // Flutter background isolate wakes up, avoiding duplicate notifications.
}

/// Manages guard FCM lifecycle: token registration on login & app launch,
/// refresh sync, foreground push streaming, background tap navigation, and
/// complete teardown + backend unregister on logout / 401 expiry.
class GuardFcmService {
  final GuardMessagingClient Function()? messagingFactory;
  final GuardLocalNotifier _localNotifier;
  final http.Client? httpClient;

  GuardMessagingClient? _messaging;
  StreamSubscription<Map<String, dynamic>>? _onMessageSub;
  StreamSubscription<Map<String, dynamic>>? _onOpenedSub;
  StreamSubscription<String>? _onRegisteredSub;

  int _generation = 0;
  bool _running = false;
  void Function(GuardPushAlert alert)? _onForegroundAlert;
  void Function(GuardLifecyclePush event)? _onLifecyclePush;
  void Function(String incidentId)? _onOpenIncident;

  GuardFcmService({
    this.messagingFactory,
    GuardLocalNotifier? localNotifier,
    this.httpClient,
  }) : _localNotifier = localNotifier ?? FlutterGuardLocalNotifier();

  bool get isRunning => _running;

  Future<void> start({
    required String baseUrl,
    required String userId,
    required String authToken,
    required void Function(GuardPushAlert alert) onForegroundAlert,
    void Function(GuardLifecyclePush event)? onLifecyclePush,
    required void Function(String incidentId) onOpenIncident,
  }) async {
    await _cancelSubscriptions();

    final gen = ++_generation;
    _running = true;
    _onForegroundAlert = onForegroundAlert;
    _onLifecyclePush = onLifecyclePush;
    _onOpenIncident = onOpenIncident;

    try {
      await _localNotifier.initialize(
        onNotificationTap: (incidentId) {
          if (_running && gen == _generation) {
            _onOpenIncident?.call(incidentId);
          }
        },
      );
    } catch (_) {}

    if (!_running || gen != _generation) return;

    try {
      _messaging ??=
          messagingFactory?.call() ?? FirebaseGuardMessagingClient();
      final messaging = _messaging!;

      await messaging.requestPermission();
      if (!_running || gen != _generation) return;

      _onMessageSub = messaging.onForegroundMessageData.listen((data) {
        if (!_running || gen != _generation) return;
        final sosAlert = GuardPushAlert.tryParse(data);
        if (sosAlert != null) {
          _onForegroundAlert?.call(sosAlert);
          return;
        }
        final lifecyclePush = GuardLifecyclePush.tryParse(data);
        if (lifecyclePush != null) {
          _onLifecyclePush?.call(lifecyclePush);
        }
      });

      _onOpenedSub = messaging.onMessageOpenedAppData.listen((data) {
        if (!_running || gen != _generation) return;
        final alert = GuardPushAlert.tryParse(data);
        if (alert != null) {
          _onOpenIncident?.call(alert.incidentId);
        }
      });

      _onRegisteredSub = messaging.onRegistered.listen((newToken) {
        if (!_running || gen != _generation) return;
        final trimmed = newToken.trim();
        if (trimmed.isEmpty) return;
        unawaited(
          _syncToken(
            gen: gen,
            baseUrl: baseUrl,
            userId: userId,
            authToken: authToken,
            fcmToken: trimmed,
          ),
        );
      });

      await messaging.register();

      if (_running && gen == _generation) {
        final initialData = await messaging.getInitialMessageData();
        if (_running && gen == _generation && initialData != null) {
          final alert = GuardPushAlert.tryParse(initialData);
          if (alert != null) {
            _onOpenIncident?.call(alert.incidentId);
          }
        }
      }

      if (_running && gen == _generation) {
        final launchedIncidentId = await _localNotifier.getLaunchIncidentId();
        if (_running && gen == _generation && launchedIncidentId != null) {
          _onOpenIncident?.call(launchedIncidentId);
        }
      }
    } catch (e) {
      debugPrint('[ASAP Guard FCM] Setup skipped or failed (${e.runtimeType}).');
    }
  }

  Future<void> _syncToken({
    required int gen,
    required String baseUrl,
    required String userId,
    required String authToken,
    required String fcmToken,
  }) async {
    if (!_running || gen != _generation) return;
    try {
      await ApiService.registerFcmToken(
        baseUrl: baseUrl,
        campusRegId: userId,
        fcmToken: fcmToken,
        role: 'guard',
        authToken: authToken,
        client: httpClient,
      );
    } on ApiUnauthorizedException {
      // ApiService.onUnauthorized notifies controller to stop all services cleanly.
    } catch (e) {
      debugPrint('[ASAP Guard FCM] Token sync failed (${e.runtimeType}).');
    }
  }

  /// Stops all FCM listeners immediately. When [unregisterFromBackend] is true
  /// (explicit logout), also clears the backend DB token and deletes the local
  /// Firebase token so the former guard stops receiving emergency pushes.
  Future<void> stop({
    bool unregisterFromBackend = false,
    String? baseUrl,
    String? authToken,
  }) async {
    _running = false;
    _generation++;
    _onForegroundAlert = null;
    _onLifecyclePush = null;
    _onOpenIncident = null;
    await _cancelSubscriptions();

    if (unregisterFromBackend) {
      if (baseUrl != null &&
          baseUrl.trim().isNotEmpty &&
          authToken != null &&
          authToken.trim().isNotEmpty) {
        try {
          await ApiService.unregisterFcmToken(
            rawBaseUrl: baseUrl,
            authToken: authToken,
            client: httpClient,
          );
        } catch (e) {
          debugPrint(
            '[ASAP Guard FCM] Backend unregister failed (${e.runtimeType}).',
          );
        }
      }

      try {
        await _messaging?.unregister();
      } catch (e) {
        debugPrint(
          '[ASAP Guard FCM] Local unregister failed (${e.runtimeType}).',
        );
      }
    }

    try {
      await _localNotifier.cancelAll();
    } catch (_) {}
  }

  Future<void> _cancelSubscriptions() async {
    final subs = <StreamSubscription<dynamic>?>[
      _onMessageSub,
      _onOpenedSub,
      _onRegisteredSub,
    ];
    _onMessageSub = null;
    _onOpenedSub = null;
    _onRegisteredSub = null;
    for (final sub in subs) {
      if (sub != null) {
        await sub.cancel();
      }
    }
  }
}
