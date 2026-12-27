import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart'
    show ManagerGateway, launch, openSecurity, securityRow, tapTab;

const _kid = '0a1b2c3d';
const _rotated = 'ffee0011';
const _stale = 'The key changed. Save the new one.';

/// A manager phone whose account key native reports as [keyStatus].
class _KeyGateway extends ManagerGateway {
  KeyStatus? keyStatus = const KeyStatus(KeyStatusState.on, kid: _kid);
  bool recoveryKeyStale = false;
  final shown = <(String, String, String, String)>[];

  @override
  WorkspaceSnapshot state() {
    final base = super.state();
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
      managesDeviceList: base.managesDeviceList,
      trustedDevices: base.trustedDevices,
      hosts: base.hosts,
      agents: base.agents,
      keyStatus: keyStatus,
      recoveryKeyStale: recoveryKeyStale,
    );
  }

  @override
  Future<void> showEncryptionRecoveryKey(
    String context,
    String account,
    String genesis,
    String kid,
  ) async => shown.add((context, account, genesis, kid));

  final changed = <(String, String)>[];

  @override
  Future<void> changeAccountKey(String context, String account) async {
    changed.add((context, account));
    keyStatus = const KeyStatus(
      KeyStatusState.rotating,
      kid: _rotated,
      hostsOn: 0,
      hosts: 1,
    );
    revision++;
  }

  final deleted = <(String, String, int)>[];

  @override
  Future<void> deleteUnreadableRows(
    String context,
    String kid,
    int count,
  ) async {
    deleted.add((context, kid, count));
    final key = keyStatus!;
    keyStatus = KeyStatus(
      key.state,
      kid: key.kid,
      hostsOn: key.hostsOn,
      hosts: key.hosts,
    );
    // Native's book changed: the next read is a new revision.
    revision++;
  }
}

const _rowsLeft = KeyStatus(
  KeyStatusState.rotating,
  kid: _rotated,
  hostsOn: 0,
  hosts: 1,
  rowsLeft: 37,
);

final _statusTile = find.byKey(const ValueKey('account-key-status'));
final _showTile = find.byKey(const ValueKey('show-encryption-recovery-key'));
final _showButton = find.descendant(
  of: _showTile,
  matching: find.widgetWithText(TextButton, 'Show'),
);
final _staleNote = find.byKey(const ValueKey('recovery-key-stale'));
final _deleteTile = find.byKey(const ValueKey('delete-unreadable-rows'));
final _changeTile = find.byKey(const ValueKey('change-account-key'));
final _changeButton = find.descendant(
  of: _changeTile,
  matching: find.widgetWithText(TextButton, 'Change'),
);

Future<void> _show(
  WidgetTester tester,
  _KeyGateway gateway, {
  KeyStatus? status,
  bool stale = false,
}) async {
  gateway
    ..keyStatus = status
    ..recoveryKeyStale = stale
    ..emit();
  await tester.pumpAndSettle();
}

