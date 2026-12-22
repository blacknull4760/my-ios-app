import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ios_app/main.dart';

void main() {
  testWidgets('Opens Settings and turns on dark mode', (tester) async {
    await tester.pumpWidget(const MyPersonalApp());
    expect(find.text('Hello!'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
  });
}
