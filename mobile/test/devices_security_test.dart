import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/device_access.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart'
    show ManagerGateway, controllerOf, launch, openSecurity, securityRow;

const _device = 'phone-device-1';

class _Gateway extends ManagerGateway {
  List<ManagerRequestNotice> requests = [];
  String? setup;
  final calls = <String>[];

  @override
  WorkspaceSnapshot state() {
    final base = super.state();
    final manager = base.managesDeviceList;
    return WorkspaceSnapshot(
      context: base.context,
      revision: base.revision,
      environment: base.environment,
      station: base.station,
      account: base.account,
      access: base.access,
      deviceId: base.deviceId,
      deviceListGenesis: base.deviceListGenesis,
      deviceListHead: base.deviceListHead,
      loginAvailable: true,
      enrollmentAvailable: true,
      deviceInvitationAvailable: manager,
      managerRequestAvailable: !manager,
      managerSetup: setup,
      managesDeviceList: manager,
      trustedDevices: manager ? base.trustedDevices : const [],
      managerRequests: manager ? requests : const [],
      hosts: base.hosts,
      agents: base.agents,
    );
  }

  @override
  Future<void> inviteDevice(String context, String account) async =>
      calls.add('invite');
  @override
  Future<void> requestManagerAccess(String context, String account) async =>
      calls.add('ask');
  @override
  Future<void> takeManagerKeys(String context, String account) async =>
      calls.add('keys');
  @override
  Future<void> removeTrustedDevice(
    String context,
    String account,
    TrustedDevice device,
  ) async => calls.add('remove ${device.device}');
}

Finder _in(Finder of, String text) =>
    find.descendant(of: of, matching: find.text(text));

void main() {
  testWidgets('Account counts the devices and says when one asks', (
    tester,
  ) async {
    final id = 'A' * 43;
    final gateway = _Gateway()
      ..requests = [
        ManagerRequestNotice(
          id,
          'Hai Pixel',
          'astation-pixel',
          DateTime.now().add(const Duration(minutes: 4)).toUtc(),
        ),
      ];
    await launch(tester, gateway, 'account');
    expect(_in(securityRow, '2 devices'), findsOneWidget);
    expect(_in(securityRow, '1 needs you'), findsOneWidget);

    await openSecurity(tester);
    final card = find.byKey(ValueKey('manager-request-$id'));
    expect(
      tester.getTopLeft(card).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey('device-this-phone'))).dy,
      ),
    );

    gateway
      ..requests = []
      ..emit();
    await tester.pumpAndSettle();
    expect(card, findsNothing);
    await tester.tap(find.byKey(const ValueKey('back-to-account')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('security-needs')), findsNothing);
    await gateway.dispose();
  });

  testWidgets('each tab shows its own part, and Account comes back', (
    tester,
  ) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    expect(find.byKey(const ValueKey('device-$_device')), findsOneWidget);
    for (final (tab, shown) in [
      (SecurityTab.encryption, 'A manager shows the account key.'),
      (SecurityTab.recovery, lostManagersHelp),
      (SecurityTab.thisPhone, 'Review Station servers'),
      (SecurityTab.devices, 'Add a device'),
    ]) {
      await tester.tap(
        _in(find.byType(SegmentedButton<SecurityTab>), tab.label),
      );
      await tester.pumpAndSettle();
      expect(controllerOf(tester).securityTab, tab);
      expect(find.text(shown), findsOneWidget, reason: tab.label);
    }
    await tester.tap(find.byKey(const ValueKey('back-to-account')));
    await tester.pumpAndSettle();
    expect(controllerOf(tester).securityTab, isNull);
    expect(find.text('Paired hosts'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a device opens in place to change or remove it', (tester) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    expect(find.byType(SwitchListTile), findsNothing);
    final row = find.byKey(const ValueKey('device-$_device'));
    expect(_in(row, 'Can control agents'), findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byType(SwitchListTile), findsNWidgets(2));
    await tester.tap(find.text('Remove device'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['remove $_device']);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byType(SwitchListTile), findsNothing);

    await tester.tap(find.text('Add a device'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['remove $_device', 'invite']);
    await gateway.dispose();
  });

  testWidgets('only a phone that is not a manager can ask to be one', (
    tester,
  ) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    expect(find.text('Ask to be a manager'), findsNothing);
    expect(
      _in(
        find.byKey(const ValueKey('device-this-phone')),
        'This phone · Manager',
      ),
      findsOneWidget,
    );

    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('This phone isn’t a manager'), findsOneWidget);
    expect(find.byKey(const ValueKey('device-$_device')), findsNothing);
    expect(find.text('Add a device'), findsNothing);
    await tester.tap(find.text('Ask to be a manager'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['ask']);
    await gateway.dispose();
  });

  testWidgets('a manager without the account keys takes them by itself', (
    tester,
  ) async {
    final gateway = _Gateway()..setup = 'waitingForHandoff';
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    expect(find.text('Waiting for the account keys'), findsOneWidget);
    expect(find.text(managerKeysWaitingHelp), findsOneWidget);
    expect(find.byKey(const ValueKey('manager-access')), findsNothing);
    expect(find.text('Finish Manager Setup'), findsNothing);

    // Once when it opens, then every ten seconds while it still waits.
    await tester.pump(const Duration(seconds: 1));
    expect(gateway.calls, ['keys']);
    await tester.pump(const Duration(seconds: 9));
    expect(gateway.calls, ['keys']);
    await tester.pump(const Duration(seconds: 2));
    expect(gateway.calls, ['keys', 'keys']);

    gateway
      ..setup = 'staleHandoff'
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text(managerKeysChangedHelp), findsOneWidget);

    gateway
      ..setup = 'ready'
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('Waiting for the account keys'), findsNothing);
    await tester.pump(const Duration(seconds: 30));
    expect(gateway.calls, ['keys', 'keys']);
    await gateway.dispose();
  });
}
