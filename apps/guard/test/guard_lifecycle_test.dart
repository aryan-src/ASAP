import 'dart:async';
import 'dart:convert';

import 'package:asap_core/asap_core.dart';
import 'package:asap_guard/main.dart';
import 'package:asap_guard/screens/guard_incident_detail_screen.dart';
import 'package:asap_guard/screens/guard_setup_check_screen.dart';
import 'package:asap_guard/services/guard_alarm_platform.dart';
import 'package:asap_guard/services/guard_app_controller.dart';
import 'package:asap_guard/services/guard_audio_controller.dart';
import 'package:asap_guard/services/guard_fcm_service.dart';
import 'package:asap_guard/services/guard_incident_poller.dart';
import 'package:asap_guard/services/guard_session_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

class _MemStore implements GuardKeyValueStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<Map<String, String>> readAll() async =>
      Map<String, String>.from(values);

  @override
  Future<void> write({required String key, required String value}) async {
    values[key] = value;
  }

  @override
  Future<void> delete({required String key}) async {
    values.remove(key);
  }
}

class _FakeMessaging implements GuardMessagingClient {
  final StreamController<Map<String, dynamic>> fgCtrl =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> openCtrl =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<String> regCtrl = StreamController<String>.broadcast();

  bool throwOnRegister = false;

  @override
  Stream<Map<String, dynamic>> get onForegroundMessageData => fgCtrl.stream;

  @override
  Stream<Map<String, dynamic>> get onMessageOpenedAppData => openCtrl.stream;

  @override
  Stream<String> get onRegistered => regCtrl.stream;

  @override
  Future<Map<String, dynamic>?> getInitialMessageData() async => null;

  @override
  Future<void> register() async {
    if (throwOnRegister) {
      throw StateError('API disabled');
    }
    if (!regCtrl.isClosed) regCtrl.add('fid_test_guard');
  }

  @override
  Future<void> requestPermission() async {}

  @override
  Future<void> unregister() async {}

  Future<void> dispose() async {
    await fgCtrl.close();
    await openCtrl.close();
    await regCtrl.close();
  }
}

class _FakeLocalNotifier implements GuardLocalNotifier {
  @override
  Future<void> cancelAll() async {}

  @override
  Future<String?> getLaunchIncidentId() async => null;

  @override
  Future<void> initialize({
    required void Function(String incidentId) onNotificationTap,
  }) async {}

  @override
  Future<void> showEmergencyNotification(GuardPushAlert alert) async {}
}

class _FakeAlarmPlatform implements GuardAlarmPlatform {
  final StreamController<GuardAlarmState> stateCtrl =
      StreamController<GuardAlarmState>.broadcast();
  final StreamController<AlarmStopEvent> stopCtrl =
      StreamController<AlarmStopEvent>.broadcast();
  final StreamController<CancelledNoticeEvent> cancelCtrl =
      StreamController<CancelledNoticeEvent>.broadcast();

  final List<bool> loggedInHistory = <bool>[];
  final List<GuardAlarmState> triggeredAlarms = <GuardAlarmState>[];
  final List<({String? incidentId, String reason})> stopCalls =
      <({String? incidentId, String reason})>[];
  int silenceCalls = 0;

  GuardAlarmState? persistedAlarm;
  CancelledNoticeEvent? pendingCancelled;
  GuardSetupCheckStatus setupStatus = const GuardSetupCheckStatus(
    notificationsGranted: false,
    fullScreenIntentGranted: false,
    batteryOptimizationIgnored: false,
    alarmVolumePercent: 0,
    dndPolicyAccessGranted: false,
    interruptionFilter: 'none',
  );

  int notificationReqCalls = 0;
  int fullScreenSettingsCalls = 0;
  int batterySettingsCalls = 0;
  int volumeSettingsCalls = 0;
  int dndSettingsCalls = 0;

  @override
  Stream<GuardAlarmState> get onAlarmStateChanged => stateCtrl.stream;

  @override
  Stream<AlarmStopEvent> get onAlarmStopped => stopCtrl.stream;

  @override
  Stream<CancelledNoticeEvent> get onCancelledNotice => cancelCtrl.stream;

