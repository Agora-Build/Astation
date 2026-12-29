import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/account_widgets.dart'
    show AccountPill, changedElsewhere;
import 'package:astation_mobile/src/device_access.dart';
import 'package:astation_mobile/src/gateway.dart' show GatewayFailure;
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
  bool approved = false;
  bool ownerMissing = false;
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
      managerRequestApproved: approved,
      managerSetup: setup,
      setupUnfinished: ownerMissing,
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

  /// Why the next change to a device fails.
  String? refuse;

  Future<void> _change(String call) async {
    calls.add(call);
    if (refuse case final reason?) {
      throw GatewayFailure('device_decision', reason);
    }
  }

  @override
  Future<void> removeTrustedDevice(
    String context,
    String account,
    TrustedDevice device,
  ) => _change('remove ${device.device}');
  @override
  Future<void> changeDeviceRole(
    String context,
    String account,
    TrustedDevice device, {
    required bool control,
  }) => _change('control $control');
  @override
  Future<void> reviewManagerRequests(
    String context,
    String account, {
    required String request,
  }) async => calls.add('review $request');
}

TrustedDevice _listed(
  List<String> roles, {
  String id = _mac,
  String name = 'Truck',
  bool online = false,
  DateTime? lastSeen,
}) => TrustedDevice(
  '1' * 64,
  '2' * 64,
  id,
  ['view', ...roles],
  name: name,
  online: online,
  lastSeen: lastSeen,
);

final _row = find.byKey(const ValueKey('device-$_mac'));
final _sheet = find.byType(BottomSheet);

/// Taps the device's row, which opens its sheet.
Future<void> _open(WidgetTester tester) async {
  await tester.tap(_row);
  await tester.pumpAndSettle();
}

Future<void> _tapIn(WidgetTester tester, String text) async {
  await tester.tap(_in(_sheet, text));
  await tester.pumpAndSettle();
}