void main() {
  const statuses = [
    KeyStatus(KeyStatusState.none),
    KeyStatus(KeyStatusState.on, kid: _kid),
    KeyStatus(KeyStatusState.rotating, kid: _rotated, hostsOn: 1, hosts: 3),
    KeyStatus(KeyStatusState.rotationDue),
    KeyStatus(KeyStatusState.rotationDue, kid: _kid),
    KeyStatus(KeyStatusState.waitingForKeys, kid: _kid),
    KeyStatus(KeyStatusState.failed, reason: 'Station refused the change.'),
    KeyStatus(
      KeyStatusState.failed,
      kid: _kid,
      reason: 'This phone doesn\'t have every account key.',
    ),
    KeyStatus(KeyStatusState.unavailable),
  ];

  testWidgets('Encryption shows the key status and nothing to turn on', (
    tester,
  ) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await openSecurity(tester, SecurityTab.encryption);
    for (final status in statuses) {
      await _show(tester, gateway, status: status);
      await tester.ensureVisible(_statusTile);
      expect(
        find.descendant(of: _statusTile, matching: find.text(status.line(2))),
        findsOneWidget,
        reason: status.text,
      );
      final tile = tester.widget<ListTile>(_statusTile);
      expect(tile.onTap, isNull);
      expect(tile.trailing, isNull);
      await tester.tap(_statusTile);
      await tester.pumpAndSettle();
      expect(gateway.shown, isEmpty);
      expect(gateway.actions, isEmpty);
      expect(_statusTile, findsOneWidget);
    }

    await _show(tester, gateway);
    expect(find.text('Account key'), findsNothing);
    expect(_showTile, findsNothing);
  });

  testWidgets('a manager changes a settled key, and only a settled one', (
    tester,
  ) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await openSecurity(tester, SecurityTab.encryption);
    for (final status in statuses) {
      await _show(tester, gateway, status: status);
      expect(_changeTile, findsOneWidget, reason: status.text);
      expect(
        _changeButton,
        status.state == KeyStatusState.on ? findsOneWidget : findsNothing,
        reason: status.text,
      );
    }
    gateway.managesList = false;
    await _show(tester, gateway, status: statuses[1]);
    expect(_changeTile, findsNothing);

    gateway.managesList = true;
    await _show(tester, gateway, status: statuses[1]);
    expect(
      find.descendant(
        of: _changeTile,
        matching: find.text(
          'This happens by itself when you remove a device or host.',
        ),
      ),
      findsOneWidget,
    );
    await tester.ensureVisible(_changeButton);
    await tester.tap(_changeButton);
    await tester.pumpAndSettle();
    expect(gateway.changed, [('preview-0', 'preview-account')]);
    // The change is in progress: the status says so and the button is gone.
    expect(
      find.descendant(
        of: _statusTile,
        matching: find.text(
          'Changing to key $_rotated. 0 of 1 host uses it so far.',
        ),
      ),
      findsOneWidget,
    );
    expect(_changeTile, findsOneWidget);
    expect(_changeButton, findsNothing);
  });

  testWidgets('the recovery key opens only with a key, by its kid', (
    tester,
  ) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await openSecurity(tester, SecurityTab.recovery);
    for (final status in statuses) {
      await _show(tester, gateway, status: status);
      expect(
        _showTile,
        status.kid == null ? findsNothing : findsOneWidget,
        reason: status.text,
      );
    }

    await _show(
      tester,
      gateway,
      status: const KeyStatus(
        KeyStatusState.rotating,
        kid: _rotated,
        hostsOn: 0,
        hosts: 1,
      ),
    );
    await tester.ensureVisible(_showButton);
    await tester.tap(_showButton);
    await tester.pumpAndSettle();
    expect(gateway.shown, [
      ('preview-0', 'preview-account', '1' * 64, _rotated),
    ]);

    gateway.managesList = false;
    await _show(tester, gateway, status: statuses[1]);
    expect(_showTile, findsNothing);
  });

  testWidgets('the stale note shows only after a rotation changed the key', (
    tester,
  ) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await openSecurity(tester, SecurityTab.recovery);
    await tester.ensureVisible(_showTile);
    expect(_staleNote, findsNothing);
    expect(
      find.text('Opens your encrypted memory, vaults and skills'),
      findsOneWidget,
    );

    await _show(tester, gateway, status: statuses[1], stale: true);
    expect(
      find.descendant(of: _showTile, matching: find.text(_stale)),
      findsOneWidget,
    );
    expect(
      find.text('Opens your encrypted memory, vaults and skills'),
      findsNothing,
    );

    await _show(tester, gateway, status: statuses[1]);
    expect(find.text(_stale), findsNothing);

    // No recovery key to show, so no note about it either.
    await _show(
      tester,
      gateway,
      status: const KeyStatus(KeyStatusState.rotationDue),
      stale: true,
    );
    expect(find.text(_stale), findsNothing);
  });

  testWidgets('Account says to save a key that changed', (tester) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await tapTab(tester, 'Account');
    final hint = find.descendant(
      of: securityRow,
      matching: find.text('Save new key'),
    );
    expect(hint, findsNothing);
    await _show(tester, gateway, status: statuses[1], stale: true);
    expect(hint, findsOneWidget);
  });

  testWidgets('Delete unreadable items shows only for some, on a manager', (
    tester,
  ) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await openSecurity(tester, SecurityTab.encryption);
    for (final status in statuses) {
      await _show(tester, gateway, status: status);
      expect(_deleteTile, findsNothing, reason: status.text);
    }
    await _show(tester, gateway, status: _rowsLeft);
    expect(_deleteTile, findsOneWidget);
    expect(
      find.text(
        "Changing to key $_rotated. 0 of 1 host uses it so far. 37 unreadable items can't move to the new key.",
      ),
      findsOneWidget,
    );
    gateway.managesList = false;
    await _show(tester, gateway, status: _rowsLeft);
    expect(_deleteTile, findsNothing);
  });

  testWidgets('Cancel keeps the items; Delete passes the kid and the count', (
    tester,
  ) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await openSecurity(tester, SecurityTab.encryption);
    await _show(tester, gateway, status: _rowsLeft);
    await tester.ensureVisible(_deleteTile);
    await tester.tap(_deleteTile);
    await tester.pumpAndSettle();
    expect(find.text('Delete 37 unreadable items?'), findsOneWidget);
    expect(find.textContaining("This phone can't show which"), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Delete 37 unreadable items?'), findsNothing);
    expect(gateway.deleted, isEmpty);
    expect(_deleteTile, findsOneWidget);

    await tester.tap(_deleteTile);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(gateway.deleted, [('preview-0', _rotated, 37)]);
    expect(gateway.shown, isEmpty);
    // The status reads again: none is left.
    expect(_deleteTile, findsNothing);
    expect(
      find.text('Changing to key $_rotated. 0 of 1 host uses it so far.'),
      findsOneWidget,
    );
  });

  testWidgets('one item reads as one', (tester) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await openSecurity(tester, SecurityTab.encryption);
    await _show(
      tester,
      gateway,
      status: const KeyStatus(
        KeyStatusState.rotating,
        kid: _rotated,
        hostsOn: 0,
        hosts: 1,
        rowsLeft: 1,
      ),
    );
    await tester.ensureVisible(_deleteTile);
    await tester.tap(_deleteTile);
    await tester.pumpAndSettle();
    expect(find.text('Delete 1 unreadable item?'), findsOneWidget);
  });

  group('deleteUnreadableRows', () {
    late _KeyGateway gateway;
    late WorkspaceController controller;
    setUp(() async {
      gateway = _KeyGateway()..keyStatus = _rowsLeft;
      controller = WorkspaceController(gateway);
      await controller.start();
    });
    tearDown(() async {
      controller.dispose();
      await gateway.dispose();
    });

    test('refuses when the key or the count changed since review', () async {
      final reviewed = controller.snapshot!;
      for (final (status, manages) in [
        (const KeyStatus(KeyStatusState.on, kid: _rotated), true),
        (
          const KeyStatus(
            KeyStatusState.rotating,
            kid: _rotated,
            hostsOn: 0,
            hosts: 1,
            rowsLeft: 38,
          ),
          true,
        ),
        (_rowsLeft, false),
      ]) {
        gateway
          ..keyStatus = status
          ..managesList = manages
          ..emit();
        await pumpEventQueue();
        await controller.deleteUnreadableRows(reviewed);
      }
      expect(gateway.deleted, isEmpty);

      gateway
        ..managesList = true
        ..emit();
      await pumpEventQueue();
      await controller.deleteUnreadableRows(reviewed);
      expect(gateway.deleted, [('preview-0', _rotated, 37)]);
      expect(controller.snapshot!.keyStatus!.rowsLeft, 0);
    });
  });

  group('changeAccountKey', () {
    late _KeyGateway gateway;
    late WorkspaceController controller;
    setUp(() async {
      gateway = _KeyGateway();
      controller = WorkspaceController(gateway);
      await controller.start();
    });
    tearDown(() async {
      controller.dispose();
      await gateway.dispose();
    });

    test(
      'refuses when the key changed since review, or isn’t settled',
      () async {
        final reviewed = controller.snapshot!;
        for (final status in const [
          KeyStatus(KeyStatusState.on, kid: _rotated),
          KeyStatus(KeyStatusState.rotationDue, kid: _kid),
          KeyStatus(KeyStatusState.rotating, kid: _kid, hostsOn: 0, hosts: 1),
        ]) {
          gateway
            ..keyStatus = status
            ..emit();
          await pumpEventQueue();
          await controller.changeAccountKey(reviewed);
        }
        gateway
          ..keyStatus = const KeyStatus(KeyStatusState.on, kid: _kid)
          ..managesList = false
          ..emit();
        await pumpEventQueue();
        await controller.changeAccountKey(reviewed);
        expect(gateway.changed, isEmpty);

        gateway
          ..managesList = true
          ..emit();
        await pumpEventQueue();
        await controller.changeAccountKey(reviewed);
        expect(gateway.changed, [('preview-0', 'preview-account')]);
        expect(controller.snapshot!.keyStatus!.state, KeyStatusState.rotating);
        expect(controller.error, isNull);
      },
    );
  });

  group('showEncryptionRecoveryKey', () {
    late _KeyGateway gateway;
    late WorkspaceController controller;
    setUp(() async {
      gateway = _KeyGateway();
      controller = WorkspaceController(gateway);
      await controller.start();
    });
    tearDown(() async {
      controller.dispose();
      await gateway.dispose();
    });

    Future<void> change(KeyStatus? status) async {
      gateway
        ..keyStatus = status
        ..emit();
      await pumpEventQueue();
    }

    test('passes the kid the owner reviewed', () async {
      await controller.showEncryptionRecoveryKey(controller.snapshot!);
      expect(gateway.shown, [('preview-0', 'preview-account', '1' * 64, _kid)]);
    });

    test('refuses when the key changed between review and tap', () async {
      final reviewed = controller.snapshot!;
      await change(
        const KeyStatus(
          KeyStatusState.rotating,
          kid: _rotated,
          hostsOn: 0,
          hosts: 2,
        ),
      );
      await controller.showEncryptionRecoveryKey(reviewed);
      expect(gateway.shown, isEmpty);

      final rotating = controller.snapshot!;
      await change(const KeyStatus(KeyStatusState.rotationDue));
      await controller.showEncryptionRecoveryKey(rotating);
      expect(gateway.shown, isEmpty);

      await change(const KeyStatus(KeyStatusState.on, kid: _rotated));
      await controller.showEncryptionRecoveryKey(rotating);
      expect(gateway.shown.single.$4, _rotated);
    });

    test('refuses without a key or off the manager', () async {
      await change(const KeyStatus(KeyStatusState.rotationDue));
      await controller.showEncryptionRecoveryKey(controller.snapshot!);
      await change(null);
      await controller.showEncryptionRecoveryKey(controller.snapshot!);
      gateway.managesList = false;
      await change(const KeyStatus(KeyStatusState.on, kid: _kid));
      await controller.showEncryptionRecoveryKey(controller.snapshot!);
      expect(gateway.shown, isEmpty);
    });
  });
}
