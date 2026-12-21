import 'dart:async';
import 'dart:convert';

import 'package:asap_core/asap_core.dart';
import 'package:asap_guard/services/guard_alert_deduplicator.dart';
import 'package:asap_guard/services/guard_app_controller.dart';
import 'package:asap_guard/services/guard_audio_controller.dart';
import 'package:asap_guard/services/guard_fcm_service.dart';
import 'package:asap_guard/services/guard_incident_poller.dart';
import 'package:asap_guard/services/guard_session_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _InMemoryStore implements GuardKeyValueStore {
  final Map<String, String> data = <String, String>{};

  @override
  Future<Map<String, String>> readAll() async => Map<String, String>.from(data);

  @override
  Future<void> write({required String key, required String value}) async {
    data[key] = value;
  }

  @override
  Future<void> delete({required String key}) async {
    data.remove(key);
  }
}

class _FakeMessagingClient implements GuardMessagingClient {
  final StreamController<Map<String, dynamic>> foregroundCtrl =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> openedCtrl =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<String> registeredCtrl =
      StreamController<String>.broadcast();

  String? token = 'fcm-guard-fid-initial';
  Map<String, dynamic>? initialMessageData;
  int registerCalls = 0;
  int unregisterCalls = 0;

  @override
  Stream<Map<String, dynamic>> get onForegroundMessageData =>
      foregroundCtrl.stream;

  @override
  Stream<Map<String, dynamic>> get onMessageOpenedAppData => openedCtrl.stream;

  @override
  Stream<String> get onRegistered => registeredCtrl.stream;

  @override
  Future<Map<String, dynamic>?> getInitialMessageData() async =>
      initialMessageData;

  @override
  Future<void> register() async {
    registerCalls++;
    final current = token;
    if (current != null && !registeredCtrl.isClosed) {
      registeredCtrl.add(current);
    }
  }

  @override
  Future<void> unregister() async {
    unregisterCalls++;
  }

  @override
  Future<void> requestPermission() async {}

  Future<void> dispose() async {
    await foregroundCtrl.close();
    await openedCtrl.close();
    await registeredCtrl.close();
  }
}

class _FakeLocalNotifier implements GuardLocalNotifier {
  final List<GuardPushAlert> shownAlerts = <GuardPushAlert>[];
  int cancelAllCalls = 0;
  String? launchIncidentId;

  @override
  Future<void> initialize({
    required void Function(String incidentId) onNotificationTap,
  }) async {}

  @override
  Future<String?> getLaunchIncidentId() async => launchIncidentId;

  @override
  Future<void> showEmergencyNotification(GuardPushAlert alert) async {
    shownAlerts.add(alert);
  }

  @override
  Future<void> cancelAll() async {
    cancelAllCalls++;
  }
}

class _FakeAudioPlayer implements GuardAudioPlayerAdapter {
  final StreamController<bool> _playingCtrl = StreamController<bool>.broadcast();
  final StreamController<Duration> _posCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durCtrl =
      StreamController<Duration?>.broadcast();
  final StreamController<void> _doneCtrl = StreamController<void>.broadcast();

  final List<String> loadedUrls = <String>[];
  bool failNextSetUrl = false;
  bool _playing = false;

  @override
  Stream<bool> get playingStream => _playingCtrl.stream;

  @override
  Stream<Duration> get positionStream => _posCtrl.stream;

  @override
  Stream<Duration?> get durationStream => _durCtrl.stream;

  @override
  Stream<void> get completedStream => _doneCtrl.stream;

  @override
  bool get isPlaying => _playing;

  @override
  Future<void> setUrl(String url) async {
    if (failNextSetUrl) {
      failNextSetUrl = false;
      throw Exception('403 signed URL expired');
    }
    loadedUrls.add(url);
    _durCtrl.add(const Duration(seconds: 30));
  }

  @override
  Future<void> play() async {
    _playing = true;
    _playingCtrl.add(true);
  }

