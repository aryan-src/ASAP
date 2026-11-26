import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/main.dart';

void main() {
  testWidgets('ASAP home screen renders Campus ID, Test Connection, and SOS button',
      (WidgetTester tester) async {
    await tester.pumpWidget(const AsapApp());

    expect(find.text('STU_101 — Student'), findsOneWidget);
    expect(find.text('Test Connection'), findsOneWidget);
    expect(find.text('TRIGGER SOS'), findsOneWidget);
  });
}
