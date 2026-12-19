import 'package:asap_guard/main.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('ASAP Guard placeholder screen renders title', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const AsapGuardApp());

    expect(find.text('ASAP Guard'), findsWidgets);
  });
}
