import 'dart:convert';
import 'dart:io';

import 'package:asap_core/asap_core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_app/main.dart';
import 'package:mobile_app/services/audio_evidence_service.dart';
import 'package:mobile_app/services/auth_session_service.dart';
import 'package:mobile_app/services/device_status_service.dart';
import 'package:mobile_app/services/emergency_platform_service.dart';
import 'package:mobile_app/services/offline_queue_service.dart';
import 'package:record/record.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeAudioRecorderClient implements AudioRecorderClient {
  final bool permissionGranted;
  final bool throwOnPermission;
  final bool throwOnStart;
  final bool throwOnDispose;
  bool isCurrentlyRecording = false;
  String? currentPath;
  bool disposed = false;

  _FakeAudioRecorderClient({
    this.permissionGranted = false,
    this.throwOnPermission = false,
    this.throwOnStart = false,
    this.throwOnDispose = false,
  });

  @override
  Future<bool> hasPermission() async {
    if (throwOnPermission) {
      throw PlatformException(code: 'mic_error', message: 'Mic hardware busy');
    }
    return permissionGranted;
  }

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    if (throwOnStart) {
      throw PlatformException(code: 'start_error', message: 'Encoder failed');
    }
    currentPath = path;
    isCurrentlyRecording = true;
  }

  @override
  Future<bool> isRecording() async => isCurrentlyRecording;

  @override
  Future<String?> stop() async {
    isCurrentlyRecording = false;
    return currentPath;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    isCurrentlyRecording = false;
    if (throwOnDispose) {
      throw PlatformException(code: 'dispose_error', message: 'Native cleanup failed');
    }
  }
}

/// Pure in-memory [OfflineQueueService] stub for `testWidgets` (`FakeAsync`),
/// avoiding disk I/O / native SQLite locks while exercising the full widget flow.
/// Disk SQLite & v1->v2 migrations are tested directly with real SQLite in `test(...)`.
class _InMemoryOfflineQueueService extends OfflineQueueService {
  List<CachedSanctuary> _sanctuaries = [];
  final List<Map<String, dynamic>> _pendingSos = [];
  final List<Map<String, dynamic>> _pendingAudio = [];

  _InMemoryOfflineQueueService() : super(dbPathOverride: 'in_memory_test');

  @override
  Future<void> init() async {
    _emitStatus();
  }

  @override
  Future<void> startConnectivityMonitor({
    required String Function() getBaseUrl,
    required String? Function() getCurrentUserId,
    required bool Function() hasActiveToken,
    void Function(String localId, SosTriggerResult result)? onSosSynced,
  }) async {
    _emitStatus();
  }

  @override
  Future<void> cacheSanctuaries(List<CachedSanctuary> sanctuaries) async {
    _sanctuaries = List<CachedSanctuary>.from(sanctuaries);
  }

  @override
  Future<List<CachedSanctuary>> getCachedSanctuaries() async {
    return _sanctuaries.where((s) => s.isActive).toList();
  }

  @override
  Future<void> enqueuePendingSos({
    required String localId,
    String? userId,
    required double latitude,
    required double longitude,
    int? batteryLevel,
    bool isDuress = false,
    required String createdAt,
  }) async {
    final normalizedUser =
        (userId != null && userId.trim().isNotEmpty) ? userId.trim() : null;
    _pendingSos.removeWhere((row) => row['local_id'] == localId);
    _pendingSos.add({
      'local_id': localId,
      'user_id': normalizedUser,
      'latitude': latitude,
      'longitude': longitude,
      'battery_level': batteryLevel,
      'is_duress': isDuress ? 1 : 0,
      'created_at': createdAt,
      'server_incident_id': null,
    });
    _emitStatus();
  }

  @override
  Future<void> markPendingSosDuress(String localId) async {
    for (final row in _pendingSos) {
      if (row['local_id'] == localId) {
        row['is_duress'] = 1;
      }
    }
  }

  @override
  Future<void> discardPendingSosIfEmpty(String localId) async {
    final hasAudio = _pendingAudio.any((row) => row['local_sos_id'] == localId);
    if (!hasAudio) {
      _pendingSos.removeWhere((row) => row['local_id'] == localId);
      _emitStatus();
    }
  }

