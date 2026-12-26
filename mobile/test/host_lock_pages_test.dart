import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/gateway.dart' show GatewayFailure;
import 'package:astation_mobile/src/host_lock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch, tapTab, waiting;

const _genie = 'genie-preview';
const _studio = 'studio-preview';
const _tall = Size(402, 2400);

HostLock _lock(HostLockMode state, HostLockCause cause) => HostLock(
  state: HostLockState(
    state: state,
    since: DateTime.utc(2026, 12, 24, 9),
    cause: cause,
  ),
);
final _unlocked = _lock(HostLockMode.unlocked, HostLockCause.grant);
final _locked = _lock(HostLockMode.locked, HostLockCause.manager);

/// Counts the reads of each lock, and removes hosts.
class _Gateway extends ManagerGateway {
  final reads = <String>[];

  /// The hosts whose removal was asked for.
  final removals = <String>[];

  /// Why a removal fails, and whether the host is off the list all the same.
  GatewayFailure? removeFailure;
  bool removedAnyway = false;

  @override
  Future<HostLock> hostLock(String context, String account, String host) {
    reads.add(host);
    return super.hostLock(context, account, host);
  }

  @override
  Future<void> removeHost(
    String context,
    String account,
    String genesis,
    String head,
    String host,
    int trust,
  ) async {
    removals.add(host);
    revision++;
    if (removeFailure == null || removedAnyway) removed.add(host);
    if (removeFailure case final failure?) throw failure;
  }
}