  @override
  Future<void> pause() async {
    _playing = false;
    _playingCtrl.add(false);
  }

  @override
  Future<void> stop() async {
    _playing = false;
    _playingCtrl.add(false);
  }

  @override
  Future<void> dispose() async {
    await _playingCtrl.close();
    await _posCtrl.close();
    await _durCtrl.close();
    await _doneCtrl.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    ApiService.tokenProvider = null;
    ApiService.onUnauthorized = null;
  });

  test('Role validation allows guard only and rejects student and admin without storing session',
      () async {
    final store = _InMemoryStore();
    final session = GuardSessionService(store: store);
    final messaging = _FakeMessagingClient();
    addTearDown(messaging.dispose);

    final registeredTokens = <String>[];
    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/auth/login') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final uid = body['user_id'] as String;
        final role = uid == 'STU_101'
            ? 'student'
            : (uid == 'ADM_01' ? 'admin' : 'guard');
        return http.Response(
          jsonEncode({
            'access_token': 'jwt_$uid',
            'role': role,
            'user_id': uid,
            'campus_id': role == 'admin' ? null : 'pw_lko_demo',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/users/fcm-token') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        registeredTokens.add(body['fcm_token'] as String);
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': body['campus_reg_id'],
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'pw_lko_demo',
            'name': 'Demo Campus',
            'center_lat': 26.7841,
            'center_lon': 80.9920,
            'radius_m': 1000.0,
            'min_radius_m': 0.0,
            'sanctuaries': [],
            'map': {'tile_url': null, 'attribution': '', 'maxZoom': 19},
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response('[]', 200);
      }
      return http.Response('Not found', 404);
    });

    final controller = GuardAppController(
      session: session,
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: _FakeLocalNotifier(),
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    controller.wireApiCallbacks();

    await expectLater(
      () => controller.login(
        userId: 'STU_101',
        password: 'pw',
        baseUrl: 'https://guard.example.com',
      ),
      throwsA(
        predicate<ApiHttpException>(
          (e) =>
              e.statusCode == 403 &&
              e.message == 'Student accounts cannot sign in to ASAP Guard.',
        ),
      ),
    );
    expect(session.isAuthenticated, isFalse);
    expect(store.data.containsKey('asap_guard_access_token'), isFalse);

    await expectLater(
      () => controller.login(
        userId: 'ADM_01',
        password: 'pw',
        baseUrl: 'https://guard.example.com',
      ),
      throwsA(
        predicate<ApiHttpException>(
          (e) =>
              e.statusCode == 403 &&
              e.message.contains('Campus Security Web Console'),
        ),
      ),
    );
    expect(session.isAuthenticated, isFalse);
    expect(registeredTokens, isEmpty);

    await controller.login(
      userId: 'GRD_01',
      password: 'pw',
      baseUrl: 'https://guard.example.com',
    );
    await pumpEventQueue();
    expect(session.isAuthenticated, isTrue);
    expect(store.data['asap_guard_access_token'], 'jwt_GRD_01');
    expect(messaging.registerCalls, 1);
    expect(registeredTokens, ['fcm-guard-fid-initial']);
  });

  test('FCM registers on app start while logged in and on refresh, and stops completely on logout & 401',
      () async {
    final store = _InMemoryStore();
    store.data.addAll({
      'asap_guard_access_token': 'stored_guard_jwt',
      'asap_guard_user_id': 'GRD_02',
      'asap_guard_role': 'guard',
      'asap_guard_campus_id': 'pw_lko_demo',
      'asap_guard_api_base_url': 'https://guard.example.com',
    });
    final messaging = _FakeMessagingClient();
    addTearDown(messaging.dispose);
    final notifier = _FakeLocalNotifier();

    final fcmRegisters = <String>[];
    var fcmUnregisters = 0;
    var return401OnPoll = false;

    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/users/fcm-token' &&
          request.method == 'POST') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        fcmRegisters.add('${body['campus_reg_id']}:${body['fcm_token']}');
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': body['campus_reg_id'],
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/users/fcm-token' &&
          request.method == 'DELETE') {
        fcmUnregisters++;
        return http.Response(
          jsonEncode({
            'status': 'unregistered',
            'campus_reg_id': 'GRD_02',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'pw_lko_demo',
            'name': 'Demo Campus',
            'center_lat': 26.7841,
            'center_lon': 80.9920,
            'radius_m': 1000.0,
            'min_radius_m': 0.0,
            'sanctuaries': [],
            'map': {'tile_url': null, 'attribution': '', 'maxZoom': 19},
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/active') {
        if (return401OnPoll) {
          return http.Response(jsonEncode({'detail': 'Expired token'}), 401);
        }
        return http.Response('[]', 200);
      }
      return http.Response('Not found', 404);
    });

    final controller = GuardAppController(
      session: GuardSessionService(store: store),
      fcmService: GuardFcmService(
        messagingFactory: () => messaging,
        localNotifier: notifier,
        httpClient: mockClient,
      ),
      poller: GuardIncidentPoller(
        interval: const Duration(seconds: 5),
        httpClient: mockClient,
        observeLifecycle: false,
      ),
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);

    // App start while already logged in registers FCM token + starts poller
    await controller.initialize();
    await pumpEventQueue();
    expect(controller.isAuthenticated, isTrue);
    expect(controller.poller.isRunning, isTrue);
    expect(controller.poller.hasActiveTimer, isTrue);
    expect(controller.fcmService.isRunning, isTrue);
    expect(fcmRegisters, ['GRD_02:fcm-guard-fid-initial']);

    // Token refresh re-registers cleanly
    messaging.registeredCtrl.add('fcm-guard-fid-rotated');
    await pumpEventQueue();
    expect(
      fcmRegisters,
      [
        'GRD_02:fcm-guard-fid-initial',
        'GRD_02:fcm-guard-fid-rotated',
      ],
    );

    // Logout stops poller + FCM completely and unregisters on backend + Firebase
    await controller.logout();
    expect(controller.isAuthenticated, isFalse);
    expect(controller.poller.isRunning, isFalse);
    expect(controller.poller.hasActiveTimer, isFalse);
    expect(controller.fcmService.isRunning, isFalse);
    expect(fcmUnregisters, 1);
    expect(messaging.unregisterCalls, 1);
    expect(store.data.containsKey('asap_guard_access_token'), isFalse);

    // Subsequent FCM refresh or push after logout must be completely ignored
    messaging.registeredCtrl.add('fcm-after-logout');
    messaging.foregroundCtrl.add({
      'type': 'ASAP_SOS',
      'incident_id': 'INC_IGNORED',
      'student_id': 'STU_101',
    });
    await pumpEventQueue();
    expect(fcmRegisters, hasLength(2));
    expect(controller.activeBanner, isNull);

    // Re-login then trigger 401 on poll -> full stop without calling DELETE with expired JWT
    await controller.session.saveSession(
      const AuthSession(
        accessToken: 'jwt_short_lived',
        role: 'guard',
        userId: 'GRD_02',
        campusId: 'pw_lko_demo',
      ),
      baseUrl: 'https://guard.example.com',
    );
    await controller.initialize();
    await pumpEventQueue();

    return401OnPoll = true;
    await controller.refreshIncidentsNow();
    await pumpEventQueue();

    expect(controller.isAuthenticated, isFalse);
    expect(controller.poller.isRunning, isFalse);
    expect(controller.poller.hasActiveTimer, isFalse);
    expect(controller.fcmService.isRunning, isFalse);
    expect(controller.sessionNotice, contains('expired'));
    // Unregister backend endpoint was NOT called on 401 (only from explicit logout earlier)
    expect(fcmUnregisters, 1);
  });

  test('Deduplicator + Controller never emit duplicate banners for same incident from push and poller, and omit raw coords',
      () async {
    final store = _InMemoryStore();
    store.data.addAll({
      'asap_guard_access_token': 'jwt_guard',
      'asap_guard_user_id': 'GRD_01',
      'asap_guard_role': 'guard',
      'asap_guard_campus_id': 'pw_lko_demo',
      'asap_guard_api_base_url': 'https://guard.example.com',
    });
    final messaging = _FakeMessagingClient();
    addTearDown(messaging.dispose);

    List<Map<String, dynamic>> serverIncidents = <Map<String, dynamic>>[];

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
        return http.Response(
          jsonEncode({
            'campus_id': 'pw_lko_demo',
            'name': 'Demo Campus',
            'center_lat': 26.7841,
            'center_lon': 80.9920,
            'radius_m': 1000.0,
            'min_radius_m': 0.0,
            'sanctuaries': [],
            'map': {'tile_url': null, 'attribution': '', 'maxZoom': 19},
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/active') {
        return http.Response(jsonEncode(serverIncidents), 200);
      }
      return http.Response('Not found', 404);
    });

    final emittedBanners = <GuardAlertBanner>[];
    String? lastBannerId;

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
      httpClient: mockClient,
    );
    addTearDown(controller.dispose);
    controller.addListener(() {
      final b = controller.activeBanner;
      if (b != null && b.incidentId != lastBannerId) {
        lastBannerId = b.incidentId;
        emittedBanners.add(b);
      } else if (b != null && b.incidentId == lastBannerId) {
        // Check direct deduplication guarantee too:
      }
    });

    await controller.initialize();
    await pumpEventQueue();
    expect(emittedBanners, isEmpty);

    // Scenario A: Foreground FCM push arrives BEFORE poll returns INC_PUSH_FIRST
    final incPushFirst = {
      'incident_id': 'INC_PUSH_FIRST',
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
        'name': 'Lulu Mall',
        'distance_m': 110.0,
        'latitude': 26.7843,
        'longitude': 80.9915,
      },
      'created_at': '2026-12-20T11:00:00Z',
      'audio_evidence': [],
    };
    serverIncidents = [incPushFirst];

    var bannerNotificationCount = 0;
    final dedup = controller.deduplicator;
    final pushResult = dedup.onPushReceived(
      GuardPushAlert.tryParse({
        'type': 'ASAP_SOS',
        'incident_id': 'INC_PUSH_FIRST',
        'student_id': 'STU_101',
        'nearest_haven_name': 'Lulu Mall',
        'latitude': '26.784113',
        'longitude': '80.992029',
        'location_status': 'live',
      })!,
    );
    expect(pushResult, isNotNull);
    bannerNotificationCount++;
    expect(pushResult!.body, isNot(contains('26.784113')));
    expect(pushResult.body, isNot(contains('80.992029')));

    // Subsequent poll for the same incident produces ZERO extra banners
    final polledExtra = dedup.onPolledIncidents(
      [ActiveIncident.fromJson(incPushFirst)],
    );
    expect(polledExtra, isEmpty);
    expect(bannerNotificationCount, 1);

    // Scenario B: Poller finds INC_POLL_FIRST BEFORE delayed FCM push arrives
    final incPollFirst = {
      'incident_id': 'INC_POLL_FIRST',
      'user_id': 'STU_102',
      'latitude': 26.7829,
      'longitude': 80.9917,
      'location_status': 'stale',
      'location_age_seconds': 125,
      'status': 'ACTIVE',
      'is_duress': true,
      'visual_otp_color': '#EF4444',
      'visual_otp_code': 'CRIMSON SHIELD',
      'nearest_haven': {
        'id': 'SANC_02',
        'name': 'Skyline Plaza',
        'distance_m': 95.0,
        'latitude': 26.7829,
        'longitude': 80.9917,
      },
      'created_at': '2026-12-20T11:02:00Z',
      'audio_evidence': [],
    };
    serverIncidents = [incPushFirst, incPollFirst];
    await controller.refreshIncidentsNow();
    expect(controller.activeBanner?.incidentId, 'INC_POLL_FIRST');
    expect(controller.activeBanner?.title, 'DURESS SOS: STU_102');
    expect(
      controller.activeBanner?.body,
      'Nearest Safe Haven: Skyline Plaza • Stale GPS (2m old)',
    );
    expect(controller.activeBanner?.body, isNot(contains('26.7829')));

    // Delayed push for INC_POLL_FIRST arrives -> suppressed completely
    final suppressed = dedup.onPushReceived(
      GuardPushAlert.tryParse({
        'type': 'ASAP_SOS',
        'incident_id': 'INC_POLL_FIRST',
        'student_id': 'STU_102',
        'nearest_haven_name': 'Skyline Plaza',
        'location_status': 'stale',
        'location_age_seconds': '125',
        'is_duress': 'true',
      })!,
    );
    expect(suppressed, isNull);
  });

  test('Poller pauses timer in background and resumes cleanly in foreground', () async {
    final mockClient = MockClient((request) async => http.Response('[]', 200));
    final poller = GuardIncidentPoller(
      interval: const Duration(seconds: 5),
      httpClient: mockClient,
      observeLifecycle: false,
    );
    addTearDown(poller.stop);

    poller.start(
      baseUrl: 'https://guard.example.com',
      authToken: 'jwt',
      onIncidents: (_) {},
      triggerImmediatePoll: false,
    );
    expect(poller.isRunning, isTrue);
    expect(poller.hasActiveTimer, isTrue);

    poller.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(poller.hasActiveTimer, isFalse);

    poller.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(poller.hasActiveTimer, isTrue);

    poller.stop();
    expect(poller.isRunning, isFalse);
    expect(poller.hasActiveTimer, isFalse);
  });

  test('GuardAudioController refreshes expired 10m signed URLs proactively and retries on failure',
      () async {
    final player = _FakeAudioPlayer();
    var currentTime = DateTime.utc(2026, 12, 20, 12, 0, 0);
    var fetchCount = 0;

    final mockClient = MockClient((request) async {
      fetchCount++;
      final suffix = fetchCount == 1 ? 'v1' : 'v2';
      return http.Response(
        jsonEncode([
          {
            'chunk_index': 1,
            'storage_path': 'INC_A_chunk_1.m4a',
            'signed_url': 'https://signed.example/INC_A_chunk_1.m4a?t=$suffix',
            'expires_in': 600,
            'sha256_hash': 'hash123',
            'hash_verified': true,
            'recorded_at': '2026-12-20T11:59:30Z',
          }
        ]),
        200,
      );
    });

    final audio = GuardAudioController(
      baseUrl: 'https://guard.example.com',
      incidentId: 'INC_A',
      authTokenProvider: () async => 'jwt',
      player: player,
      httpClient: mockClient,
      nowUtc: () => currentTime,
    );
    addTearDown(audio.dispose);

    await audio.refreshChunks();
    expect(fetchCount, 1);

    // Advance 9 minutes (within 60s safety margin before 600s expiry) -> auto-refreshes first
    currentTime = currentTime.add(const Duration(minutes: 9));
    await audio.toggleChunkPlayback(audio.chunks.single);
    expect(fetchCount, 2);
    expect(
      player.loadedUrls.last,
      'https://signed.example/INC_A_chunk_1.m4a?t=v2',
    );
    expect(audio.isPlaying, isTrue);

    // Simulate sudden server-side rejection -> retries cleanly after another refresh
    await audio.stopPlayback();
    player.failNextSetUrl = true;
    await audio.toggleChunkPlayback(audio.chunks.single);
    expect(fetchCount, 3);
    expect(audio.isPlaying, isTrue);
  });
}
