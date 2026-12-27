import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/device_access.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

class EnrollmentGateway extends PreviewGateway {
  EnrollmentGateway({this.available = false}) : super(signedIn: true);
  final bool available;
  int enrollmentCalls = 0;

  Completer<void>? pending;

  @override
  WorkspaceSnapshot state() => WorkspaceSnapshot(
    context: 'test-$generation',
    revision: revision,
    environment: environment,
    station: environment.station,
    account: signedIn
        ? const AccountSummary(id: 'account', name: 'Owner')
        : null,
    access: signedIn ? access : DeviceAccess.notEnrolled,
    appVersion: '0.20.0',
    enrollmentAvailable: available,
  );

  @override
  Future<void> enrollDevice() async {
    enrollmentCalls++;
    if (pending != null) return pending!.future;
    throw const GatewayFailure(
      'enrollment_not_ready',
      'Device setup is unavailable.',
    );
  }
}

void main() {
  testWidgets(
    'The About Astation sheet fills the phone and stays centered on tablet',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final gateway = EnrollmentGateway()..access = DeviceAccess.enrolled;
      await tester.pumpWidget(AstationApp(gateway: gateway));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Open account'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('About Astation'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('About Astation'));
      await tester.pumpAndSettle();
      expect(find.text('Version 0.20.0'), findsOneWidget);
      final sheet = find
          .ancestor(
            of: find.text('Keep building. Anywhere. Your way.'),
            matching: find.byType(Material),
          )
          .first;
      final phone = tester.getRect(sheet);
      expect(phone.left, 0);
      expect(phone.right, 390);
      expect(phone.bottom, 844);

      tester.view.physicalSize = const Size(1024, 768);
      await tester.pumpAndSettle();
      final tablet = tester.getRect(sheet);
      expect(tablet.width, 560);
      expect(tablet.center.dx, 512);
      expect(tablet.bottom, 768);
      await tester.pumpWidget(const SizedBox.shrink());
      await gateway.dispose();
    },
  );

  testWidgets(
    'Chats follows the native saved enrollment and its plus opens Agents',
    (tester) async {
      final gateway = EnrollmentGateway(available: true)
        ..access = DeviceAccess.pending;
      await tester.pumpWidget(AstationApp(gateway: gateway));
      await tester.pumpAndSettle();
      expect(find.text('Continue setup'), findsOneWidget);
      gateway.access = DeviceAccess.enrolled;
      gateway.emit();
      await tester.pumpAndSettle();
      expect(find.text('Continue setup'), findsNothing);
      expect(find.text('Set up access'), findsNothing);
      // Tasks now go through an agent's chat.
      expect(find.text('Tasks'), findsNothing);
      final labels = find.text('Agents').evaluate().length;
      await tester.tap(find.byKey(const ValueKey('chats-new')));
      await tester.pumpAndSettle();
      expect(find.text('Tasks'), findsNothing);
      // The Agents page adds its title to the tab's label.
      expect(find.text('Agents'), findsNWidgets(labels + 1));
      expect(gateway.enrollmentCalls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      await gateway.dispose();
    },
  );

  testWidgets('all device setup entries explain unavailable enrollment', (
    tester,
  ) async {
    final gateway = EnrollmentGateway()..access = DeviceAccess.notEnrolled;
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    expect(find.textContaining(deviceSetupUnavailable), findsOneWidget);
    expect(find.text('Set up access'), findsNothing);

    await tester.tap(find.text('View setup status'));
    await tester.pumpAndSettle();
    expect(find.text('Signed in to Agora.Build'), findsOneWidget);
    expect(find.text(deviceSetupUnavailable), findsOneWidget);
    expect(find.text('Start device setup'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Open account'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Devices and Security'));
    await tester.pumpAndSettle();
    for (final tab in ['Devices', 'This Phone']) {
      await tester.tap(find.text(tab));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('View setup status'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('View setup status'));
      await tester.pumpAndSettle();
      expect(find.text(deviceSetupUnavailable), findsOneWidget);
      expect(find.text('Start device setup'), findsNothing);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
    }
    expect(gateway.enrollmentCalls, 0);
    expect(gateway.access, DeviceAccess.notEnrolled);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a removed phone says so and starts over as a new device', (
    tester,
  ) async {
    final gateway = EnrollmentGateway(available: true)
      ..access = DeviceAccess.revoked;
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    expect(find.text(removedDeviceTitle), findsOneWidget);
    expect(
      find.text('$removedDeviceMessage $lostManagersHelp'),
      findsOneWidget,
    );
    expect(find.text('Set up access'), findsNothing);

    await tester.ensureVisible(find.text('Set up as a new device'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set up as a new device'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(gateway.forgetCalls, 0);

    await tester.ensureVisible(find.text('Set up as a new device'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set up as a new device'));
    await tester.pumpAndSettle();
    expect(find.textContaining('A manager must add it again.'), findsOneWidget);
    await tester.tap(find.text('Set up again'));
    await tester.pumpAndSettle();
    expect(gateway.forgetCalls, 1);
    expect(find.text(removedDeviceTitle), findsNothing);
    expect(find.text('Set up access'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a phone without manager access points to the Recovery Kit', (
    tester,
  ) async {
    final gateway = EnrollmentGateway()..access = DeviceAccess.view;
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Open account'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Devices and Security'));
    await tester.pumpAndSettle();
    expect(find.text(managerOnlyHelp), findsOneWidget);
    await tester.tap(find.text('Recovery'));
    await tester.pumpAndSettle();
    expect(find.text(lostManagersHelp), findsOneWidget);
    expect(lostManagersHelp, contains('Restore from Recovery Kit'));
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets(
    'enrollment errors stay visible above the account sheet on resume',
    (tester) async {
      final gateway = EnrollmentGateway(available: true)
        ..access = DeviceAccess.notEnrolled;
      await tester.pumpWidget(AstationApp(gateway: gateway));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Open account'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Devices and Security'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Set up access'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Set up access'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start device setup'));
      await tester.pumpAndSettle();
      final sheet = find.byType(BottomSheet).last;
      expect(
        find.descendant(
          of: sheet,
          matching: find.text('Device setup is unavailable.'),
        ),
        findsOneWidget,
      );
      expect(gateway.enrollmentCalls, 1);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: sheet,
          matching: find.text('Device setup is unavailable.'),
        ),
        findsOneWidget,
      );
      expect(gateway.access, DeviceAccess.notEnrolled);
      await tester.pumpWidget(const SizedBox.shrink());
      await gateway.dispose();
    },
  );

  test('enrollment is refused when unsupported, signed out, revoked or in the background', () async {
    for (final available in [false, true]) {
      final gateway = EnrollmentGateway(available: available);
      final controller = WorkspaceController(gateway);
      await controller.start();
      for (final access in [
        DeviceAccess.control,
        DeviceAccess.view,
        DeviceAccess.revoked,
        DeviceAccess.enrolled,
        DeviceAccess.unavailable,
      ]) {
        gateway.access = access;
        await controller.refresh();
        await controller.enrollDevice();
      }
      gateway.access = DeviceAccess.notEnrolled;
      await controller.refresh();
      await controller.setForeground(false);
      await controller.enrollDevice();
      await controller.setForeground(true);
      if (!available) await controller.enrollDevice();
      await controller.signOut();
      await controller.enrollDevice();
      expect(gateway.enrollmentCalls, 0);
      controller.dispose();
      await gateway.dispose();
    }
  });

  test(
    'enrollment cannot be started twice while a request is pending',
    () async {
      final gateway = EnrollmentGateway(available: true)
        ..access = DeviceAccess.notEnrolled
        ..pending = Completer<void>();
      final controller = WorkspaceController(gateway);
      await controller.start();
      final first = controller.enrollDevice();
      expect(controller.canEnroll, isFalse);
      await controller.enrollDevice();
      expect(gateway.enrollmentCalls, 1);
      gateway.pending!.complete();
      await first;
      expect(controller.snapshot!.access, DeviceAccess.notEnrolled);
      controller.dispose();
      await gateway.dispose();
    },
  );
}