  @override
  Future<void> enqueuePendingAudio({
    String? localSosId,
    String? incidentId,
    String? userId,
    required String filePath,
    required int chunkIndex,
    required String sha256Hash,
    required String recordedAt,
  }) async {
    _pendingAudio.add({
      'id': _pendingAudio.length + 1,
      'local_sos_id': localSosId,
      'incident_id': incidentId,
      'user_id': userId,
      'file_path': filePath,
      'chunk_index': chunkIndex,
      'sha256_hash': sha256Hash,
      'recorded_at': recordedAt,
    });
    _emitStatus();
  }

  @override
  Future<int> flushPending({
    required String baseUrl,
    String? currentUserId,
    bool hasActiveToken = true,
    http.Client? client,
    void Function(String localId, SosTriggerResult result)? onSosSynced,
  }) async {
    final normalizedUser = currentUserId?.trim() ?? '';
    if (normalizedUser.isEmpty || !hasActiveToken) return 0;
    return 0;
  }

  @override
  Future<List<Map<String, dynamic>>> debugDumpPendingSos() async =>
      List<Map<String, dynamic>>.from(_pendingSos);

  @override
  Future<List<Map<String, dynamic>>> debugDumpPendingAudio() async =>
      List<Map<String, dynamic>>.from(_pendingAudio);

  @override
  Future<void> close() async {}

  void _emitStatus() {
    statusNotifier.value = OfflineQueueStatus(
      pendingSosCount: _pendingSos.length,
      pendingAudioCount: _pendingAudio.length,
    );
  }
}

Position _fixturePosition([double lat = 10.0, double lon = 10.0]) {
  return Position(
    longitude: lon,
    latitude: lat,
    timestamp: DateTime.utc(2026, 11, 26),
    accuracy: 1.0,
    altitude: 0.0,
    altitudeAccuracy: 0.0,
    heading: 0.0,
    headingAccuracy: 0.0,
    speed: 0.0,
    speedAccuracy: 0.0,
  );
}

