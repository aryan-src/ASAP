import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';

import 'screens/guard_alarm_screen.dart';
import 'screens/guard_incidents_screen.dart';
import 'screens/guard_login_screen.dart';
import 'services/guard_app_controller.dart';
import 'services/guard_audio_controller.dart';
import 'services/guard_fcm_service.dart';
import 'services/guard_incident_poller.dart';
import 'services/guard_session_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp();
    }
    FirebaseMessaging.onBackgroundMessage(
      guardFirebaseMessagingBackgroundHandler,
    );
  } catch (e) {
    // Allows running in environments without google-services.json; 5s polling still operates.
    debugPrint('[ASAP Guard] Firebase initialization skipped (${e.runtimeType}).');
  }

  final controller = GuardAppController(
    session: GuardSessionService(),
    fcmService: GuardFcmService(),
    poller: GuardIncidentPoller(),
  );
  unawaited(controller.initialize());

  runApp(AsapGuardApp(controller: controller));
}

class AsapGuardApp extends StatefulWidget {
  final GuardAppController controller;
  final TileProvider? mapTileProvider;
  final GuardAudioPlayerAdapter Function()? audioPlayerFactory;

  const AsapGuardApp({
    super.key,
    required this.controller,
    this.mapTileProvider,
    this.audioPlayerFactory,
  });

  @override
  State<AsapGuardApp> createState() => _AsapGuardAppState();
}

class _AsapGuardAppState extends State<AsapGuardApp> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  bool _wasAuthenticated = false;
  bool _wasShowingAlarm = false;

  @override
  void initState() {
    super.initState();
    _wasAuthenticated = widget.controller.isAuthenticated;
    _wasShowingAlarm = widget.controller.shouldShowFullScreenAlarm;
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void didUpdateWidget(covariant AsapGuardApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _wasAuthenticated = widget.controller.isAuthenticated;
      _wasShowingAlarm = widget.controller.shouldShowFullScreenAlarm;
      widget.controller.addListener(_onControllerChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    final isNowAuthenticated = widget.controller.isAuthenticated;
    final isNowShowingAlarm = widget.controller.shouldShowFullScreenAlarm;
    // Pop pushed detail/setup screens immediately upon logout, 401 expiry, or
    // whenever a locked-screen / urgent full-screen alarm activates.
    if ((_wasAuthenticated && !isNowAuthenticated) ||
        (!_wasShowingAlarm && isNowShowingAlarm)) {
      _navigatorKey.currentState?.popUntil((route) => route.isFirst);
    }
    _wasAuthenticated = isNowAuthenticated;
    _wasShowingAlarm = isNowShowingAlarm;
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ASAP Guard',
      navigatorKey: _navigatorKey,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF020617),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFDC2626),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: widget.controller.isInitializing
          ? const Scaffold(
              body: Center(child: CircularProgressIndicator()),
            )
          : (widget.controller.shouldShowFullScreenAlarm
              ? GuardAlarmScreen(
                  controller: widget.controller,
                  alarm: widget.controller.activeAlarm!,
                )
              : (widget.controller.isAuthenticated
                  ? GuardIncidentsScreen(
                      controller: widget.controller,
                      mapTileProvider: widget.mapTileProvider,
                      audioPlayerFactory: widget.audioPlayerFactory,
                    )
                  : GuardLoginScreen(controller: widget.controller))),
    );
  }
}
