import 'package:astation_mobile/src/app.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

void main() {
  Future<PreviewGateway> openThisDevice(WidgetTester tester) async {
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Open account'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('This device'));
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> rename(WidgetTester tester, String name) async {
    await tester.tap(find.byTooltip('Rename this device'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('device-name-field')),
      name,
    );
    await tester.tap(find.text('Save'));
    // The saved note lives out its own animation, so settle no further.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('a new name shows on This device at once', (tester) async {
    final gateway = await openThisDevice(tester);
    expect(find.text('Preview phone'), findsOneWidget);

    await rename(tester, '  Hai’s Wraith ');
    expect(gateway.deviceName, 'Hai’s Wraith');
    expect(find.text('Device name'), findsNothing);
    expect(find.text('Hai’s Wraith'), findsOneWidget);
    expect(find.text('Device name saved'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a refused name keeps the dialog open with the reason', (
    tester,
  ) async {
    final gateway = await openThisDevice(tester);
    await rename(tester, 'tab\there');
    expect(gateway.deviceName, isNull);
    expect(find.text('Device name'), findsOneWidget);
    expect(find.text('Use up to 64 characters.'), findsOneWidget);
  });

  testWidgets('an empty name restores the phone’s own', (tester) async {
    final gateway = await openThisDevice(tester);
    await rename(tester, 'Work phone');
    expect(find.text('Work phone'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));

    await rename(tester, '');
    expect(gateway.deviceName, isNull);
    expect(find.text('Preview phone'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });
}
