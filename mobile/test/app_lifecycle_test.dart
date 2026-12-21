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

void main() {
  testWidgets('a prompt over the app does not reconnect a host, leaving does', (
    tester,
  ) async {
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    final gateway = PreviewGateway(signedIn: true);
    await launch(tester, gateway, null);
    // The device credential prompt was cancelled, so the host isn't connected.
    gateway.genieOnline = false;
    gateway.emit();
    await tester.pumpAndSettle();
    final before = gateway.connects.length;

    // The first change applies even when the app started in front, as after
    // a launch behind the lock screen that the owner then unlocked.
    await lifecycle(tester, [AppLifecycleState.resumed]);
    expect(gateway.connects, hasLength(before + 1));

    await lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    expect(gateway.connects, hasLength(before + 1));

    await lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    expect(gateway.connects, hasLength(before + 2));
    await gateway.dispose();
  });
}
