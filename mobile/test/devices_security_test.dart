import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/device_access.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart'
    show ManagerGateway, controllerOf, launch, openSecurity, securityRow;

const _device = 'phone-device-1';
const _mac = 'astation-0A1B2C3D-0000-4000-8000-000000000000';

class _Gateway extends ManagerGateway {
  List<ManagerRequestNotice> requests = [];
  String? setup;
  final calls = <String>[];

  /// The trusted devices, in place of the one the base gateway lists.
  List<TrustedDevice>? devices;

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
      trustedDevices: manager ? devices ?? base.trustedDevices : const [],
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
      (SecurityTab.thisPhone, 'This phone’s key is verified'),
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

  testWidgets('a device shows Station’s name, and acts on its ID', (
    tester,
  ) async {
    TrustedDevice mac([String name = '']) =>
        TrustedDevice('1' * 64, '2' * 64, _mac, const ['view'], name: name);
    final gateway = _Gateway()..devices = [mac('Truck')];
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    final row = find.byKey(const ValueKey('device-$_mac'));
    expect(_in(row, 'Truck'), findsOneWidget);
    expect(find.text(_mac), findsNothing);

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text(_mac), findsNothing);
    await tester.tap(find.text('Remove device'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['remove $_mac']);
    await gateway.dispose();
  });

  testWidgets('a name that arrives later keeps every row where it was', (
    tester,
  ) async {
    TrustedDevice device(String id, [String name = '']) =>
        TrustedDevice('1' * 64, '2' * 64, id, const ['view'], name: name);
    final gateway = _Gateway()..devices = [device(_mac), device(_device)];
    // Large text, so the rows are taller than a list row's smallest height.
    await launch(tester, gateway, 'account', scale: 1.5);
    await openSecurity(tester);
    final first = find.byKey(const ValueKey('device-$_mac'));
    final second = find.byKey(const ValueKey('device-$_device'));
    // Without a name the row shows the ID, on one line however long it is.
    expect(_in(first, _mac), findsOneWidget);
    expect(tester.getSize(first).height, greaterThan(72));
    expect(tester.getSize(first).height, tester.getSize(second).height);
    final before = (tester.getRect(first), tester.getRect(second));

    gateway
      ..devices = [device(_mac, 'Truck'), device(_device)]
      ..emit();
    await tester.pumpAndSettle();
    expect(_in(first, 'Truck'), findsOneWidget);
    expect(_in(second, _device), findsOneWidget);
    expect((tester.getRect(first), tester.getRect(second)), before);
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