Future<AuthSessionService> _seedSignedInSession({
  String userId = 'STU_101',
  String token = 'tok_stu_101',
  String campusId = 'test_campus',
  String campusName = 'Test Safety Campus',
  String baseUrl = 'http://localhost:8000',
}) async {
  FlutterSecureStorage.setMockInitialValues({
    'asap_access_token': token,
    'asap_user_id': userId,
    'asap_role': 'student',
    'asap_campus_id': campusId,
    'asap_campus_name': campusName,
    'asap_last_known_user_id': userId,
    'asap_api_base_url': baseUrl,
  });
  final session = AuthSessionService();
  await session.load();
  return session;
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.asap.mobile_app/emergency'),
      (MethodCall call) async => null,
    );
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('ASAP home screen enters 5s countdown and can slide to cancel', (
    WidgetTester tester,
  ) async {
    final session = await _seedSignedInSession();
    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    await tester.pumpWidget(
      AsapApp(
        authSession: session,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
      ),
    );
    await tester.pumpAndSettle();

    // Idle state visible for signed-in student + unobtrusive campus pill
    expect(find.text('STU_101 — Student'), findsOneWidget);
    expect(find.text('Test Safety Campus'), findsOneWidget);
    expect(find.text('Test Connection'), findsOneWidget);
    expect(find.text('TRIGGER SOS'), findsOneWidget);
    expect(find.text('Guard / Haven Mode'), findsNothing);

    // Tap TRIGGER SOS -> enters 5s countdown state
    await tester.tap(find.text('TRIGGER SOS'));
    await tester.pump();

    expect(find.text('DISPATCHING SOS IN'), findsOneWidget);
    expect(find.text('5'), findsOneWidget);
    expect(find.text('SLIDE RIGHT TO CANCEL SOS >>>'), findsOneWidget);

    // Advance 1 second -> countdown ticks to 4
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('4'), findsOneWidget);

    // Slide right on Slider -> cancels countdown cleanly back to Idle
    final sliderFinder = find.byType(Slider);
    expect(sliderFinder, findsOneWidget);
    await tester.drag(sliderFinder, const Offset(400, 0));
    await tester.pumpAndSettle();

    expect(find.text('TRIGGER SOS'), findsOneWidget);
    expect(
      find.text('SOS cancelled safely before alert was sent.'),
      findsOneWidget,
    );
  });

  test('AudioEvidenceState formats cleanly', () {
    const state = AudioEvidenceState(
      isRecording: true,
      currentChunkIndex: 1,
      elapsedSeconds: 14,
      verifiedCount: 0,
    );
    expect(
      state.statusSummary,
      'Recording Clip #1 (14s / 30s) • Verified: 0',
    );

    const offlineState = AudioEvidenceState(
      isRecording: true,
      currentChunkIndex: 2,
      elapsedSeconds: 5,
      verifiedCount: 1,
      queuedOfflineCount: 2,
    );
    expect(
      offlineState.statusSummary,
      'Recording Clip #2 (5s / 30s) • Verified: 1 • Queued Offline: 2',
    );

    final digest = sha256.convert(utf8.encode('asap-audio-test')).toString();
    expect(digest.length, 64);
  });

  testWidgets('FullScreenVisualOtpScreen displays high-contrast code and closes',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: FullScreenVisualOtpScreen(
          incidentId: 'INC_99',
          otpColor: Color(0xFFFFBF00),
          otpCode: 'AMBER FALCON',
        ),
      ),
    );

    expect(find.text('INC_99'), findsOneWidget);
    expect(find.text('HOLD UP TO GUARD AT 10 METERS'), findsOneWidget);
    expect(find.text('AMBER FALCON'), findsOneWidget);
    expect(find.text('Close Full-Screen Beacon'), findsOneWidget);
  });

  test('IncomingGuardAlert maps payload cleanly', () {
    final alert = IncomingGuardAlert.fromMap({
      'incident_id': 'INC_77',
      'student_id': 'STU_101',
      'haven_name': '24/7 Library Desk',
      'distance_m': '116.4',
      'visual_otp_color': '#FFBF00',
      'visual_otp_code': 'AMBER FALCON',
    });

    expect(alert.incidentId, 'INC_77');
    expect(alert.visualOtpCode, 'AMBER FALCON');
    expect(alert.toMap()['haven_name'], '24/7 Library Desk');
  });

  testWidgets(
      'LoginScreen warms /health on launch, rejects guard role, logs in student, and caches campus havens',
      (WidgetTester tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final queue = _InMemoryOfflineQueueService();
    final session = AuthSessionService();

    int healthCalls = 0;
    String? campusAuthHeader;

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        healthCalls++;
        return http.Response(jsonEncode({'status': 'ASAP backend alive'}), 200);
      }
      if (request.url.path == '/api/v1/auth/login') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['user_id'] == 'GRD_01') {
          return http.Response(
            jsonEncode({
              'access_token': 'guard_tok',
              'role': 'guard',
              'user_id': 'GRD_01',
              'campus_id': 'campus_a',
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'access_token': 'student_jwt_xyz',
            'role': 'student',
            'user_id': body['user_id'],
            'campus_id': 'campus_a',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/campus/config') {
        campusAuthHeader = request.headers['Authorization'];
        return http.Response(
          jsonEncode({
            'campus_id': 'campus_a',
            'name': 'North Campus Haven',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 750.0,
            'min_radius_m': 0.0,
            'sanctuaries': [
              {
                'id': 'SANC_CACHE_1',
                'name': 'North Desk',
                'type': 'security_post',
                'latitude': 10.0005,
                'longitude': 10.0005,
                'contact_phone': '+000000000010',
                'is_active': true,
              }
            ],
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    await tester.pumpWidget(
      AsapApp(
        authSession: session,
        offlineQueue: queue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
      ),
    );
    await tester.pumpAndSettle();

    // Launch warm-up ping fired non-blockingly and LoginScreen displayed
    expect(healthCalls, greaterThanOrEqualTo(1));
    expect(find.text('ASAP STUDENT LOGIN'), findsOneWidget);

    // 1. Guard login is rejected cleanly
    await tester.enterText(
      find.byKey(const ValueKey('login_user_id_field')),
      'GRD_01',
    );
    await tester.enterText(
      find.byKey(const ValueKey('login_password_field')),
      'guard-pw',
    );
    await tester.tap(find.byKey(const ValueKey('login_submit_button')));
    await tester.pumpAndSettle();

    expect(
      find.text(
          'This app is for students only. Use ASAP Guard for guard accounts.'),
      findsOneWidget,
    );
    expect(session.isAuthenticated, isFalse);

    // 2. Student login succeeds, fetches /campus/config, displays campus, caches havens
    await tester.enterText(
      find.byKey(const ValueKey('login_user_id_field')),
      'STU_101',
    );
    await tester.enterText(
      find.byKey(const ValueKey('login_password_field')),
      'student-pw',
    );
    await tester.tap(find.byKey(const ValueKey('login_submit_button')));
    await tester.pumpAndSettle();

    expect(session.isAuthenticated, isTrue);
    expect(session.userId, 'STU_101');
    expect(session.lastKnownUserId, 'STU_101');
    expect(campusAuthHeader, 'Bearer student_jwt_xyz');
    expect(find.text('STU_101 — Student'), findsOneWidget);
    expect(find.byKey(const ValueKey('campus_name_pill')), findsOneWidget);
    expect(find.text('North Campus Haven'), findsOneWidget);

    final cached = await queue.getCachedSanctuaries();
    expect(cached.length, 1);
    expect(cached.first.id, 'SANC_CACHE_1');
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets(
      'Authenticated SOS sends real battery and Bearer header without user_id; offline PIN calls verify-pin (no 1234/9999)',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_live_101',
    );
    final queue = _InMemoryOfflineQueueService();

    Map<String, dynamic>? capturedTriggerBody;
    String? triggerAuthHeader;
    bool forceTrigger500 = false;
    final verifyPinCalls = <String>[];

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/trigger') {
        triggerAuthHeader = request.headers['Authorization'];
        capturedTriggerBody =
            jsonDecode(request.body) as Map<String, dynamic>;
        if (forceTrigger500) {
          return http.Response(jsonEncode({'detail': 'Offline sim'}), 500);
        }
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_REAL_42',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
          }),
          201,
        );
      }
      if (request.url.path == '/api/v1/auth/verify-pin') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final pin = body['pin'] as String;
        verifyPinCalls.add(pin);
        if (pin == '8241') {
          return http.Response(jsonEncode({'action': 'STOP_ALL'}), 200);
        }
        return http.Response(jsonEncode({'detail': 'Invalid PIN'}), 403);
      }
      return http.Response('Not found', 404);
    });

    await tester.pumpWidget(
      AsapApp(
        authSession: session,
        deviceStatus: DeviceStatusService(batteryReader: () async => 42),
        offlineQueue: queue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
        locationProvider: () async => _fixturePosition(10.0, 10.0),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Live trigger sends real battery (42), Bearer header, and omits user_id
    await tester.tap(find.text('TRIGGER SOS'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(triggerAuthHeader, 'Bearer tok_live_101');
    expect(capturedTriggerBody, isNotNull);
    expect(capturedTriggerBody!['battery_level'], 42);
    expect(capturedTriggerBody!.containsKey('user_id'), isFalse);
    expect(find.text('INC_REAL_42'), findsOneWidget);

    // 2. Pump a fresh app instance where server returns 500 -> enters OFFLINE_ state,
    // then prove hardcoded 1234 fails while server verify-pin PIN 8241 succeeds.
    forceTrigger500 = true;
    await tester.pumpWidget(
      AsapApp(
        key: const ValueKey('second_app_instance'),
        authSession: session,
        deviceStatus: DeviceStatusService(batteryReader: () async => 37),
        offlineQueue: queue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
        locationProvider: () async => _fixturePosition(10.0, 10.0),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('TRIGGER SOS'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(find.text('Send Offline SOS via SMS'), findsOneWidget);
    final pendingRows = await queue.debugDumpPendingSos();
    expect(pendingRows.length, 1);
    expect(pendingRows.first['user_id'], 'STU_101');
    expect(pendingRows.first['battery_level'], 37);

    final deactivateBtn = find.text('Deactivate SOS (Enter PIN)');
    await tester.ensureVisible(deactivateBtn);
    await tester.pumpAndSettle();
    await tester.tap(deactivateBtn);
    await tester.pumpAndSettle();

    // Hardcoded 1234 MUST fail via /api/v1/auth/verify-pin
    await tester.enterText(find.byType(TextField).last, '1234');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(verifyPinCalls, ['1234']);
    expect(find.text('Invalid PIN'), findsOneWidget);

    // Server-accepted PIN 8241 succeeds
    await tester.enterText(find.byType(TextField).last, '8241');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(verifyPinCalls, ['1234', '8241']);
    expect(find.text('TRIGGER SOS'), findsOneWidget);
    expect(await queue.debugDumpPendingSos(), isEmpty);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets(
      'HTTP 401 redirects to LoginScreen while preserving offline queue, and emergency SOS still works logged out or expired',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'expired_tok',
    );
    final queue = _InMemoryOfflineQueueService();
    await queue.enqueuePendingSos(
      localId: 'OFFLINE_PREEXISTING',
      userId: 'STU_101',
      latitude: 10.0,
      longitude: 10.0,
      batteryLevel: 64,
      createdAt: '2026-11-26T10:00:00Z',
    );

    final mockClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(jsonEncode({'detail': 'Expired'}), 401);
      }
      return http.Response('Not found', 404);
    });

    await tester.pumpWidget(
      AsapApp(
        authSession: session,
        deviceStatus: DeviceStatusService(batteryReader: () async => 29),
        offlineQueue: queue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
        locationProvider: () async => _fixturePosition(10.0, 10.0),
      ),
    );
    await tester.pumpAndSettle();

    // 401 sent user to LoginScreen, kept lastKnownUserId, kept queued rows!
    expect(find.text('ASAP STUDENT LOGIN'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('login_pending_queue_banner')),
      findsOneWidget,
    );
    expect(session.isAuthenticated, isFalse);
    expect(session.lastKnownUserId, 'STU_101');
    expect((await queue.debugDumpPendingSos()).length, 1);

    // Token expired -> student can still tap TRIGGER EMERGENCY SOS cleanly!
    final emergencyBtn1 = find.byKey(const ValueKey('login_emergency_sos_button'));
    await tester.ensureVisible(emergencyBtn1);
    await tester.pumpAndSettle();
    await tester.tap(emergencyBtn1);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(find.text('Send Offline SOS via SMS'), findsOneWidget);
    final afterRows = await queue.debugDumpPendingSos();
    expect(afterRows.length, 2);
    expect(afterRows.last['user_id'], 'STU_101');
    expect(afterRows.last['battery_level'], 29);

    // Also verify NEVER-LOGGED-IN device (`lastKnownUserId == null`) queues with NULL owner (never UNAUTHENTICATED)
    FlutterSecureStorage.setMockInitialValues({});
    final freshSession = AuthSessionService();
    await freshSession.load();
    final freshQueue = _InMemoryOfflineQueueService();
    await tester.pumpWidget(
      AsapApp(
        key: const ValueKey('never_logged_in_app'),
        authSession: freshSession,
        deviceStatus: DeviceStatusService(batteryReader: () async => 15),
        offlineQueue: freshQueue,
        audioRecorder: _FakeAudioRecorderClient(),
        httpClient: mockClient,
        locationProvider: () async => _fixturePosition(10.0, 10.0),
      ),
    );
    await tester.pumpAndSettle();

    expect(freshSession.lastKnownUserId, isNull);
    final emergencyBtn2 = find.byKey(const ValueKey('login_emergency_sos_button'));
    await tester.ensureVisible(emergencyBtn2);
    await tester.pumpAndSettle();
    await tester.tap(emergencyBtn2);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(find.text('Send Offline SOS via SMS'), findsOneWidget);
    final anonRows = await freshQueue.debugDumpPendingSos();
    expect(anonRows.length, 1);
    expect(anonRows.first['user_id'], isNull);
    expect(anonRows.first['battery_level'], 15);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets(
      'No SMS contact configured skips composer while keeping recording and offline queue, and mic failure renders Audio not recording',
      (WidgetTester tester) async {
    final session = await _seedSignedInSession(
      userId: 'STU_101',
      token: 'tok_sms_test',
    );
    final queue = _InMemoryOfflineQueueService();
    final tempAudioDir = Directory.systemTemp.createTempSync('asap_audio_ui_');
    final workingRecorder = _FakeAudioRecorderClient(permissionGranted: true);
    bool smsComposerOpened = false;

    final offlineClient = MockClient((request) async {
      if (request.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (request.url.path == '/api/v1/campus/config') {
        return http.Response(
          jsonEncode({
            'campus_id': 'test_campus',
            'name': 'Test Safety Campus',
            'center_lat': 10.0,
            'center_lon': 10.0,
            'radius_m': 500.0,
            'sanctuaries': [],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'detail': 'Offline sim'}), 500);
    });

    try {
      // Case 1: Working mic + NO cached sanctuaries + NO ASAP_FALLBACK_SMS_NUMBER
      await tester.pumpWidget(
        AsapApp(
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 60),
          offlineQueue: queue,
          audioRecorder: workingRecorder,
          audioDirectoryProvider: () async => tempAudioDir,
          httpClient: offlineClient,
          locationProvider: () async => _fixturePosition(10.0, 10.0),
          smsLauncher: (uri) async {
            smsComposerOpened = true;
            return true;
          },
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(workingRecorder.isCurrentlyRecording, isTrue);
      expect(find.textContaining('Recording Clip #1'), findsOneWidget);
      expect((await queue.debugDumpPendingSos()).length, 1);

      final smsBtn = find.text('Send Offline SOS via SMS');
      await tester.ensureVisible(smsBtn);
      await tester.pumpAndSettle();
      await tester.tap(smsBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(smsComposerOpened, isFalse);
      expect(find.text('No SMS contact configured'), findsWidgets);
      expect(workingRecorder.isCurrentlyRecording, isTrue);
      expect((await queue.debugDumpPendingSos()).length, 1);

      // Tear down first widget tree cleanly to dispose timer/recorder
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      // Case 2: Denied mic -> SOS stays active, visible "Audio not recording" indicator displayed
      final deniedRecorder = _FakeAudioRecorderClient(permissionGranted: false);
      await tester.pumpWidget(
        AsapApp(
          key: const ValueKey('denied_audio_app'),
          authSession: session,
          deviceStatus: DeviceStatusService(batteryReader: () async => 55),
          offlineQueue: queue,
          audioRecorder: deniedRecorder,
          audioDirectoryProvider: () async => tempAudioDir,
          httpClient: offlineClient,
          locationProvider: () async => _fixturePosition(10.0, 10.0),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('TRIGGER SOS'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(find.text('Send Offline SOS via SMS'), findsOneWidget);
      expect(find.byKey(const ValueKey('audio_status_strip')), findsOneWidget);
      expect(find.text('Audio not recording'), findsOneWidget);
      expect(
        find.text('Audio not recording — Microphone permission denied'),
        findsOneWidget,
      );
      expect((await queue.debugDumpPendingSos()).length, 2);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (tempAudioDir.existsSync()) {
        tempAudioDir.deleteSync(recursive: true);
      }
    }
  }, timeout: const Timeout(Duration(seconds: 15)));

  test(
      'AudioEvidenceService surfaces permission and start errors as Audio not recording and never suppresses dispose failures',
      () async {
    final queue = _InMemoryOfflineQueueService();
    final tempDir = Directory.systemTemp.createTempSync('asap_audio_unit_');
    try {
      final failingPermRecorder = _FakeAudioRecorderClient(
        throwOnPermission: true,
        throwOnDispose: true,
      );
      final service = AudioEvidenceService(
        offlineQueue: queue,
        recorder: failingPermRecorder,
        directoryProvider: () async => tempDir,
      );

      AudioEvidenceState? lastState;
      await service.start(
        baseUrl: 'http://localhost:8000',
        incidentId: 'INC_ERR_1',
        onStatusChanged: (state) => lastState = state,
      );

      expect(lastState, isNotNull);
      expect(lastState!.isRecording, isFalse);
      expect(lastState!.hasRecordingFailure, isTrue);
      expect(
        lastState!.statusSummary,
        'Audio not recording — Microphone permission error',
      );

      await expectLater(
        service.dispose(),
        throwsA(isA<PlatformException>()),
      );

      final failingStartRecorder = _FakeAudioRecorderClient(
        permissionGranted: true,
        throwOnStart: true,
      );
      final startFailService = AudioEvidenceService(
        offlineQueue: queue,
        recorder: failingStartRecorder,
        directoryProvider: () async => tempDir,
      );
      AudioEvidenceState? startErrState;
      await startFailService.start(
        baseUrl: 'http://localhost:8000',
        incidentId: 'INC_ERR_2',
        onStatusChanged: (state) => startErrState = state,
      );
      expect(startErrState?.isRecording, isFalse);
      expect(startErrState?.hasRecordingFailure, isTrue);
      expect(
        startErrState?.statusSummary,
        'Audio not recording — Recorder unavailable',
      );
      await startFailService.dispose();
    } finally {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });

  test(
      'OfflineQueueService isolates queued SOS/audio per user_id, ignores NULL owners, and omits user_id on flush',
      () async {
    final tempDir = Directory.systemTemp.createTempSync('asap_offline_test_');
    final audio101 = File('${tempDir.path}/chunk_101.m4a');
    final audio102 = File('${tempDir.path}/chunk_102.m4a');
    final audioAnon = File('${tempDir.path}/chunk_anon.m4a');
    final payloadBytes = utf8.encode('fake-m4a-audio-payload');
    await audio101.writeAsBytes(payloadBytes);
    await audio102.writeAsBytes(payloadBytes);
    await audioAnon.writeAsBytes(payloadBytes);
    final hash = sha256.convert(payloadBytes).toString();

    final queue = OfflineQueueService(
      dbPathOverride: '${tempDir.path}/asap_offline_test.db',
    );

    try {
      await queue.init();
      expect(await queue.getCachedSanctuaries(), isEmpty);

      await queue.enqueuePendingSos(
        localId: 'OFFLINE_101',
        userId: 'STU_101',
        latitude: 10.0,
        longitude: 10.0,
        batteryLevel: 51,
        isDuress: true,
        createdAt: '2026-11-26T10:00:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_101',
        filePath: audio101.path,
        chunkIndex: 0,
        sha256Hash: hash,
        recordedAt: '2026-11-26T10:00:30Z',
      );

      await queue.enqueuePendingSos(
        localId: 'OFFLINE_102',
        userId: 'STU_102',
        latitude: 10.1,
        longitude: 10.1,
        batteryLevel: 77,
        isDuress: false,
        createdAt: '2026-11-26T10:01:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_102',
        filePath: audio102.path,
        chunkIndex: 0,
        sha256Hash: hash,
        recordedAt: '2026-11-26T10:01:30Z',
      );

      await queue.enqueuePendingSos(
        localId: 'OFFLINE_ANON',
        userId: null,
        latitude: 10.2,
        longitude: 10.2,
        batteryLevel: 19,
        isDuress: false,
        createdAt: '2026-11-26T10:02:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_ANON',
        filePath: audioAnon.path,
        chunkIndex: 0,
        sha256Hash: hash,
        recordedAt: '2026-11-26T10:02:30Z',
      );

      final flushedBatteries = <int?>[];
      final mockClient = MockClient((http.Request request) async {
        if (request.url.path == '/api/v1/sos/trigger') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body.containsKey('user_id'), isFalse);
          flushedBatteries.add(body['battery_level'] as int?);
          final incId =
              flushedBatteries.length == 1 ? 'INC_SYNC_102' : 'INC_SYNC_101';
          return http.Response(
            jsonEncode({
              'incident_id': incId,
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
            }),
            201,
          );
        }
        if (request.url.path.endsWith('/audio')) {
          return http.Response(
            jsonEncode({
              'status': 'saved',
              'incident_id': request.url.pathSegments[3],
              'chunk_index': 0,
              'storage_path': 'chunk_0.m4a',
              'hash_verified': true,
            }),
            200,
          );
        }
        return http.Response('Not found', 404);
      });

      // Logged out or no user -> nothing flushes
      expect(
        await queue.flushPending(
          baseUrl: 'http://localhost:8000',
          currentUserId: null,
          hasActiveToken: false,
          client: mockClient,
        ),
        0,
      );

      // Flush as STU_102 -> syncs ONLY OFFLINE_102 + audio102; leaves STU_101 & NULL untouched
      final count102 = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_102',
        hasActiveToken: true,
        client: mockClient,
      );
      expect(count102, 2);
      expect(flushedBatteries, [77]);
      expect(await audio102.exists(), isFalse);
      expect(await audio101.exists(), isTrue);
      expect(await audioAnon.exists(), isTrue);

      var remainingSos = await queue.debugDumpPendingSos();
      expect(
        remainingSos.map((r) => r['local_id']).toList(),
        ['OFFLINE_101', 'OFFLINE_ANON'],
      );

      // Flush as STU_101 -> syncs ONLY OFFLINE_101 + audio101; leaves NULL row untouched!
      final count101 = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        currentUserId: 'STU_101',
        hasActiveToken: true,
        client: mockClient,
      );
      expect(count101, 2);
      expect(flushedBatteries, [77, 51]);
      expect(await audio101.exists(), isFalse);
      expect(await audioAnon.exists(), isTrue);

      remainingSos = await queue.debugDumpPendingSos();
      expect(remainingSos.length, 1);
      expect(remainingSos.first['local_id'], 'OFFLINE_ANON');
      expect(remainingSos.first['user_id'], isNull);
    } finally {
      await queue.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });

  test(
      'OfflineQueueService v1 -> v2 migration preserves queued rows non-destructively and backfills audio user_id',
      () async {
    final tempDir = Directory.systemTemp.createTempSync('asap_mig_test_');
    final dbPath = '${tempDir.path}/legacy_v1.db';

    // Create a genuine v1 schema database with pre-existing queued rows
    final legacyDb = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE cached_sanctuaries (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            type TEXT NOT NULL,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            contact_phone TEXT,
            is_active INTEGER NOT NULL DEFAULT 1
          )
        ''');
        await db.execute('''
          CREATE TABLE pending_sos (
            local_id TEXT PRIMARY KEY,
            user_id TEXT NOT NULL,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            battery_level INTEGER NOT NULL,
            is_duress INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL,
            server_incident_id TEXT
          )
        ''');
        await db.execute('''
          CREATE TABLE pending_audio (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            local_sos_id TEXT,
            incident_id TEXT,
            file_path TEXT NOT NULL,
            chunk_index INTEGER NOT NULL,
            sha256_hash TEXT NOT NULL,
            recorded_at TEXT NOT NULL
          )
        ''');
      },
    );

    await legacyDb.insert('pending_sos', {
      'local_id': 'LEGACY_101',
      'user_id': 'STU_101',
      'latitude': 10.0,
      'longitude': 10.0,
      'battery_level': 65,
      'is_duress': 0,
      'created_at': '2026-11-20T09:00:00Z',
      'server_incident_id': null,
    });
    await legacyDb.insert('pending_sos', {
      'local_id': 'LEGACY_102',
      'user_id': 'STU_102',
      'latitude': 10.1,
      'longitude': 10.1,
      'battery_level': 70,
      'is_duress': 1,
      'created_at': '2026-11-20T09:05:00Z',
      'server_incident_id': null,
    });
    await legacyDb.insert('pending_audio', {
      'local_sos_id': 'LEGACY_101',
      'incident_id': null,
      'file_path': '${tempDir.path}/legacy_chunk.m4a',
      'chunk_index': 1,
      'sha256_hash': 'a' * 64,
      'recorded_at': '2026-11-20T09:00:30Z',
    });
    await legacyDb.close();

    // Open with OfflineQueueService (upgrades v1 -> v2)
    final migratedQueue = OfflineQueueService(dbPathOverride: dbPath);
    try {
      await migratedQueue.init();
      final sosRows = await migratedQueue.debugDumpPendingSos();
      expect(sosRows.length, 2);
      expect(sosRows.map((r) => r['local_id']).toList(), [
        'LEGACY_101',
        'LEGACY_102',
      ]);
      expect(sosRows.first['battery_level'], 65);

      final audioRows = await migratedQueue.debugDumpPendingAudio();
      expect(audioRows.length, 1);
      expect(audioRows.first['user_id'], 'STU_101');
    } finally {
      await migratedQueue.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  });
}