  @override
  Future<void> setGuardLoggedIn(bool loggedIn) async {
    loggedInHistory.add(loggedIn);
  }

  @override
  Future<GuardAlarmState?> getActiveAlarmState() async => persistedAlarm;

  @override
  Future<CancelledNoticeEvent?> popPendingCancelledNotice() async {
    final val = pendingCancelled;
    pendingCancelled = null;
    return val;
  }

  @override
  Future<void> triggerAlarmNow(GuardAlarmState state) async {
    persistedAlarm = state;
    triggeredAlarms.add(state);
  }

  @override
  Future<void> silenceAlarm() async {
    silenceCalls++;
    if (persistedAlarm != null) {
      persistedAlarm = persistedAlarm!.copyWith(silenced: true, ringPhase: 'silenced');
    }
  }

  @override
  Future<void> stopAlarm({String? incidentId, String reason = 'stopped'}) async {
    stopCalls.add((incidentId: incidentId, reason: reason));
    if (incidentId == null || persistedAlarm?.incidentId == incidentId) {
      persistedAlarm = null;
    }
  }

  @override
  Future<GuardSetupCheckStatus> getSetupCheckStatus() async => setupStatus;

  @override
  Future<bool> requestNotificationPermission() async {
    notificationReqCalls++;
    return true;
  }

  @override
  Future<void> openFullScreenIntentSettings() async {
    fullScreenSettingsCalls++;
  }

  @override
  Future<void> openBatteryOptimizationSettings() async {
    batterySettingsCalls++;
  }

  @override
  Future<void> openAlarmVolumeSettings() async {
    volumeSettingsCalls++;
  }

  @override
  Future<void> openDndPolicySettings() async {
    dndSettingsCalls++;
  }

  @override
  Future<void> dispose() async {
    await stateCtrl.close();
    await stopCtrl.close();
    await cancelCtrl.close();
  }
}

