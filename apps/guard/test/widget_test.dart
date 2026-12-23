import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:asap_core/asap_core.dart';
import 'package:asap_guard/main.dart';
import 'package:asap_guard/screens/guard_incident_detail_screen.dart';
import 'package:asap_guard/services/guard_alarm_platform.dart';
import 'package:asap_guard/services/guard_alert_deduplicator.dart';
import 'package:asap_guard/services/guard_app_controller.dart';
import 'package:asap_guard/services/guard_audio_controller.dart';
import 'package:asap_guard/services/guard_fcm_service.dart';
import 'package:asap_guard/services/guard_incident_poller.dart';
import 'package:asap_guard/services/guard_session_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// 1x1 transparent PNG bytes for zero-network map tile rendering in widget tests.
final Uint8List _transparentPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

class _MemoryTileProvider extends TileProvider {
  _MemoryTileProvider();

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    return MemoryImage(_transparentPng);
  }
}

class _FakeStore implements GuardKeyValueStore {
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
  final StreamController<String> registeredCtrl =
      StreamController<String>.broadcast();

  @override
  Stream<Map<String, dynamic>> get onForegroundMessageData => fgCtrl.stream;

  @override
  Stream<Map<String, dynamic>> get onMessageOpenedAppData => openCtrl.stream;

  @override
  Stream<String> get onRegistered => registeredCtrl.stream;

  @override
  Future<void> unregister() async {}

  @override
  Future<Map<String, dynamic>?> getInitialMessageData() async => null;

  @override
  Future<void> register() async {
    if (!registeredCtrl.isClosed) {
      registeredCtrl.add('widget-test-fcm-fid');
    }
  }

  @override
  Future<void> requestPermission() async {}

  Future<void> dispose() async {
    await fgCtrl.close();
    await openCtrl.close();
    await registeredCtrl.close();
  }
}

class _FakeNotifier implements GuardLocalNotifier {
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

class _FakePlayer implements GuardAudioPlayerAdapter {
  final StreamController<bool> playingCtrl = StreamController<bool>.broadcast();
  final StreamController<Duration> posCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> durCtrl =
      StreamController<Duration?>.broadcast();
  final StreamController<void> doneCtrl = StreamController<void>.broadcast();
  final List<String> playedUrls = <String>[];

  @override
  bool isPlaying = false;

  @override
  Stream<bool> get playingStream => playingCtrl.stream;

  @override
  Stream<Duration> get positionStream => posCtrl.stream;

  @override
  Stream<Duration?> get durationStream => durCtrl.stream;

  @override
  Stream<void> get completedStream => doneCtrl.stream;

  @override
  Future<void> setUrl(String url) async {
    playedUrls.add(url);
    durCtrl.add(const Duration(seconds: 25));
  }

  @override
  Future<void> play() async {
    isPlaying = true;
    playingCtrl.add(true);
  }

  @override
  Future<void> pause() async {
    isPlaying = false;
    playingCtrl.add(false);
  }

  @override
  Future<void> stop() async {
    isPlaying = false;
    playingCtrl.add(false);
  }

  @override
  Future<void> dispose() async {
    await playingCtrl.close();
    await posCtrl.close();
    await durCtrl.close();
    await doneCtrl.close();
  }
}

class _FakeAlarmPlatform implements GuardAlarmPlatform {
  final StreamController<GuardAlarmState> _stateCtrl =
      StreamController<GuardAlarmState>.broadcast();
  final StreamController<AlarmStopEvent> _stopCtrl =
      StreamController<AlarmStopEvent>.broadcast();
  final StreamController<CancelledNoticeEvent> _cancelCtrl =
      StreamController<CancelledNoticeEvent>.broadcast();

  @override
  Stream<GuardAlarmState> get onAlarmStateChanged => _stateCtrl.stream;
  @override
  Stream<AlarmStopEvent> get onAlarmStopped => _stopCtrl.stream;
  @override
  Stream<CancelledNoticeEvent> get onCancelledNotice => _cancelCtrl.stream;

