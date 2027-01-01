import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/working_face.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

void main() {
  final face = find.byType(WorkingFace);

  Future<PreviewGateway> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> say(
    WidgetTester tester,
    PreviewGateway gateway,
    AgentActivity activity,
  ) async {
    gateway
      ..codexActivity = activity
      ..emit();
    await tester.pump();
    await tester.pump();
  }

  Future<void> end(WidgetTester tester, PreviewGateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  testWidgets('a face stands beside "Working…" while the agent works', (
    tester,
  ) async {
    final gateway = await open(tester);
    expect(face, findsNothing);
    await say(tester, gateway, AgentActivity.working);
    expect(face, findsOneWidget);
    expect(find.text('Working…'), findsOneWidget);
    expect(tester.hasRunningAnimations, isTrue);
    // All of them, and round again.
    for (var i = 0; i < 14; i++) {
      await tester.pump(const Duration(milliseconds: 800));
    }
    await say(tester, gateway, AgentActivity.ready);
    expect(face, findsNothing);
    await end(tester, gateway);
  });

  testWidgets('it stands still with less motion', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final gateway = await open(tester);
    await say(tester, gateway, AgentActivity.working);
    expect(face, findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
    await end(tester, gateway);
  });
}