/// Taps [button], which closes the sheet and drops in a note saying [note].
Future<void> _noted(WidgetTester tester, String button, String note) async {
  await tester.tap(_in(_sheet, button));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  expect(find.text(note), findsOneWidget);
  await tester.pumpAndSettle(const Duration(seconds: 5));
  expect(_sheet, findsNothing);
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
    expect(_in(card, 'Hai Pixel asks to be a manager'), findsOneWidget);
    expect(_in(card, 'Type the code it shows to approve it.'), findsOneWidget);
    await tester.tap(_in(card, 'Review'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['review $id']);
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

  testWidgets('Finish setup shows only until Station knows the hosts’ owner', (
    tester,
  ) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    final button = find.byKey(const ValueKey('finish-setup'));
    expect(button, findsNothing);
    gateway
      ..ownerMissing = true
      ..emit();
    await tester.pumpAndSettle();
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(gateway.setupsFinished, 1);
    gateway
      ..ownerMissing = false
      ..emit();
    await tester.pumpAndSettle();
    expect(button, findsNothing);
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

  testWidgets('a device opens its sheet, where its access is changed', (
    tester,
  ) async {
    final gateway = _Gateway()
      ..devices = [
        _listed(['control'], online: true),
      ];
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    expect(_in(_row, 'Can control agents'), findsOneWidget);
    await _open(tester);
    expect(_in(_sheet, 'Truck'), findsOneWidget);
    expect(_in(_sheet, 'Online'), findsOneWidget);
    expect(find.text(_mac), findsNothing);
    for (final text in [
      'View only',
      'Reads chats only',
      'Can control agents',
      'Chats with agents and answers approvals',
      'Manager',
      'Also changes devices, hosts, groups and credentials',
    ]) {
      expect(_in(_sheet, text), findsOneWidget, reason: text);
    }

    // The access it has: nothing to sign.
    await _tapIn(tester, 'Save access');
    expect(_sheet, findsNothing);
    expect(gateway.calls, isEmpty);

    await _open(tester);
    await _tapIn(tester, 'View only');
    expect(gateway.calls, isEmpty);
    await _noted(tester, 'Save access', 'Truck: view only.');
    expect(gateway.calls, ['control false']);
    await gateway.dispose();
  });

  testWidgets('a failed change stays on the sheet', (tester) async {
    final gateway = _Gateway()
      ..devices = [_listed([])]
      ..refuse = 'Device access change cancelled.';
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    await _open(tester);
    await _tapIn(tester, 'Can control agents');
    await _tapIn(tester, 'Save access');
    expect(gateway.calls, ['control true']);
    expect(_in(_sheet, 'Device access change cancelled.'), findsOneWidget);
    // Only there, not on the page too.
    expect(controllerOf(tester).error, isNull);

    gateway.refuse = null;
    await _noted(tester, 'Save access', 'Truck: can control agents.');
    expect(gateway.calls, ['control true', 'control true']);
    await gateway.dispose();
  });

  testWidgets('a manager is set to either lesser access with one save', (
    tester,
  ) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    for (final roles in [
      ['control', 'manage'],
      ['manage'],
    ]) {
      for (final (access, call) in [
        ('View only', 'control false'),
        ('Can control agents', 'control true'),
      ]) {
        gateway
          ..calls.clear()
          ..devices = [_listed(roles)]
          ..emit();
        await tester.pumpAndSettle();
        expect(_in(_row, 'Manager'), findsOneWidget);
        await _open(tester);
        await _tapIn(tester, access);
        await _noted(tester, 'Save access', 'Truck: ${access.toLowerCase()}.');
        expect(gateway.calls, [call]);
      }
    }
    await gateway.dispose();
  });

  for (final (platform, button) in [
    (TargetPlatform.android, 'Remove with fingerprint'),
    (TargetPlatform.iOS, 'Remove with Face ID'),
  ]) {
    testWidgets('removing a device asks first ($platform)', (tester) async {
      final gateway = _Gateway()
        ..devices = [
          _listed(['control']),
        ];
      await launch(tester, gateway, 'account');
      await openSecurity(tester);
      Future<void> ask() async {
        await _open(tester);
        await _tapIn(tester, 'Remove device');
        expect(_in(_sheet, 'Remove Truck?'), findsOneWidget);
        expect(_in(_sheet, 'Save access'), findsNothing);
      }

      // Only a manager pairs hosts.
      final warning = find.descendant(
        of: _sheet,
        matching: find.textContaining(
          'Hosts paired on it get no updates until you pair them again.',
        ),
      );
      await ask();
      expect(warning, findsNothing);
      await _tapIn(tester, 'Cancel');
      expect(_sheet, findsNothing);
      expect(gateway.calls, isEmpty);

      gateway
        ..devices = [
          _listed(['control', 'manage']),
        ]
        ..emit();
      await tester.pumpAndSettle();
      await ask();
      expect(warning, findsOneWidget);
      await _tapIn(tester, 'Cancel');

      await ask();
      gateway.refuse = 'Device access change cancelled.';
      await _tapIn(tester, button);
      expect(_in(_sheet, 'Device access change cancelled.'), findsOneWidget);
      gateway.refuse = null;
      await _noted(tester, button, 'Truck removed.');
      expect(gateway.calls, ['remove $_mac', 'remove $_mac']);
      await gateway.dispose();
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('a device changed elsewhere closes its sheet unsaved', (
    tester,
  ) async {
    final gateway = _Gateway()..devices = [_listed([])];
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    await _open(tester);
    await _tapIn(tester, 'Can control agents');
    gateway
      ..devices = [
        _listed(['control', 'manage']),
      ]
      ..emit();
    await tester.pumpAndSettle();
    await _noted(tester, 'Save access', changedElsewhere);
    expect(gateway.calls, isEmpty);
    await gateway.dispose();
  });

  testWidgets('a row says what Station said of the device, or nothing', (
    tester,
  ) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    final line = find.descendant(
      of: _row,
      matching: find.textContaining(RegExp('Online|Last seen')),
    );
    for (final (past, shown) in [
      (const Duration(seconds: 20), 'just now'),
      (const Duration(minutes: 1), '1 minute ago'),
      (const Duration(hours: 6, minutes: 30), '6 hours ago'),
      (const Duration(days: 40), '40 days ago'),
    ]) {
      gateway
        ..devices = [_listed([], lastSeen: DateTime.now().subtract(past))]
        ..emit();
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(line)
            .textSpan!
            .toPlainText(includePlaceholders: false),
        'Last seen $shown',
      );
    }
    gateway
      ..devices = [_listed([])]
      ..emit();
    await tester.pumpAndSettle();
    expect(line, findsNothing);
    await gateway.dispose();
  });

  test('a device takes Station’s word only when it reads', () {
    TrustedDevice read(Map<String, Object?> said) => TrustedDevice.fromJson({
      'genesis': '1' * 64,
      'head': '2' * 64,
      'device': _mac,
      'roles': ['view'],
      ...said,
    });
    final device = read({'online': true, 'lastSeen': 1_800_000_000});
    expect(device.online, isTrue);
    expect(device.lastSeen, DateTime.utc(2027, 1, 15, 8));
    for (final said in <Map<String, Object?>>[
      {},
      {'online': 'yes', 'lastSeen': '1800000000'},
      {'lastSeen': 0},
      {'lastSeen': 9007199254740991},
    ]) {
      expect(read(said).online, isFalse, reason: '$said');
      expect(read(said).lastSeen, isNull, reason: '$said');
    }
  });

  testWidgets('Add a device opens the invitation', (tester) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    await openSecurity(tester);
    await tester.tap(find.text('Add a device'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['invite']);
    await gateway.dispose();
  });

  testWidgets('This Phone says what it asks for and what runs by itself', (
    tester,
  ) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    await openSecurity(tester, SecurityTab.thisPhone);
    expect(find.text('Fingerprint'), findsOneWidget);
    expect(find.text('Device checks'), findsOneWidget);
    final pills = [
      for (final pill in tester.widgetList<AccountPill>(
        find.byType(AccountPill),
      ))
        pill.text,
    ];
    expect(pills, ['Manager', 'Verified', 'Always', 'On']);
    final right = tester.getRect(find.text('Verified')).right;
    for (final pill in pills) {
      expect(tester.getRect(find.text(pill)).right, closeTo(right, .1));
    }
    await gateway.dispose();
  });

  testWidgets('the iPhone names Face ID', (tester) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'account');
    await openSecurity(tester, SecurityTab.thisPhone);
    expect(find.text('Face ID'), findsOneWidget);
    expect(find.text('Device checks'), findsOneWidget);
    await gateway.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('the card fits a small phone with large text', (tester) async {
    final gateway = _Gateway()
      ..devices = [
        _listed(
          ['control'],
          name: 'A Mac with quite a long name',
          lastSeen: DateTime.now().subtract(const Duration(hours: 6)),
        ),
      ];
    await launch(
      tester,
      gateway,
      'account',
      size: const Size(320, 640),
      scale: 2,
    );
    // The app's header, whose letters are wider in the tests' font.
    tester.takeException();
    await openSecurity(tester);
    await tester.ensureVisible(_row);
    await tester.pumpAndSettle();
    await _open(tester);
    expect(tester.takeException(), isNull);
    await gateway.dispose();
  });

  testWidgets('what Station says later keeps every row where it was', (
    tester,
  ) async {
    final gateway = _Gateway()
      ..devices = [_listed([], name: ''), _listed([], id: _device, name: '')];
    // Large text, so the rows are taller than a row's smallest height.
    await launch(tester, gateway, 'account', scale: 1.2);
    await openSecurity(tester);
    final first = find.byKey(const ValueKey('device-$_mac'));
    final second = find.byKey(const ValueKey('device-$_device'));
    // Without a name the row shows the ID, on one line however long it is.
    expect(_in(first, _mac), findsOneWidget);
    expect(tester.getSize(first).height, greaterThan(60));
    expect(tester.getSize(first).height, tester.getSize(second).height);
    final before = (tester.getRect(first), tester.getRect(second));

    gateway
      ..devices = [
        _listed([], online: true),
        _listed([], id: _device, name: ''),
      ]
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
    final mine = find.byKey(const ValueKey('device-this-phone'));
    expect(_in(mine, 'Manager'), findsOneWidget);
    expect(
      find.descendant(of: mine, matching: find.textContaining('This phone')),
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

    // Once a manager approved, the keys come without a tap.
    gateway
      ..approved = true
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('Waiting for the account keys'), findsOneWidget);
    expect(find.text(managerKeysWaitingHelp), findsOneWidget);
    await tester.tap(find.text('Ask again'));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['ask', 'ask']);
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
