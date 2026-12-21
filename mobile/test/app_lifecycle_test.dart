import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show launch;
import 'support/preview_gateway.dart';

Future<void> lifecycle(
  WidgetTester tester,
  List<AppLifecycleState> states,
) async {
  for (final state in states) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
  await tester.pumpAndSettle();
}

/// Starts the app in [start], with its host offline as after a cancelled
/// device credential prompt, and returns the connects so far.
Future<int> offline(
  WidgetTester tester,
  PreviewGateway gateway,
  AppLifecycleState start,
) async {
  addTearDown(
    () => tester.binding.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    ),
  );
  tester.binding.handleAppLifecycleStateChanged(start);
  await launch(tester, gateway, null);
  gateway.genieOnline = false;
  gateway.emit();
  await tester.pumpAndSettle();
  return gateway.connects.length;
}

void main() {
  testWidgets('a prompt over the app does not reconnect a host, leaving does', (
    tester,
  ) async {
    final gateway = PreviewGateway(signedIn: true);
    final before = await offline(tester, gateway, AppLifecycleState.resumed);

    // The first prompt after a launch in front, then another.
    for (var prompt = 0; prompt < 2; prompt++) {
      await lifecycle(tester, [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      expect(gateway.connects, hasLength(before));
    }

    await lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    expect(gateway.connects, hasLength(before + 1));
    await gateway.dispose();
  });

  testWidgets('a launch behind the lock screen reconnects once unlocked', (
    tester,
  ) async {
    final gateway = PreviewGateway(signedIn: true);
    final before = await offline(tester, gateway, AppLifecycleState.paused);

    await lifecycle(tester, [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    expect(gateway.connects, hasLength(before + 1));
    await gateway.dispose();
  });
}
