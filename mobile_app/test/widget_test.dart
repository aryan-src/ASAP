import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_app/main.dart';
import 'package:mobile_app/services/api_service.dart';
import 'package:mobile_app/services/audio_evidence_service.dart';
import 'package:mobile_app/services/emergency_platform_service.dart';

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

  test('SosTriggerResult parses API_CONTRACT JSON accurately', () {
    final result = SosTriggerResult.fromJson({
      'incident_id': 'INC_42',
      'status': 'ACTIVE',
      'visual_otp_color': '#FFBF00',
      'visual_otp_code': 'AMBER FALCON',
      'nearest_haven': {
        'id': 'SANC_01',
        'name': '24/7 Library Desk',
        'distance_m': 120.4,
        'latitude': 26.8475,
        'longitude': 80.9468,
      },
    });

    expect(result.incidentId, 'INC_42');
    expect(result.status, 'ACTIVE');
    expect(result.visualOtpColor, '#FFBF00');
    expect(result.visualOtpCode, 'AMBER FALCON');
    expect(result.nearestHaven?.name, '24/7 Library Desk');
    expect(result.nearestHaven?.distanceM, 120.4);
  });

  test('AudioUploadResult and AudioEvidenceState format cleanly', () {
    final upload = AudioUploadResult.fromJson({
      'status': 'saved',
      'incident_id': 'INC_42',
      'chunk_index': 1,
      'audio_url': 'https://example.supabase.co/storage/v1/object/public/sos-audio/INC_42_chunk_1.m4a',
      'hash_verified': true,
    });
    expect(upload.status, 'saved');
    expect(upload.chunkIndex, 1);
    expect(upload.hashVerified, isTrue);

    const state = AudioEvidenceState(
      isRecording: true,
      currentChunkIndex: 1,
      elapsedSeconds: 14,
      verifiedCount: 0,
    );
    expect(
      state.statusSummary,
      'Recording Clip #1 (14s / 30s) • Uploaded & Verified: 0',
    );

    final digest = sha256.convert(utf8.encode('asap-audio-test')).toString();
    expect(digest.length, 64);
  });

  test('SosCancelResult distinguishes real PIN vs duress PIN', () {
    final realRes = SosCancelResult.fromJson({
      'action': 'STOP_ALL',
      'status': 'RESOLVED',
    });
    expect(realRes.isStopAll, isTrue);
    expect(realRes.isDuressStealth, isFalse);

    final duressRes = SosCancelResult.fromJson({
      'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
      'status': 'ACTIVE',
    });
    expect(duressRes.isStopAll, isFalse);
    expect(duressRes.isDuressStealth, isTrue);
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
}
