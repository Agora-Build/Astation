import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart' show DeviceVerifierCheck;
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';
import 'unlock_custody_test.dart' show unlock;

/// A signed-in manager phone, recording every action a launch must not take.
class ManagerGateway extends PreviewGateway {
  ManagerGateway() : super(signedIn: true);
  bool managesList = true;
  bool managerRequest = false;

  /// The signed device list has arrived from Station.
  bool listLoaded = true;
  String accountId = 'preview-account';
  String deviceId = 'preview-device';
  final actions = <String>[];

  @override
  WorkspaceSnapshot state() {
    final base = super.state();
    return WorkspaceSnapshot(
      context: base.context,
      revision: base.revision,
      environment: base.environment,
      station: base.station,
      account: base.account == null
          ? null
          : AccountSummary(id: accountId, name: 'Owner'),
      access: base.access,
      deviceId: deviceId,
      deviceListGenesis: listLoaded ? base.deviceListGenesis : null,
      deviceListHead: listLoaded ? base.deviceListHead : null,
      loginAvailable: true,
      enrollmentAvailable: true,
      managerRequestAvailable: listLoaded && managerRequest,
      managesDeviceList: listLoaded && managesList,
      trustedDevices: [
        if (listLoaded)
          TrustedDevice('1' * 64, '2' * 64, 'phone-device-1', const [
            'view',
            'control',
          ]),
      ],
      hosts: listLoaded ? base.hosts : const [],
      agents: base.agents,
      unlockRequests: base.unlockRequests,
    );
  }

  @override
  Future<void> enrollDevice() async => actions.add('enrollDevice');
  @override
  Future<void> requestManagerAccess(String context, String account) async =>
      actions.add('requestManagerAccess');
  @override
  Future<void> inviteDevice(String context, String account) async =>
      actions.add('inviteDevice');
  @override
  Future<void> pairHost(String context) async => actions.add('pairHost');
  @override
  Future<void> showRecoveryKit(
    String context,
    String account,
    String genesis,
  ) async => actions.add('showRecoveryKit');
  @override
  Future<DeviceVerifierCheck> beginVerifierCheck(
    String context,
    String account,
  ) {
    actions.add('beginVerifierCheck');
    return super.beginVerifierCheck(context, account);
  }

  @override
  Future<int> pollVerifierCheck(String context, String account, String id) {
    actions.add('pollVerifierCheck');
    return super.pollVerifierCheck(context, account, id);
  }
}