  @override
  Future<void> setGuardLoggedIn(bool loggedIn) async {}
  @override
  Future<GuardAlarmState?> getActiveAlarmState() async => null;
  @override
  Future<CancelledNoticeEvent?> popPendingCancelledNotice() async => null;
  @override
  Future<void> triggerAlarmNow(GuardAlarmState state) async {}
  @override
  Future<void> silenceAlarm() async {}
  @override
  Future<void> stopAlarm({String? incidentId, String reason = 'stopped'}) async {}
  @override
  Future<GuardSetupCheckStatus> getSetupCheckStatus() async =>
      const GuardSetupCheckStatus(
        notificationsGranted: true,
        fullScreenIntentGranted: true,
        batteryOptimizationIgnored: true,
        alarmVolumePercent: 100,
        dndPolicyAccessGranted: true,
        interruptionFilter: 'all',
      );
  @override
  Future<bool> requestNotificationPermission() async => true;
  @override
  Future<void> openFullScreenIntentSettings() async {}
  @override
  Future<void> openBatteryOptimizationSettings() async {}
  @override
  Future<void> openAlarmVolumeSettings() async {}
  @override
  Future<void> openDndPolicySettings() async {}
  @override
  Future<void> dispose() async {
    await _stateCtrl.close();
    await _stopCtrl.close();
    await _cancelCtrl.close();
  }
}

Map<String, dynamic> _campusConfigJson({String? tileUrl, String attribution = ''}) {
  return {
    'campus_id': 'pw_lko_demo',
    'name': 'PW IOI Demo Campus',
    'center_lat': 26.7841,
    'center_lon': 80.9920,
    'radius_m': 1000.0,
    'min_radius_m': 0.0,
    'sanctuaries': [
      {
        'id': 'SANC_01',
        'name': 'Lulu Mall Haven',
        'type': 'commercial',
        'latitude': 26.7843,
        'longitude': 80.9915,
        'contact_phone': '',
        'is_active': true,
      },
    ],
    'map': {
      'tile_url': tileUrl,
      'attribution': attribution,
      'maxZoom': 19,
    },
  };
}

void main() {
  tearDown(() {
    ApiService.tokenProvider = null;
    ApiService.onUnauthorized = null;
  });

  testWidgets(
      'Login enforces guard-only role, renders active list + detail map/audio, and handles 401 back to Login',
      (tester) async {
    final store = _FakeStore();
    final messaging = _FakeMessaging();
    addTearDown(messaging.dispose);
    final player = _FakePlayer();

    String? configuredTileUrl =
        'https://tiles.example.org/styles/{z}/{x}/{y}.png';
    String configuredAttribution = '© TileProvider Example';
    var force401 = false;

    final incidentsJson = [
      {
        'incident_id': 'INC_LIVE',
        'user_id': 'STU_101',
        'user_name': 'Student One',
        'campus_id': 'pw_lko_demo',
        'latitude': 26.7841,
        'longitude': 80.9920,
        'location_status': 'live',
        'location_accuracy_m': 6.0,
        'battery_level': 72,
        'status': 'ACTIVE',
        'is_duress': false,
        'visual_otp_color': '#FFBF00',
        'visual_otp_code': 'AMBER FALCON',
        'nearest_haven': {
          'id': 'SANC_01',
          'name': 'Lulu Mall Haven',
          'distance_m': 110.0,
          'latitude': 26.7843,
          'longitude': 80.9915,
        },
        'created_at': '2026-12-20T11:30:00Z',
        'audio_evidence': [
          {
            'chunk_index': 1,
            'storage_path': 'INC_LIVE_chunk_1.m4a',
            'sha256_hash': 'abc',
            'hash_verified': true,
            'recorded_at': '2026-12-20T11:30:20Z',
          }
        ],
      },
      {
        'incident_id': 'INC_STALE',
        'user_id': 'STU_102',
        'latitude': 26.7829,
        'longitude': 80.9917,
        'location_status': 'stale',
        'location_age_seconds': 130,
        'battery_level': 40,
        'status': 'ACTIVE',
        'is_duress': true,
        'visual_otp_color': '#EF4444',
        'visual_otp_code': 'CRIMSON SHIELD',
        'nearest_haven': {
          'id': 'SANC_01',
          'name': 'Lulu Mall Haven',
          'distance_m': 180.0,
          'latitude': 26.7843,
          'longitude': 80.9915,
        },
        'created_at': '2026-12-20T11:28:00Z',
        'audio_evidence': [],
      },
      {
        'incident_id': 'INC_UNAVAIL',
        'user_id': 'STU_103',
        'latitude': null,
        'longitude': null,
        'location_status': 'unavailable',
        'battery_level': null,
        'status': 'ACTIVE',
        'is_duress': false,
        'visual_otp_color': '#38BDF8',
        'visual_otp_code': 'COBALT BEACON',
        'nearest_haven': null,
        'created_at': '2026-12-20T11:25:00Z',
        'audio_evidence': [],
      },
    ];

    final mockClient = MockClient((request) async {
      if (force401 && request.url.path != '/api/v1/auth/login') {
        return http.Response(jsonEncode({'detail': 'Token expired'}), 401);
      }
      if (request.url.path == '/api/v1/auth/login') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final uid = body['user_id'] as String;
        final role = uid == 'STU_101'
            ? 'student'
            : (uid == 'ADM_01' ? 'admin' : 'guard');
        return http.Response(
          jsonEncode({
            'access_token': 'guard_jwt_$uid',
            'role': role,
            'user_id': uid,
            'campus_id': role == 'admin' ? null : 'pw_lko_demo',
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
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode(
            _campusConfigJson(
              tileUrl: configuredTileUrl,
              attribution: configuredAttribution,
            ),
          ),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(jsonEncode(incidentsJson), 200);
      }
      if (request.url.path == '/api/v1/sos/INC_LIVE/audio') {
        return http.Response(
          jsonEncode([
            {
              'chunk_index': 1,
              'storage_path': 'INC_LIVE_chunk_1.m4a',
              'signed_url': 'https://signed.example/INC_LIVE_chunk_1.m4a',
              'expires_in': 600,
              'sha256_hash': 'abc',
              'hash_verified': true,
              'recorded_at': '2026-12-20T11:30:20Z',
            }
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
        localNotifier: _FakeNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        interval: const Duration(seconds: 5),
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
        mapTileProvider: _MemoryTileProvider(),
        audioPlayerFactory: () => player,
      ),
    );
    await tester.pumpAndSettle();

    // Reject student role on login UI
    await tester.enterText(
      find.byKey(const ValueKey('guard_login_user_id')),
      'STU_101',
    );
    await tester.enterText(
      find.byKey(const ValueKey('guard_login_password')),
      'secret',
    );
    await tester.tap(find.byKey(const ValueKey('guard_login_submit')));
    await tester.pumpAndSettle();
    expect(
      find.text('Student accounts cannot sign in to ASAP Guard.'),
      findsOneWidget,
    );

    // Reject admin role on login UI
    await tester.enterText(
      find.byKey(const ValueKey('guard_login_user_id')),
      'ADM_01',
    );
    await tester.tap(find.byKey(const ValueKey('guard_login_submit')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Campus Security Web Console'),
      findsOneWidget,
    );

    // Valid guard login succeeds -> renders active list with honest location states
    await tester.enterText(
      find.byKey(const ValueKey('guard_login_user_id')),
      'GRD_01',
    );
    await tester.tap(find.byKey(const ValueKey('guard_login_submit')));
    await tester.pumpAndSettle();

    expect(find.text('PW IOI Demo Campus • GRD_01'), findsOneWidget);
    expect(find.text('Live GPS'), findsOneWidget);
    expect(find.text('Stale GPS (2m old)'), findsOneWidget);
    expect(find.text('GPS unavailable'), findsOneWidget);
    expect(find.text('DURESS'), findsOneWidget);
    expect(find.text('TRIGGERED'), findsNWidgets(3));

    // Open INC_LIVE detail -> configured tile layer + attribution + live pin + audio playback
    await tester.tap(find.byKey(const ValueKey('incident_card_INC_LIVE')));
    await tester.pumpAndSettle();

    final tileLayerFinder = find.byType(TileLayer);
    expect(tileLayerFinder, findsOneWidget);
    final tileLayer = tester.widget<TileLayer>(tileLayerFinder);
    expect(
      tileLayer.urlTemplate,
      'https://tiles.example.org/styles/{z}/{x}/{y}.png',
    );
    expect(tileLayer.urlTemplate, isNot(contains('openstreetmap.org')));
    expect(find.text('© TileProvider Example'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('sos_marker_live_INC_LIVE')),
      findsOneWidget,
    );

    final detailScrollable = find.descendant(
      of: find.byKey(const ValueKey('guard_detail_listview')),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('audio_play_button_1')),
      200,
      scrollable: detailScrollable,
    );
    await tester.ensureVisible(
      find.byKey(const ValueKey('audio_play_button_1')),
    );
    await tester.pumpAndSettle();
    expect(find.text('SHA-256 Verified'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('audio_play_button_1')));
    await tester.pumpAndSettle();
    expect(
      player.playedUrls,
      ['https://signed.example/INC_LIVE_chunk_1.m4a'],
    );

    // Return to list and verify Stale & Unavailable maps (and unconfigured tile fallback)
    await tester.pageBack();
    await tester.pumpAndSettle();

    configuredTileUrl = null;
    await controller.refreshCampusConfig();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('incident_card_INC_STALE')));
    await tester.pumpAndSettle();
    expect(find.byType(TileLayer), findsNothing);
    expect(find.text('Map tiles not configured'), findsOneWidget);
    expect(find.byKey(const ValueKey('guard_map_gps_stale_banner')), findsOneWidget);
    expect(find.byType(CircleLayer), findsOneWidget);
    expect(find.byKey(const ValueKey('sos_marker_live_INC_STALE')), findsNothing);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('incident_card_INC_UNAVAIL')),
      200,
    );
    await tester.tap(find.byKey(const ValueKey('incident_card_INC_UNAVAIL')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('guard_map_gps_unavailable_banner')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('sos_marker_live_INC_UNAVAIL')), findsNothing);
    expect(find.byType(CircleLayer), findsNothing);
    expect(find.byKey(const ValueKey('haven_marker_SANC_01')), findsOneWidget);

    // 401 on poll immediately stops poller & pops back to GuardLoginScreen
    force401 = true;
    await tester.runAsync(() => controller.refreshIncidentsNow());
    await tester.pumpAndSettle();

    expect(controller.isAuthenticated, isFalse);
    expect(controller.sessionNotice, contains('expired'));
    expect(find.byKey(const ValueKey('guard_login_submit')), findsOneWidget);
    expect(controller.poller.isRunning, isFalse);
    expect(controller.fcmService.isRunning, isFalse);
  });

  testWidgets('Foreground push and immediate poll render exactly one deduplicated non-coordinate banner',
      (tester) async {
    final store = _FakeStore()
      ..values.addAll({
        'asap_guard_access_token': 'guard_jwt',
        'asap_guard_user_id': 'GRD_01',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final messaging = _FakeMessaging();
    addTearDown(messaging.dispose);

    List<Map<String, dynamic>> serverIncidents = [];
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
        return http.Response(jsonEncode(_campusConfigJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(jsonEncode(serverIncidents), 200);
      }
      return http.Response('[]', 200);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        interval: const Duration(seconds: 5),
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
        mapTileProvider: _MemoryTileProvider(),
      ),
    );
    await tester.pumpAndSettle();

    serverIncidents = [
      {
        'incident_id': 'INC_DEDUP_9',
        'user_id': 'STU_101',
        'latitude': 26.784113,
        'longitude': 80.992029,
        'location_status': 'live',
        'status': 'ACTIVE',
        'is_duress': false,
        'visual_otp_color': '#FFBF00',
        'visual_otp_code': 'AMBER FALCON',
        'nearest_haven': {
          'id': 'SANC_01',
          'name': 'Lulu Mall Haven',
          'distance_m': 80.0,
          'latitude': 26.7843,
          'longitude': 80.9915,
        },
        'created_at': '2026-12-20T11:40:00Z',
        'audio_evidence': [],
      }
    ];

    messaging.fgCtrl.add({
      'type': 'ASAP_SOS',
      'incident_id': 'INC_DEDUP_9',
      'student_id': 'STU_101',
      'nearest_haven_name': 'Lulu Mall Haven',
      'latitude': '26.784113',
      'longitude': '80.992029',
      'location_status': 'live',
    });
    await tester.pumpAndSettle();

    // Full-screen alarm opens without raw coordinates
    expect(
      find.byKey(const ValueKey('guard_alarm_screen_INC_DEDUP_9')),
      findsOneWidget,
    );
    expect(find.textContaining('26.784113'), findsNothing);
    expect(find.textContaining('80.992029'), findsNothing);

    // Tap SILENCE SOUND ONLY -> sound stops while incident stays unacknowledged & banner appears once
    await tester.tap(find.byKey(const ValueKey('guard_alarm_silence_button')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('guard_unacknowledged_alarm_bar_INC_DEDUP_9')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('guard_urgent_banner_INC_DEDUP_9')),
      findsOneWidget,
    );
    expect(find.text('SOS Alert: STU_101'), findsOneWidget);
    expect(
      find.text('Nearest Safe Haven: Lulu Mall Haven • Live GPS'),
      findsOneWidget,
    );
    expect(find.textContaining('26.784113'), findsNothing);
    expect(find.textContaining('80.992029'), findsNothing);

    // Dismiss banner and re-poll -> must NOT reappear
    await tester.tap(find.byTooltip('Dismiss alert banner'));
    await tester.pumpAndSettle();
    await controller.refreshIncidentsNow();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('guard_urgent_banner_INC_DEDUP_9')),
      findsNothing,
    );

    // Explicit unused class reference check for detail screen test import lint cleanly
    expect(GuardIncidentDetailScreen, isNotNull);
  });

  testWidgets('Incident card matches alert banner when location_status is unavailable despite nearest_haven',
      (tester) async {
    final incWithStaleHaven = ActiveIncident.fromJson({
      'incident_id': 'INC_CARD_UNAVAIL',
      'user_id': 'STU_109',
      'user_name': 'Student 109',
      'latitude': null,
      'longitude': null,
      'location_status': 'unavailable',
      'status': 'ACTIVE',
      'is_duress': false,
      'visual_otp_color': '#FFBF00',
      'visual_otp_code': 'AMBER FALCON',
      'nearest_haven': {
        'id': 'SANC_01',
        'name': 'Lulu Mall',
        'distance_m': 95.0,
        'latitude': 26.7843,
        'longitude': 80.9915,
      },
      'created_at': '2026-12-20T10:19:04Z',
      'audio_evidence': [],
    });

    final banner = GuardAlertBanner.fromIncident(incWithStaleHaven);
    expect(banner.body, 'Nearest Safe Haven: Unavailable • GPS unavailable');

    final store = _FakeStore()
      ..values.addAll({
        'asap_guard_access_token': 'guard_jwt',
        'asap_guard_user_id': 'GRD_01',
        'asap_guard_role': 'guard',
        'asap_guard_campus_id': 'pw_lko_demo',
        'asap_guard_api_base_url': 'https://guard.example.com',
      });
    final messaging = _FakeMessaging();
    addTearDown(messaging.dispose);
    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/users/fcm-token') {
        return http.Response(
          jsonEncode({'status': 'registered', 'campus_reg_id': 'GRD_01', 'role': 'guard'}),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode(_campusConfigJson()), 200);
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(
          jsonEncode([
            {
              'incident_id': 'INC_CARD_UNAVAIL',
              'user_id': 'STU_109',
              'user_name': 'Student 109',
              'latitude': null,
              'longitude': null,
              'location_status': 'unavailable',
              'status': 'ACTIVE',
              'is_duress': false,
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
              'nearest_haven': {
                'id': 'SANC_01',
                'name': 'Lulu Mall',
                'distance_m': 95.0,
                'latitude': 26.7843,
                'longitude': 80.9915,
              },
              'created_at': '2026-12-20T10:19:04Z',
              'audio_evidence': [],
            }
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
        localNotifier: _FakeNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(httpClient: mockClient, observeLifecycle: false),
      alarmPlatform: _FakeAlarmPlatform(),
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(
      AsapGuardApp(controller: controller, mapTileProvider: _MemoryTileProvider()),
    );
    await tester.pumpAndSettle();

    expect(find.text('GPS unavailable'), findsOneWidget);
    expect(find.text('Nearest Safe Haven: Unavailable (no GPS)'), findsOneWidget);
    expect(find.textContaining('Lulu Mall'), findsNothing);
  });
}
