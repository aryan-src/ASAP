import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_app/main.dart';
import 'package:mobile_app/services/api_service.dart';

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
}