/// The phone says a lock may have changed.
Future<void> _changed(
  WidgetTester tester,
  _Gateway gateway,
  Map<String, HostLock> locks,
) async {
  gateway
    ..hostLocks = {...gateway.hostLocks, ...locks}
    ..lockRevision += 1
    ..emit();
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) async {
  final button = find.byKey(ValueKey(key));
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

/// Taps [key] and stops while the note it brings shows.
Future<void> _noted(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(ValueKey(key)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Finder _status(String host, String text) => find.descendant(
  of: find.byKey(ValueKey('paired-host-status-$host')),
  matching: find.text(text),
);

Future<void> _close(WidgetTester tester, _Gateway gateway) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await gateway.dispose();
}

void main() {
  testWidgets('a request that comes while Chats is open shows a card', (
    tester,
  ) async {
    final gateway = _Gateway();
    await launch(tester, gateway, null, size: _tall);
    expect(gateway.reads, [_genie, _studio], reason: 'read once at first');
    expect(find.text('LOCKED HOSTS'), findsNothing);
    expect(find.text('No approvals waiting'), findsOneWidget);

    await _changed(tester, gateway, waiting);
    expect(gateway.reads, hasLength(4));
    expect(find.text('LOCKED HOSTS'), findsOneWidget);
    expect(find.text('Studio is locked'), findsOneWidget);
    expect(find.text('No approvals waiting'), findsNothing);

    // Another part of the page changed: nothing about a lock did.
    gateway.emit();
    await tester.pumpAndSettle();
    expect(gateway.reads, hasLength(4));

    await _tap(tester, 'locked-host-review-$_studio');
    await _tap(tester, 'sheet-save');
    expect(gateway.lockChanges.single.host, _studio);
    expect(gateway.lockChanges.single.reason, isNotNull);
    expect(find.text('LOCKED HOSTS'), findsNothing);
    expect(find.text('No approvals waiting'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _close(tester, gateway);
  });

  testWidgets('a request answered elsewhere leaves Chats', (tester) async {
    final gateway = _Gateway()..hostLocks = {...waiting};
    await launch(tester, gateway, null, size: _tall);
    expect(find.text('Studio is locked'), findsOneWidget);
    await _changed(tester, gateway, {_studio: _unlocked});
    expect(find.text('Studio is locked'), findsNothing);
    await _close(tester, gateway);
  });

  testWidgets('Paired hosts says Locked or Unlocked and has each choice', (
    tester,
  ) async {
    final gateway = _Gateway()..hostLocks = {_genie: _unlocked};
    await launch(tester, gateway, 'paired-hosts', size: _tall);
    expect(find.text('2 hosts'), findsOneWidget);
    expect(_status(_genie, 'Connected · Unlocked'), findsOneWidget);
    expect(_status(_studio, 'Offline'), findsOneWidget);

    await _changed(tester, gateway, {_genie: _locked});
    expect(_status(_genie, 'Connected · Locked'), findsOneWidget);

    await _tap(tester, 'host-options-$_genie');
    expect(find.byKey(const ValueKey('host-unlock')), findsOneWidget);
    expect(find.byKey(const ValueKey('host-lock')), findsNothing);
    await _tap(tester, 'host-automatic-change');
    await _tap(tester, 'host-options-$_studio');
    await _tap(tester, 'host-lock');
    await _tap(tester, 'sheet-save');
    expect(
      [for (final row in gateway.lockChanges) (row.host, row.reason)],
      [
        (_genie, 'Stop unlocking Genie by itself after a restart'),
        (_studio, null),
      ],
      reason: 'the check’s text goes along in case the core asks for one',
    );
    await _close(tester, gateway);
  });

  testWidgets('Remove host asks first', (tester) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'paired-hosts', size: _tall);
    await _tap(tester, 'host-options-$_studio');
    await _tap(tester, 'host-remove');
    expect(find.text('Remove Studio?'), findsOneWidget);
    expect(find.text(HostLockPage.removeText), findsOneWidget);
    expect(find.text('Remove with fingerprint'), findsOneWidget);
    expect(find.byKey(const ValueKey('host-certificates')), findsNothing);
    await _tap(tester, 'sheet-cancel');
    expect(gateway.removals, isEmpty);

    // It names the Agora projects the host could use.
    gateway.connections = const [
      AccountConnection(
        id: 'agora',
        source: 'Agora Console',
        service: 'Agora',
        only: {'a1', 'a2'},
        items: [
          ConnectionItem(
            id: 'a1',
            name: 'Astation dev',
            ref: 'Agora:Astation dev',
            places: [ConnectionPlace.global],
          ),
          ConnectionItem(
            id: 'a2',
            name: 'Playground',
            ref: 'Agora:Playground',
            places: [ConnectionPlace.host(_studio)],
          ),
        ],
      ),
    ];
    await _tap(tester, 'host-options-$_studio');
    await _tap(tester, 'host-remove');
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('host-certificates'))).data,
      'It could use Agora: Astation dev and Agora: Playground. If someone you '
      'don’t trust may have used this host while it was unlocked, also change '
      'the certificate in Agora Console.',
    );
    await _tap(tester, 'sheet-cancel');

    // It says so when they can't be read.
    gateway.connectionReadFailure = 'No connection.';
    await _tap(tester, 'host-options-$_studio');
    await _tap(tester, 'host-remove');
    expect(
      find.textContaining('Astation couldn’t check which Agora projects'),
      findsOneWidget,
    );
    await _tap(tester, 'sheet-cancel');

    await _tap(tester, 'host-options-$_studio');
    await _tap(tester, 'host-remove');
    await _noted(tester, 'sheet-save');
    expect(gateway.removals, [_studio]);
    expect(find.text('Studio removed.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('Remove Studio?'), findsNothing);
    expect(find.text('1 host'), findsOneWidget);
    await _close(tester, gateway);
  });

  testWidgets('a request’s Remove host asks the same', (tester) async {
    final gateway = _Gateway()..hostLocks = {...waiting};
    await launch(tester, gateway, null, size: _tall);
    await _tap(tester, 'locked-host-review-$_studio');
    await _tap(tester, 'host-unlock-remove');
    expect(gateway.removals, isEmpty);
    expect(find.text('Remove Studio?'), findsOneWidget);
    await _tap(tester, 'sheet-save');
    expect(gateway.removals, [_studio]);
    expect(find.text('LOCKED HOSTS'), findsNothing);
    expect(gateway.lockChanges, isEmpty);
    await _close(tester, gateway);
  });

  testWidgets('a removal that failed stays on the sheet', (tester) async {
    final gateway = _Gateway()
      ..removeFailure = const GatewayFailure('device_decision', 'Cancelled.');
    await launch(tester, gateway, 'paired-hosts', size: _tall);
    await _tap(tester, 'host-options-$_studio');
    await _tap(tester, 'host-remove');
    await _tap(tester, 'sheet-save');
    expect(find.byKey(const ValueKey('sheet-problem')), findsOneWidget);
    expect(find.text('Cancelled.'), findsOneWidget);

    // Off the list, but the credentials didn't follow: nothing to try again.
    gateway
      ..removeFailure = const GatewayFailure('credentials_unchanged', 'Partly.')
      ..removedAnyway = true;
    await _noted(tester, 'sheet-save');
    expect(find.text('Partly.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('Remove Studio?'), findsNothing);
    expect(gateway.removals, hasLength(2));
    await _close(tester, gateway);
  });

  testWidgets('a list that changed meanwhile closes the sheet', (tester) async {
    final gateway = _Gateway();
    await launch(tester, gateway, 'paired-hosts', size: _tall);
    await _tap(tester, 'host-options-$_studio');
    await _tap(tester, 'host-remove');
    // Another device removed it.
    gateway
      ..removed.add(_studio)
      ..emit();
    await tester.pumpAndSettle();
    await _noted(tester, 'sheet-save');
    expect(
      find.text('This changed on another device. Check it and try again.'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(gateway.removals, isEmpty);
    expect(find.text('Remove Studio?'), findsNothing);
    await _close(tester, gateway);
  });

  testWidgets('a device that isn’t a manager sees no lock', (tester) async {
    final gateway = _Gateway()
      ..managesList = false
      ..hostLocks = {...waiting, _genie: _unlocked};
    await launch(tester, gateway, null, size: _tall);
    await _changed(tester, gateway, waiting);
    expect(find.text('LOCKED HOSTS'), findsNothing);
    await tapTab(tester, 'Account');
    expect(find.text('Paired hosts'), findsNothing);
    expect(gateway.reads, isEmpty);

    // Made a manager while the app is open, and then not one again.
    gateway
      ..managesList = true
      ..emit();
    await tapTab(tester, 'Chats');
    expect(find.text('Studio is locked'), findsOneWidget);
    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('LOCKED HOSTS'), findsNothing);
    expect(tester.takeException(), isNull);
    await _close(tester, gateway);
  });

  testWidgets('coming back to the app reads the locks again', (tester) async {
    final gateway = _Gateway();
    await launch(tester, gateway, null, size: _tall);
    expect(gateway.reads, hasLength(2));
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    gateway.hostLocks = {...waiting};
    await tester.pump();
    expect(gateway.reads, hasLength(2));
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(gateway.reads, hasLength(4));
    expect(find.text('Studio is locked'), findsOneWidget);
    await _close(tester, gateway);
  });
}
