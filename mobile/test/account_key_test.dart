import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch, tapTab;

const _kid = '0a1b2c3d';
const _rotated = 'ffee0011';
const _stale =
    'The key changed. Your saved encryption recovery key is out of date. Show it to save the new one.';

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
}

final _statusTile = find.byKey(const ValueKey('account-key-status'));
final _showTile = find.byKey(const ValueKey('show-encryption-recovery-key'));
final _staleNote = find.byKey(const ValueKey('recovery-key-stale'));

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

  testWidgets('Account shows the key status and nothing to turn on', (
    tester,
  ) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await tapTab(tester, 'Account');
    for (final status in statuses) {
      await _show(tester, gateway, status: status);
      await tester.ensureVisible(_statusTile);
      expect(
        find.descendant(of: _statusTile, matching: find.text(status.text)),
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
    expect(find.text('Account data encryption'), findsNothing);
    expect(_showTile, findsNothing);
  });

  testWidgets('the recovery key opens only with a key, by its kid', (
    tester,
  ) async {
    final gateway = _KeyGateway();
    await launch(tester, gateway, null);
    await tapTab(tester, 'Account');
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
    await tester.ensureVisible(_showTile);
    await tester.tap(_showTile);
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
    await tapTab(tester, 'Account');
    await tester.ensureVisible(_showTile);
    expect(_staleNote, findsNothing);
    expect(find.text('Recovers encrypted Atem data'), findsOneWidget);

    await _show(tester, gateway, status: statuses[1], stale: true);
    expect(
      find.descendant(of: _showTile, matching: find.text(_stale)),
      findsOneWidget,
    );
    expect(find.text('Recovers encrypted Atem data'), findsNothing);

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