Future<void> launch(
  WidgetTester tester,
  PreviewGateway gateway,
  String? target, {
  Size size = const Size(390, 844),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  gateway.openTarget = target;
  await tester.pumpWidget(AstationApp(gateway: gateway));
  await tester.pumpAndSettle();
}

Future<void> tapTab(WidgetTester tester, String label) async {
  await tester.tap(
    find.descendant(of: find.byType(NavigationBar), matching: find.text(label)),
  );
  await tester.pumpAndSettle();
}

int selectedTab(WidgetTester tester) =>
    tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex;

WorkspaceController controllerOf(WidgetTester tester) =>
    tester.widget<WorkspaceMaster>(find.byType(WorkspaceMaster)).controller;

bool onScreen(WidgetTester tester, Finder finder) {
  final box = tester.getRect(finder);
  return box.top >= 0 &&
      box.bottom <=
          tester.view.physicalSize.height / tester.view.devicePixelRatio;
}

Future<void> loadList(WidgetTester tester, ManagerGateway gateway) async {
  gateway
    ..listLoaded = true
    ..emit();
  await tester.pumpAndSettle();
}

/// Account is at its own list, with Paired hosts collapsed.
Future<void> expectCollapsed(WidgetTester tester) async {
  if (selectedTab(tester) != WorkspaceTab.account.index) {
    await tapTab(tester, 'Account');
  }
  expect(securityRow, findsOneWidget);
  expect(find.text('Paired hosts'), findsOneWidget);
  expect(find.byTooltip('Options for studio-preview'), findsNothing);
}

final securityRow = find.byKey(const ValueKey('open-devices-security'));

/// Opens Account → Devices and Security on [tab], as the taps would.
Future<void> openSecurity(
  WidgetTester tester, [
  SecurityTab tab = SecurityTab.devices,
]) async {
  if (selectedTab(tester) != WorkspaceTab.account.index) {
    await tapTab(tester, 'Account');
  }
  await tester.ensureVisible(securityRow);
  await tester.pumpAndSettle();
  await tester.tap(securityRow);
  await tester.pumpAndSettle();
  if (tab != SecurityTab.devices) {
    await tester.tap(
      find.descendant(
        of: find.byType(SegmentedButton<SecurityTab>),
        matching: find.text(tab.label),
      ),
    );
    await tester.pumpAndSettle();
  }
}

void main() {
  test('parses only the listed names', () {
    expect(OpenTarget.parse('account'), OpenTarget.account);
    expect(OpenTarget.parse('trusted-devices'), OpenTarget.trustedDevices);
    expect(OpenTarget.parse('device-compatibility'), isNotNull);
    for (final name in [null, '', 'Account', 'settings', 'trustedDevices']) {
      expect(OpenTarget.parse(name), isNull, reason: name);
    }
    expect(
      OpenTarget.values.map((target) => target.argument).toSet(),
      hasLength(OpenTarget.values.length),
    );
  });

  for (final (name, tab, title) in [
    ('chats', WorkspaceTab.chats, 'Chats'),
    ('agents', WorkspaceTab.agents, 'Agents'),
    ('account', WorkspaceTab.account, 'Account'),
  ]) {
    testWidgets('$name opens its tab', (tester) async {
      final gateway = PreviewGateway(signedIn: true);
      await launch(tester, gateway, name);
      expect(selectedTab(tester), tab.index);
      expect(find.text(title), findsWidgets);
      expect(gateway.openTarget, isNull);
      await gateway.dispose();
    });
  }

  testWidgets('an unknown target is ignored', (tester) async {
    final gateway = PreviewGateway(signedIn: true);
    await launch(tester, gateway, 'settings');
    expect(selectedTab(tester), WorkspaceTab.chats.index);
    expect(find.byType(BottomSheet), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a picked tab stays after later snapshots', (tester) async {
    final gateway = PreviewGateway(signedIn: true);
    await launch(tester, gateway, 'account');
    await tapTab(tester, 'Chats');
    gateway.emit();
    await tester.pumpAndSettle();
    expect(selectedTab(tester), WorkspaceTab.chats.index);
    await gateway.dispose();
  });

  test('the target waits for the sign-in', () async {
    final gateway = PreviewGateway()..openTarget = 'agents';
    final controller = WorkspaceController(gateway);
    await controller.start();
    expect(controller.tab, WorkspaceTab.chats);
    await gateway.signIn();
    await pumpEventQueue();
    expect(controller.tab, WorkspaceTab.agents);
    expect(controller.openTarget, isNull);
    controller.dispose();
    await gateway.dispose();
  });

  testWidgets('trusted-devices opens Devices in Devices and Security', (
    tester,
  ) async {
    final gateway = ManagerGateway();
    await launch(tester, gateway, 'trusted-devices');
    expect(selectedTab(tester), WorkspaceTab.account.index);
    expect(find.text('Devices and Security'), findsOneWidget);
    expect(controllerOf(tester).securityTab, SecurityTab.devices);
    expect(onScreen(tester, find.text('phone-device-1')), isTrue);
    expect(find.text('Control agents'), findsNothing);
    expect(controllerOf(tester).openTarget, isNull);
    await gateway.dispose();
  });

  testWidgets('paired-hosts expands the hosts on Account', (tester) async {
    final gateway = ManagerGateway();
    await launch(tester, gateway, 'paired-hosts');
    expect(selectedTab(tester), WorkspaceTab.account.index);
    expect(find.byTooltip('Options for studio-preview'), findsOneWidget);
    expect(controllerOf(tester).securityTab, isNull);
    expect(onScreen(tester, find.text('Paired hosts')), isTrue);
    await gateway.dispose();
  });

  testWidgets('a section waits while the device list loads', (tester) async {
    final gateway = ManagerGateway()..listLoaded = false;
    await launch(tester, gateway, 'paired-hosts');
    expect(selectedTab(tester), WorkspaceTab.account.index);
    expect(find.text('Paired hosts'), findsNothing);
    await loadList(tester, gateway);
    expect(find.byTooltip('Options for studio-preview'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a section missing from the loaded list is dropped', (
    tester,
  ) async {
    final gateway = ManagerGateway()..managesList = false;
    await launch(tester, gateway, 'paired-hosts');
    expect(selectedTab(tester), WorkspaceTab.account.index);
    expect(controllerOf(tester).openTarget, isNull);
    gateway
      ..managesList = true
      ..emit();
    await tester.pumpAndSettle();
    await expectCollapsed(tester);
    await gateway.dispose();
  });

  testWidgets('a section still loading after 20 seconds is dropped', (
    tester,
  ) async {
    final gateway = ManagerGateway()..listLoaded = false;
    await launch(tester, gateway, 'paired-hosts');
    var notified = 0;
    controllerOf(tester).addListener(() => notified++);
    await tester.pump(const Duration(seconds: 21));
    expect(controllerOf(tester).openTarget, isNull);
    expect(notified, greaterThan(0));
    await loadList(tester, gateway);
    await expectCollapsed(tester);
    await gateway.dispose();
  });

  testWidgets('picking a tab drops a section still waiting', (tester) async {
    final gateway = ManagerGateway()..listLoaded = false;
    await launch(tester, gateway, 'paired-hosts');
    await tapTab(tester, 'Chats');
    await loadList(tester, gateway);
    expect(selectedTab(tester), WorkspaceTab.chats.index);
    await expectCollapsed(tester);
    await gateway.dispose();
  });

  testWidgets('signing out drops a waiting target', (tester) async {
    final gateway = ManagerGateway()..listLoaded = false;
    await launch(tester, gateway, 'paired-hosts');
    unawaited(controllerOf(tester).signOut());
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceMaster), findsNothing);
    gateway.listLoaded = true;
    await gateway.signIn();
    await tester.pumpAndSettle();
    expect(selectedTab(tester), WorkspaceTab.chats.index);
    await expectCollapsed(tester);
    await gateway.dispose();
  });

  testWidgets('switching account drops a waiting target', (tester) async {
    final gateway = ManagerGateway()..listLoaded = false;
    await launch(tester, gateway, 'paired-hosts');
    gateway
      ..accountId = 'other-account'
      ..emit();
    await tester.pumpAndSettle();
    expect(selectedTab(tester), WorkspaceTab.chats.index);
    expect(controllerOf(tester).openTarget, isNull);
    await loadList(tester, gateway);
    expect(selectedTab(tester), WorkspaceTab.chats.index);
    await expectCollapsed(tester);
    await gateway.dispose();
  });

  testWidgets('a target never lands over another sheet', (tester) async {
    final gateway = ManagerGateway()..listLoaded = false;
    await launch(tester, gateway, 'paired-hosts');
    await tester.tap(find.text('About Astation'));
    await tester.pumpAndSettle();
    await loadList(tester, gateway);
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.tapAt(const Offset(195, 20));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    await expectCollapsed(tester);
    await gateway.dispose();
  });

  testWidgets('device-compatibility shows the tile without opening it', (
    tester,
  ) async {
    final gateway = ManagerGateway();
    await launch(tester, gateway, 'device-compatibility');
    expect(selectedTab(tester), WorkspaceTab.account.index);
    expect(controllerOf(tester).securityTab, SecurityTab.thisPhone);
    expect(onScreen(tester, find.text('Device compatibility')), isTrue);
    expect(find.byType(AppBar), findsNothing);
    await tester.pump(const Duration(seconds: 10));
    expect(gateway.actions, isEmpty);
    await gateway.dispose();
  });

  testWidgets('manager-setup opens device setup without starting it', (
    tester,
  ) async {
    final gateway = ManagerGateway()..access = DeviceAccess.notEnrolled;
    await launch(tester, gateway, 'manager-setup');
    expect(selectedTab(tester), WorkspaceTab.account.index);
    expect(find.text('Device access'), findsOneWidget);
    expect(find.text('Start device setup'), findsOneWidget);
    expect(gateway.actions, isEmpty);
    await gateway.dispose();
  });

  testWidgets('manager-setup shows the manager card on an enrolled phone', (
    tester,
  ) async {
    final gateway = ManagerGateway()
      ..managesList = false
      ..managerRequest = true;
    await launch(tester, gateway, 'manager-setup');
    expect(selectedTab(tester), WorkspaceTab.account.index);
    expect(controllerOf(tester).securityTab, SecurityTab.devices);
    expect(onScreen(tester, find.text('Ask to be a manager')), isTrue);
    expect(find.text('Start device setup'), findsNothing);
    expect(gateway.actions, isEmpty);
    await gateway.dispose();
  });

  testWidgets('custody shows the unlock requests in Chats', (tester) async {
    final gateway = PreviewGateway(signedIn: true)
      ..unlockRequests = [unlock('u-1')];
    await launch(tester, gateway, 'custody');
    expect(selectedTab(tester), WorkspaceTab.chats.index);
    expect(onScreen(tester, find.text('UNLOCK REQUESTS')), isTrue);
    expect(gateway.custodyCalls, isEmpty);
    await gateway.dispose();
  });

  for (final access in [DeviceAccess.control, DeviceAccess.notEnrolled]) {
    for (final target in OpenTarget.values) {
      testWidgets('${target.argument} takes no action (${access.name})', (
        tester,
      ) async {
        final gateway = ManagerGateway()
          ..access = access
          ..managerRequest = true
          ..unlockRequests = [unlock('u-1')];
        await launch(tester, gateway, target.argument);
        await tester.pump(const Duration(seconds: 10));
        await tester.pumpAndSettle();
        expect(gateway.actions, isEmpty);
        expect(gateway.custodyCalls, isEmpty);
        expect(gateway.answered, isEmpty);
        expect(find.byType(AppBar), findsNothing);
        await gateway.dispose();
      });
    }
  }

  testWidgets('without a target nothing navigates', (tester) async {
    final gateway = ManagerGateway()..unlockRequests = [unlock('u-1')];
    await launch(tester, gateway, null);
    expect(selectedTab(tester), WorkspaceTab.chats.index);
    expect(find.byType(BottomSheet), findsNothing);
    await expectCollapsed(tester);
    expect(find.byTooltip('Options for studio-preview'), findsNothing);
    expect(gateway.actions, isEmpty);
    await gateway.dispose();
  });

  group('on a short screen with large text', () {
    const size = Size(390, 300);

    testWidgets('paired-hosts opens far down Account', (tester) async {
      final gateway = ManagerGateway()..managerRequest = true;
      await launch(tester, gateway, 'paired-hosts', size: size, scale: 1.6);
      expect(selectedTab(tester), WorkspaceTab.account.index);
      expect(find.byTooltip('Options for studio-preview'), findsOneWidget);
      expect(onScreen(tester, find.text('Paired hosts')), isTrue);
      await gateway.dispose();
    });

    testWidgets('manager-setup opens setup far down Account', (tester) async {
      final gateway = ManagerGateway()..access = DeviceAccess.notEnrolled;
      await launch(tester, gateway, 'manager-setup', size: size, scale: 1.6);
      expect(find.text('Start device setup'), findsOneWidget);
      expect(gateway.actions, isEmpty);
      await gateway.dispose();
    });

    testWidgets('manager-setup shows the manager card', (tester) async {
      final gateway = ManagerGateway()
        ..managesList = false
        ..managerRequest = true;
      await launch(tester, gateway, 'manager-setup', size: size, scale: 1.6);
      expect(onScreen(tester, find.text('This phone isn’t a manager')), isTrue);
      expect(find.text('Ask to be a manager'), findsOneWidget);
      expect(gateway.actions, isEmpty);
      await gateway.dispose();
    });
  });
}
