import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:asap_core/asap_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_app/main.dart';
import 'package:mobile_app/services/audio_evidence_service.dart';
import 'package:mobile_app/services/emergency_platform_service.dart';
import 'package:mobile_app/services/offline_queue_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  testWidgets('ASAP home screen enters 5s countdown and can slide to cancel', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const AsapApp());

    // Idle state visible
    expect(find.text('STU_101 — Student'), findsOneWidget);
    expect(find.text('Test Connection'), findsOneWidget);
    expect(find.text('TRIGGER SOS'), findsOneWidget);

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

  testWidgets('FullScreenVisualOtpScreen displays high-contrast code and closes', (
    WidgetTester tester,
  ) async {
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

  testWidgets('Switching to Guard / Haven Mode shows lock-screen test controls', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const AsapApp());

    expect(find.text('Guard / Haven Mode'), findsOneWidget);
    await tester.tap(find.text('Guard / Haven Mode'));
    await tester.pumpAndSettle();

    expect(find.text('GRD_01 — Responder'), findsOneWidget);
    expect(find.text('RESPONDER STANDBY ACTIVE'), findsOneWidget);
    expect(find.text('Sync FCM'), findsOneWidget);
    expect(find.text('Test Lock-Screen Alarm (5s Delay)'), findsOneWidget);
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

  test(
      'OfflineQueueService stores offline SOS + audio in SQLite and flushes in order on reconnect',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    final tempDir = await Directory.systemTemp.createTemp('asap_offline_test_');
    final tempAudio = File('${tempDir.path}/chunk_0.m4a');
    final audioBytes = utf8.encode('fake-m4a-audio-payload');
    await tempAudio.writeAsBytes(audioBytes);
    final hash = sha256.convert(audioBytes).toString();

    final queue = OfflineQueueService(
      dbPathOverride: '${tempDir.path}/asap_offline_test.db',
    );

    try {
      await queue.init();
      // Without API sync, SQLite starts empty (no hardcoded campus coordinates)
      expect(await queue.getCachedSanctuaries(), isEmpty);

      await queue.cacheSanctuaries(const [
        CachedSanctuary(
          id: 'FIXTURE_SANC_01',
          name: 'Fixture Library Haven',
          type: 'study_hub',
          latitude: 10.0009,
          longitude: 10.0006,
          contactPhone: '+000000000001',
        ),
        CachedSanctuary(
          id: 'FIXTURE_SANC_02',
          name: 'Fixture Gate',
          type: 'security_post',
          latitude: 10.0020,
          longitude: 10.0020,
          contactPhone: '+000000000002',
        ),
      ]);
      final cached = await queue.getCachedSanctuaries();
      expect(cached.length, 2);

      // Replacing cached sanctuaries clears stale rows from previous campus
      await queue.cacheSanctuaries(const [
        CachedSanctuary(
          id: 'FIXTURE_SANC_01',
          name: 'Fixture Library Haven',
          type: 'study_hub',
          latitude: 10.0009,
          longitude: 10.0006,
          contactPhone: '+000000000001',
        ),
      ]);
      final replaced = await queue.getCachedSanctuaries();
      expect(replaced.length, 1);
      expect(replaced.first.id, 'FIXTURE_SANC_01');

      await queue.enqueuePendingSos(
        localId: 'OFFLINE_LOC_1',
        userId: 'STU_101',
        latitude: 10.0,
        longitude: 10.0,
        batteryLevel: 82,
        isDuress: true,
        createdAt: '2026-11-26T10:00:00Z',
      );
      await queue.enqueuePendingAudio(
        localSosId: 'OFFLINE_LOC_1',
        filePath: tempAudio.path,
        chunkIndex: 0,
        sha256Hash: hash,
        recordedAt: '2026-11-26T10:00:30Z',
      );

      expect(queue.statusNotifier.value.pendingSosCount, 1);
      expect(queue.statusNotifier.value.pendingAudioCount, 1);
      expect(queue.statusNotifier.value.hasPending, isTrue);
      expect(
        queue.statusNotifier.value.badgeLabel,
        'Offline Queue: 1 SOS • 1 Audio Clip — Waiting for Signal',
      );

      final requestPaths = <String>[];
      final mockClient = MockClient((http.Request request) async {
        requestPaths.add(request.url.path);
        if (request.url.path == '/api/v1/sos/trigger') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['user_id'], 'STU_101');
          expect(body['is_duress'], isTrue);
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_SYNC_99',
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
              'nearest_haven': {
                'id': 'FIXTURE_SANC_01',
                'name': 'Fixture Library Haven',
                'distance_m': 119.7,
                'latitude': 10.0009,
                'longitude': 10.0006,
              },
            }),
            201,
          );
        }

        if (request.url.path == '/api/v1/sos/INC_SYNC_99/audio') {
          return http.Response(
            jsonEncode({
              'status': 'saved',
              'incident_id': 'INC_SYNC_99',
              'chunk_index': 0,
              'audio_url': 'https://example.supabase.co/sos-audio/chunk_0.m4a',
              'hash_verified': true,
            }),
            200,
          );
        }

        return http.Response('Not found', 404);
      });

      String? callbackLocalId;
      SosTriggerResult? callbackResult;

      final syncedCount = await queue.flushPending(
        baseUrl: 'http://localhost:8000',
        client: mockClient,
        onSosSynced: (localId, res) {
          callbackLocalId = localId;
          callbackResult = res;
        },
      );

      expect(syncedCount, 2);
      expect(requestPaths, [
        '/api/v1/sos/trigger',
        '/api/v1/sos/INC_SYNC_99/audio',
      ]);
      expect(callbackLocalId, 'OFFLINE_LOC_1');
      expect(callbackResult?.incidentId, 'INC_SYNC_99');
      expect(queue.statusNotifier.value.hasPending, isFalse);
      expect(await tempAudio.exists(), isFalse);
    } finally {
      await queue.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  });
}