class _NoopAudioPlayer implements GuardAudioPlayerAdapter {
  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();
  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();
  @override
  Stream<Duration?> get durationStream => const Stream<Duration?>.empty();
  @override
  Stream<void> get completedStream => const Stream<void>.empty();
  @override
  bool get isPlaying => false;
  @override
  Future<void> setUrl(String url) async {}
  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

Map<String, dynamic> _mockCampusJson() => {
      'campus_id': 'pw_lko_demo',
      'name': 'PW IOI Campus',
      'center_lat': 26.7841,
      'center_lon': 80.9920,
      'radius_m': 1000.0,
      'min_radius_m': 0.0,
      'sanctuaries': [],
      'map': {'tile_url': null, 'attribution': '', 'maxZoom': 19},
    };

Map<String, dynamic> _incidentJson({
  String id = 'INC_ALARM_1',
  String lifecycleState = 'triggered',
  String? ackBy,
  String? respBy,
  bool isDuress = false,
}) =>
    {
      'incident_id': id,
      'user_id': 'STU_101',
      'user_name': 'Student One',
      'campus_id': 'pw_lko_demo',
      'latitude': 26.7841,
      'longitude': 80.9920,
      'location_status': 'live',
      'battery_level': 65,
      'status': 'ACTIVE',
      'lifecycle_state': lifecycleState,
      'acknowledged_by': ackBy,
      'responding_by': respBy,
      'is_duress': isDuress,
      'visual_otp_color': '#FFBF00',
      'visual_otp_code': 'AMBER FALCON',
      'nearest_haven': {
        'id': 'SANC_01',
        'name': 'Lulu Mall Haven',
        'distance_m': 90.0,
        'latitude': 26.7843,
        'longitude': 80.9915,
      },
      'created_at': '2026-12-20T12:00:00Z',
      'audio_evidence': [],
    };

void main() {
  tearDown(() {
    ApiService.tokenProvider = null;
    ApiService.onUnauthorized = null;
  });

  testWidgets(
      '401 during Acknowledge keeps alarm ringing, routes to Login, and completes acknowledge after sign-in (Change B & F)',
      timeout: const Timeout(Duration(seconds: 15)),
      (tester) async {
    final store = _MemStore()
      ..values.addAll({
        'asap_guard_access_token': 'stale_jwt',
        'asap_guard_user_id': 'GRD_01',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final alarmPlatform = _FakeAlarmPlatform();
    final messaging = _FakeMessaging();
    addTearDown(messaging.dispose);

    var ackCallsWithFreshJwt = 0;
    var activeLifecycle = 'triggered';
    String? ackBy;

    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/auth/login') {
        return http.Response(
          jsonEncode({
            'access_token': 'fresh_guard_jwt',
            'role': 'guard',
            'user_id': 'GRD_01',
            'campus_id': 'pw_lko_demo',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/users/fcm-token') {
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': 'GRD_01',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/users/fcm-token' &&
          request.method == 'DELETE') {
        return http.Response(
          jsonEncode({
            'status': 'unregistered',
            'campus_reg_id': 'GRD_01',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode(_mockCampusJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(
          jsonEncode([
            _incidentJson(
              id: 'INC_ALARM_1',
              lifecycleState: activeLifecycle,
              ackBy: ackBy,
            ),
          ]),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_ALARM_1/acknowledge') {
        if (request.headers['Authorization'] == 'Bearer stale_jwt') {
          return http.Response(jsonEncode({'detail': 'Expired'}), 401);
        }
        ackCallsWithFreshJwt++;
        activeLifecycle = 'acknowledged';
        ackBy = 'GRD_01';
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_ALARM_1',
            'status': 'ACTIVE',
            'lifecycle_state': 'acknowledged',
            'actor_id': 'GRD_01',
            'is_original_handler': true,
            'acknowledged_by': 'GRD_01',
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeLocalNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      alarmPlatform: alarmPlatform,
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(
      AsapGuardApp(
        controller: controller,
        audioPlayerFactory: () => _NoopAudioPlayer(),
      ),
    );
    await tester.pumpAndSettle();

    // Push incoming ASAP_SOS -> opens full-screen GuardAlarmScreen
    messaging.fgCtrl.add({
      'type': 'ASAP_SOS',
      'incident_id': 'INC_ALARM_1',
      'student_id': 'STU_101',
      'nearest_haven_name': 'Lulu Mall Haven',
      'location_status': 'live',
      'visual_otp_code': 'AMBER FALCON',
      'visual_otp_color': '#FFBF00',
    });
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('guard_alarm_screen_INC_ALARM_1')),
      findsOneWidget,
    );
    expect(alarmPlatform.triggeredAlarms, hasLength(1));

    // Guard taps ACKNOWLEDGE while JWT is expired (401):
    // Alarm MUST keep ringing (stopAlarm NOT called), guard goes to login, pending ack saved.
    await tester.tap(find.byKey(const ValueKey('guard_alarm_ack_button')));
    await tester.pumpAndSettle();

    expect(alarmPlatform.stopCalls, isEmpty);
    expect(alarmPlatform.persistedAlarm?.incidentId, 'INC_ALARM_1');
    expect(controller.activeAlarm?.incidentId, 'INC_ALARM_1');
    expect(controller.pendingAcknowledgeIncidentId, 'INC_ALARM_1');
    // Native logged-in flag cleared on session wipe (Change F)
    expect(alarmPlatform.loggedInHistory.last, isFalse);
    expect(
      find.byKey(const ValueKey('guard_login_pending_ack_banner')),
      findsOneWidget,
    );

    // Guard signs back in -> auto-completes acknowledge with fresh JWT & stops alarm!
    await tester.enterText(
      find.byKey(const ValueKey('guard_login_user_id')),
      'GRD_01',
    );
    await tester.enterText(
      find.byKey(const ValueKey('guard_login_password')),
      'secret',
    );
    await tester.tap(find.byKey(const ValueKey('guard_login_submit')));
    await tester.pumpAndSettle();

    expect(ackCallsWithFreshJwt, 1);
    expect(alarmPlatform.loggedInHistory.last, isTrue);
    expect(
      alarmPlatform.stopCalls.any((c) => c.incidentId == 'INC_ALARM_1'),
      isTrue,
    );
    expect(controller.activeAlarm, isNull);
    expect(controller.pendingAcknowledgeIncidentId, isNull);
    expect(find.text('ACKNOWLEDGED'), findsAtLeastNWidgets(1));

    // Logout sets guard_logged_in=false and stops alarm
    await tester.runAsync(() => controller.logout());
    await tester.pumpAndSettle();
    expect(alarmPlatform.loggedInHistory.last, isFalse);
    expect(controller.isAuthenticated, isFalse);
  });

  testWidgets(
      '409 conflicts distinguish Taken by X vs Cancelled by student, ASAP_SOS_CANCELLED shows dismissible banner, and Detail advances En route -> Resolve (Decision 1 & Change A/C)',
      timeout: const Timeout(Duration(seconds: 15)),
      (tester) async {
    final store = _MemStore()
      ..values.addAll({
        'asap_guard_access_token': 'guard_jwt',
        'asap_guard_user_id': 'GRD_02',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final alarmPlatform = _FakeAlarmPlatform();
    final messaging = _FakeMessaging();
    addTearDown(messaging.dispose);

    String? nextResolveOutcome;
    String? nextResolveNote;
    var activeList = [
      _incidentJson(
        id: 'INC_409_TAKEN',
        lifecycleState: 'triggered',
      ),
      _incidentJson(
        id: 'INC_HANDOFF',
        lifecycleState: 'acknowledged',
        ackBy: 'GRD_01',
      ),
    ];

    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/users/fcm-token') {
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': 'GRD_02',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode(_mockCampusJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(jsonEncode(activeList), 200);
      }
      if (request.url.path == '/api/v1/sos/INC_409_TAKEN/acknowledge') {
        return http.Response(
          jsonEncode({
            'detail': 'Already acknowledged by GRD_01',
            'conflict_reason': 'already_acknowledged',
            'lifecycle_state': 'acknowledged',
            'acknowledged_by': 'GRD_01',
          }),
          409,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_HANDOFF/en-route') {
        activeList = [
          _incidentJson(
            id: 'INC_HANDOFF',
            lifecycleState: 'responding',
            ackBy: 'GRD_01',
            respBy: 'GRD_02',
          ),
        ];
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_HANDOFF',
            'status': 'ACTIVE',
            'lifecycle_state': 'responding',
            'actor_id': 'GRD_02',
            'is_original_handler': false,
            'acknowledged_by': 'GRD_01',
            'responding_by': 'GRD_02',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_HANDOFF/resolve-request') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        nextResolveOutcome = body['outcome'] as String?;
        nextResolveNote = body['note'] as String?;
        activeList = [
          {
            ..._incidentJson(
              id: 'INC_HANDOFF',
              lifecycleState: 'responding',
              ackBy: 'GRD_01',
              respBy: 'GRD_02',
            ),
            'resolve_request_status': 'pending',
            'resolve_requested_by': 'GRD_02',
            'resolve_requested_outcome': nextResolveOutcome,
            'resolve_requested_note': nextResolveNote,
          },
        ];
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_HANDOFF',
            'status': 'ACTIVE',
            'lifecycle_state': 'responding',
            'actor_id': 'GRD_02',
            'is_original_handler': false,
            'acknowledged_by': 'GRD_01',
            'responding_by': 'GRD_02',
            'resolve_request_status': 'pending',
            'resolve_requested_by': 'GRD_02',
            'resolve_requested_outcome': nextResolveOutcome,
            'resolve_requested_note': nextResolveNote,
          }),
          200,
        );
      }
      return http.Response('[]', 200);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeLocalNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      alarmPlatform: alarmPlatform,
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(
      AsapGuardApp(
        controller: controller,
        audioPlayerFactory: () => _NoopAudioPlayer(),
      ),
    );
    await tester.pumpAndSettle();

    // Incoming ASAP_SOS for INC_409_TAKEN -> tap ACKNOWLEDGE -> gets 409 Taken by GRD_01 -> stops alarm
    messaging.fgCtrl.add({
      'type': 'ASAP_SOS',
      'incident_id': 'INC_409_TAKEN',
      'student_id': 'STU_101',
      'nearest_haven_name': 'Lulu Mall Haven',
      'location_status': 'live',
    });
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('guard_alarm_ack_button')));
    await tester.pumpAndSettle();

    expect(alarmPlatform.stopCalls.last.incidentId, 'INC_409_TAKEN');
    expect(find.text('Taken by GRD_01'), findsOneWidget);

    // ASAP_SOS_CANCELLED push stops alarm & shows persistent dismissible banner (Change C)
    messaging.fgCtrl.add({
      'type': 'ASAP_SOS',
      'incident_id': 'INC_CANCEL_PUSH',
      'student_id': 'STU_999',
      'nearest_haven_name': 'Lulu Mall Haven',
      'location_status': 'unavailable',
    });
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('guard_alarm_screen_INC_CANCEL_PUSH')),
      findsOneWidget,
    );

    messaging.fgCtrl.add({
      'type': 'ASAP_SOS_CANCELLED',
      'incident_id': 'INC_CANCEL_PUSH',
      'student_id': 'STU_999',
      'lifecycle_state': 'resolved',
      'resolved_outcome': 'student_cancelled',
    });
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('guard_alarm_screen_INC_CANCEL_PUSH')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('guard_cancelled_banner')), findsOneWidget);
    expect(find.text('Cancelled by student (STU_999) with PIN'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('guard_cancelled_dismiss_button')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('guard_cancelled_banner')), findsNothing);

    // Open INC_HANDOFF (acknowledged by GRD_01) as GRD_02 -> advance En route -> Resolve (Decision 1)
    await tester.tap(find.byKey(const ValueKey('incident_card_INC_HANDOFF')));
    await tester.pumpAndSettle();
    expect(find.byType(GuardIncidentDetailScreen), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('detail_en_route_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('detail_lifecycle_feedback')), findsOneWidget);
    expect(
      find.textContaining('originally acknowledged by GRD_01'),
      findsAtLeastNWidgets(1),
    );

    await tester.tap(find.byKey(const ValueKey('detail_resolve_button')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('resolve_outcome_referred_112')),
    );
    await tester.enterText(
      find.byKey(const ValueKey('resolve_note_field')),
      'Ambulance arrived',
    );
    await tester.tap(find.byKey(const ValueKey('resolve_confirm_button')));
    await tester.pumpAndSettle();

    expect(nextResolveOutcome, 'referred_112');
    expect(nextResolveNote, 'Ambulance arrived');
    // Request resolve MUST keep incident open in pending state rather than popping
    expect(find.byType(GuardIncidentDetailScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('detail_resolve_pending_banner')), findsOneWidget);
    expect(find.byKey(const ValueKey('detail_resolve_button')), findsNothing);
  });

  testWidgets(
      'Needs Admin Review & Duress alerts exclude requester, and duress hides Request Resolve in detail view',
      (tester) async {
    final store = _MemStore()
      ..values.addAll({
        'asap_guard_access_token': 'guard_jwt',
        'asap_guard_user_id': 'GRD_02',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final messaging = _FakeMessaging();
    addTearDown(messaging.dispose);

    final activeList = [
      {
        ..._incidentJson(
          id: 'INC_REV',
          lifecycleState: 'responding',
          ackBy: 'GRD_01',
          respBy: 'GRD_01',
        ),
        'resolve_request_status': 'pending',
        'resolve_requested_by': 'GRD_01',
        'needs_admin_review': false,
      },
      {
        ..._incidentJson(
          id: 'INC_DUR',
          lifecycleState: 'responding',
          ackBy: 'GRD_01',
          respBy: 'GRD_01',
        ),
        'status': 'DURESS_ACTIVE',
        'is_duress': true,
      },
    ];

    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode(_mockCampusJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(jsonEncode(activeList), 200);
      }
      return http.Response('[]', 200);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeLocalNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      alarmPlatform: _FakeAlarmPlatform(),
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(
      AsapGuardApp(
        controller: controller,
        audioPlayerFactory: () => _NoopAudioPlayer(),
      ),
    );
    await tester.pumpAndSettle();

    // Push targeted with excluded_guard_id = GRD_02 is ignored by GRD_02
    messaging.fgCtrl.add({
      'type': 'ASAP_NEEDS_ADMIN_REVIEW',
      'incident_id': 'INC_EXCLUDED',
      'student_id': 'STU_999',
      'reason': 'timeout',
      'excluded_guard_id': 'GRD_02',
    });
    await tester.pumpAndSettle();
    expect(controller.activeBanner, isNull);

    // Push excluding GRD_01 DOES alert GRD_02
    messaging.fgCtrl.add({
      'type': 'ASAP_NEEDS_ADMIN_REVIEW',
      'incident_id': 'INC_REV',
      'student_id': 'STU_101',
      'reason': 'rejected_by_student',
      'excluded_guard_id': 'GRD_01',
    });
    await tester.pumpAndSettle();
    expect(controller.activeBanner, isNotNull);
    expect(controller.activeBanner!.title, contains('NEEDS ADMIN REVIEW'));
    controller.dismissBanner();
    await tester.pumpAndSettle();

    // Duress incident shows Admin Only banner and hides Request Resolve button
    await tester.tap(find.byKey(const ValueKey('incident_card_INC_DUR')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('detail_duress_admin_only_banner')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('detail_resolve_button')), findsNothing);
  });

  testWidgets(
      'App restart preserves unstopped alarm without stop condition, and Setup Check lists all 5 items (Req 10 & Change E)',
      timeout: const Timeout(Duration(seconds: 15)),
      (tester) async {
    final store = _MemStore()
      ..values.addAll({
        'asap_guard_access_token': 'guard_jwt',
        'asap_guard_user_id': 'GRD_01',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final alarmPlatform = _FakeAlarmPlatform()
      ..persistedAlarm = const GuardAlarmState(
        incidentId: 'INC_PERSIST',
        studentId: 'STU_202',
        nearestHavenName: 'Lulu Mall Haven',
        locationStatus: 'stale',
        locationAgeSeconds: 180,
        locationSummary: 'Stale GPS (3m old)',
        visualOtpCode: 'COBALT SHIELD',
        visualOtpColor: '#38BDF8',
        isDuress: false,
        timedOut: true,
        ringPhase: 'timed_out',
      );
    final messaging = _FakeMessaging();
    addTearDown(messaging.dispose);

    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/users/fcm-token') {
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': 'GRD_01',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode(_mockCampusJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(
          jsonEncode([
            _incidentJson(id: 'INC_PERSIST', lifecycleState: 'triggered'),
          ]),
          200,
        );
      }
      return http.Response('[]', 200);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeLocalNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      alarmPlatform: alarmPlatform,
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(AsapGuardApp(controller: controller));
    await tester.pumpAndSettle();

    // Persisted alarm stays visible after restart while incident remains triggered
    expect(
      find.byKey(const ValueKey('guard_alarm_screen_INC_PERSIST')),
      findsOneWidget,
    );
    expect(
      find.textContaining('30-minute ring cap reached'),
      findsOneWidget,
    );

    // Silence sound only -> opens list, opens Setup Check -> all 5 items rendered & wired
    await tester.tap(find.byKey(const ValueKey('guard_alarm_silence_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('guard_setup_check_button')));
    await tester.pumpAndSettle();

    expect(find.byType(GuardSetupCheckScreen), findsOneWidget);
    expect(
      find.byKey(const ValueKey('setup_item_notifications')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('setup_item_fullscreen')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('setup_item_battery')), findsOneWidget);
    expect(find.byKey(const ValueKey('setup_item_volume')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('setup_item_dnd_override')),
      findsOneWidget,
    );

    await tester.tap(find.text('Allow Override'));
    await tester.pumpAndSettle();
    expect(alarmPlatform.dndSettingsCalls, 1);

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('setup_item_push_registration')),
      200,
    );
    expect(
      find.byKey(const ValueKey('setup_item_push_registration')),
      findsOneWidget,
    );
  });

  testWidgets(
      'Setup Check clearly surfaces push registration and backend sync failures and supports retry',
      timeout: const Timeout(Duration(seconds: 15)),
      (tester) async {
    final store = _MemStore()
      ..values.addAll({
        'asap_guard_access_token': 'guard_jwt',
        'asap_guard_user_id': 'GRD_01',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final alarmPlatform = _FakeAlarmPlatform()
      ..setupStatus = const GuardSetupCheckStatus(
        notificationsGranted: true,
        fullScreenIntentGranted: true,
        batteryOptimizationIgnored: true,
        alarmVolumePercent: 100,
        dndPolicyAccessGranted: true,
        interruptionFilter: 'all',
      );
    final messaging = _FakeMessaging()..throwOnRegister = true;
    addTearDown(messaging.dispose);

    var failBackendSync = true;
    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/users/fcm-token') {
        if (failBackendSync) {
          return http.Response(jsonEncode({'detail': 'Backend unavailable'}), 503);
        }
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': 'GRD_01',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode(_mockCampusJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response('[]', 200);
      }
      return http.Response('[]', 200);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeLocalNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      alarmPlatform: alarmPlatform,
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(AsapGuardApp(controller: controller));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('guard_push_failed_banner')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('guard_setup_check_button')));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('setup_item_push_registration')),
      200,
    );
    expect(find.byKey(const ValueKey('setup_item_push_registration')), findsOneWidget);
    expect(find.textContaining('Push registration failed'), findsAtLeastNWidgets(1));

    // Allow register() to succeed, while backend token sync still fails -> surface backend error
    messaging.throwOnRegister = false;
    await tester.ensureVisible(find.text('Retry'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.textContaining('No push token reached backend'), findsAtLeastNWidgets(1));

    // Backend recovers -> Retry succeeds -> all 6 checks pass
    failBackendSync = false;
    await tester.ensureVisible(find.text('Retry'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(
      find.text('Synced — Firebase push ID registered and confirmed by backend.'),
      findsOneWidget,
    );
    await tester.scrollUntilVisible(
      find.text('All 6 locked-screen alarm & push checks passed.'),
      -200,
    );
    expect(
      find.text('All 6 locked-screen alarm & push checks passed.'),
      findsOneWidget,
    );
  });

  testWidgets(
      'Guard handles unacknowledged_timeout escalation push and allows Acknowledge + Request Resolve while timeout stays blocked',
      (tester) async {
    final store = _MemStore()
      ..values.addAll({
        'asap_guard_access_token': 'guard_jwt',
        'asap_guard_user_id': 'GRD_01',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final messaging = _FakeMessaging();
    final alarmPlatform = _FakeAlarmPlatform();
    addTearDown(() async {
      await messaging.dispose();
      await alarmPlatform.dispose();
    });

    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/users/fcm-token') {
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': 'GRD_01',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode(_mockCampusJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response('[]', 200);
      }
      if (request.url.path.endsWith('/audio')) {
        return http.Response(jsonEncode({'incident_id': 'INC_ESC_1', 'audio_evidence': []}), 200);
      }
      return http.Response('{}', 200);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeLocalNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      alarmPlatform: alarmPlatform,
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await tester.pump(const Duration(milliseconds: 50));

    // 1. Incoming ASAP_NEEDS_ADMIN_REVIEW push with unacknowledged_timeout sets escalation notice
    messaging.fgCtrl.add({
      'type': 'ASAP_NEEDS_ADMIN_REVIEW',
      'incident_id': 'INC_ESC_1',
      'student_id': 'STU_101',
      'reason': 'unacknowledged_timeout',
      'resolve_request_status': 'none',
    });
    await tester.pumpAndSettle();
    expect(
      controller.activeBanner?.body,
      contains('No guard acknowledged within timeout'),
    );
    expect(
      controller.lifecycleNoticeMessage,
      contains('No guard acknowledged within timeout'),
    );

    // 2. Detail screen with unacknowledged_timeout keeps Request Resolve enabled once acknowledged
    final unackedAckedIncident = ActiveIncident.fromJson({
      ..._incidentJson(
        id: 'INC_ESC_1',
        lifecycleState: 'acknowledged',
        ackBy: 'GRD_01',
      ),
      'needs_admin_review': true,
      'needs_admin_review_reason': 'unacknowledged_timeout',
      'resolve_request_status': 'none',
    });

    await tester.pumpWidget(
      MaterialApp(
        home: GuardIncidentDetailScreen(
          controller: controller,
          initialIncident: unackedAckedIncident,
          audioPlayerFactory: () => _NoopAudioPlayer(),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('detail_needs_admin_review_banner')), findsOneWidget);
    expect(
      find.textContaining('No guard acknowledged within timeout'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('detail_resolve_button')), findsOneWidget);

    // 3. Blocking reason 'timeout' still hides Request Resolve on detail screen
    final resolveTimedOutIncident = ActiveIncident.fromJson({
      ..._incidentJson(
        id: 'INC_ESC_2',
        lifecycleState: 'acknowledged',
        ackBy: 'GRD_01',
      ),
      'needs_admin_review': true,
      'needs_admin_review_reason': 'timeout',
      'resolve_request_status': 'timed_out',
    });
    await tester.pumpWidget(
      MaterialApp(
        home: GuardIncidentDetailScreen(
          key: const ValueKey('detail_esc_2'),
          controller: controller,
          initialIncident: resolveTimedOutIncident,
          audioPlayerFactory: () => _NoopAudioPlayer(),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('detail_needs_admin_review_banner')), findsOneWidget);
    expect(find.textContaining('Confirmation timed out'), findsOneWidget);
    expect(find.byKey(const ValueKey('detail_resolve_button')), findsNothing);
  });

  testWidgets(
      'Guard hides late_offline_duress push from excluded guards and alerts uninvolved guards via push and poll',
      (tester) async {
    final store = _MemStore()
      ..values.addAll({
        'asap_guard_access_token': 'guard_jwt',
        'asap_guard_user_id': 'GRD_02',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final messaging = _FakeMessaging();
    final alarmPlatform = _FakeAlarmPlatform();
    addTearDown(() async {
      await messaging.dispose();
      await alarmPlatform.dispose();
    });

    List<Map<String, dynamic>> activeJson = [];
    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/users/fcm-token') {
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': 'GRD_02',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode(_mockCampusJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(jsonEncode(activeJson), 200);
      }
      return http.Response('{}', 200);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeLocalNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      alarmPlatform: alarmPlatform,
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await tester.pump(const Duration(milliseconds: 50));

    // Baseline poll is empty so _pollerBaselineDone becomes true
    await controller.poller.pollOnce();

    // Excluded guard (GRD_02) MUST ignore ASAP_DURESS_ALERT listing GRD_02 in excluded_guard_ids
    messaging.fgCtrl.add({
      'type': 'ASAP_DURESS_ALERT',
      'incident_id': 'INC_LATE_HIDDEN',
      'student_id': 'STU_101',
      'lifecycle_state': 'responding',
      'is_duress': 'true',
      'needs_admin_review': 'true',
      'needs_admin_review_reason': 'late_offline_duress',
      'excluded_guard_id': 'GRD_01',
      'excluded_guard_ids': 'GRD_01,GRD_02',
    });
    await tester.pumpAndSettle();
    expect(controller.activeBanner, isNull);
    expect(controller.lifecycleNoticeMessage, isNull);

    // Push NOT excluding GRD_02 MUST alert GRD_02 with late offline duress copy
    messaging.fgCtrl.add({
      'type': 'ASAP_DURESS_ALERT',
      'incident_id': 'INC_LATE_OTHER',
      'student_id': 'STU_102',
      'lifecycle_state': 'responding',
      'is_duress': 'true',
      'needs_admin_review': 'true',
      'needs_admin_review_reason': 'late_offline_duress',
      'excluded_guard_id': 'GRD_01',
      'excluded_guard_ids': 'GRD_01,GRD_03',
    });
    await tester.pumpAndSettle();
    expect(controller.activeBanner?.title, 'DURESS ALERT: STU_102');
    expect(
      controller.activeBanner?.body,
      contains('Late offline duress PIN synced'),
    );
    expect(
      controller.lifecycleNoticeMessage,
      contains('Late offline duress on INC_LATE_OTHER'),
    );

    // Poller also raises banner when a brand-new late_offline_duress row appears after baseline
    activeJson = [
      {
        ..._incidentJson(
          id: 'INC_LATE_POLLED',
          lifecycleState: 'responding',
          ackBy: 'GRD_01',
          isDuress: true,
        ),
        'status': 'DURESS_ACTIVE',
        'needs_admin_review': true,
        'needs_admin_review_reason': 'late_offline_duress',
      }
    ];
    await controller.poller.pollOnce();
    await tester.pumpAndSettle();
    expect(controller.activeBanner?.incidentId, 'INC_LATE_POLLED');
    expect(
      controller.activeBanner?.body,
      contains('Late offline duress PIN synced'),
    );
  });
}
