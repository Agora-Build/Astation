import 'package:astation_mobile/src/account_group.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch, tapTab;

const _truck = 'Truck-1a2b3c4d';
const _genie = 'genie-preview';

const _group = AccountGroup(
  id: 'p1',
  name: 'truck-genie',
  address: 'truck-genie',
  hosts: [_genie],
  messaging: false,
);

/// A manager's gateway whose next group change fails with [refusal].
class _Gateway extends ManagerGateway {
  GatewayFailure? refusal;

  @override
  Future<void> setAccountGroup(
    String context,
    String account,
    AccountGroup group,
    String reason,
    String revision,
  ) async {
    if (refusal case final failure?) {
      refusal = null;
      throw failure;
    }
    return super.setAccountGroup(context, account, group, reason, revision);
  }
}

Finder _key(String key) => find.byKey(ValueKey(key));
final _save = _key('sheet-save');

/// Pairs Truck from Agents.
Future<void> _pair(WidgetTester tester, ManagerGateway gateway) async {
  gateway
    ..hostPairing = true
    ..extraHosts = const [
      HostSummary(
        id: _truck,
        name: 'Truck',
        platform: 'macOS',
        status: HostStatus.available,
      ),
    ];
  await launch(tester, gateway, null);
  await tapTab(tester, 'Agents');
  await tester.tap(_key('agents-pair'));
  await tester.pumpAndSettle();
}

Future<void> _close(WidgetTester tester, ManagerGateway gateway) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await gateway.dispose();
}

void main() {
  testWidgets('a paired host can go into a group', (tester) async {
    final gateway = _Gateway()
      ..pairedHost = _truck
      ..groups = [_group];
    await _pair(tester, gateway);
    expect(find.text('Add Truck to a group?'), findsOneWidget);
    expect(find.text(GroupRules.hostsText), findsOneWidget);
    expect(find.text('Done'), findsOneWidget, reason: 'Not now is picked');

    await tester.tap(_key('pair-group-p1'));
    await tester.pumpAndSettle();
    // The groups changed since: the next try is based on what they are now.
    gateway
      ..refusal = const GatewayFailure(GatewayFailure.stale, 'Changed.')
      ..groups = [
        _group.copyWith(hosts: [_genie, 'studio-preview']),
      ];
    await tester.tap(find.text('Add with fingerprint'));
    await tester.pumpAndSettle();
    expect(find.textContaining('changed on another device'), findsOneWidget);
    await tester.tap(_save);
    await tester.pumpAndSettle();
    expect(gateway.groups.single.hosts, [_genie, 'studio-preview', _truck]);
    expect(gateway.groupReasons, ['Change the hosts in truck-genie']);
    expect(_save, findsNothing);
    await _close(tester, gateway);
  });

  testWidgets('Not now leaves it out of every group', (tester) async {
    final gateway = _Gateway()
      ..pairedHost = _truck
      ..groups = [_group];
    await _pair(tester, gateway);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(_save, findsNothing);
    expect(gateway.groupReasons, isEmpty);
    await _close(tester, gateway);
  });

  testWidgets('nothing is offered with no group, or no host paired', (
    tester,
  ) async {
    final empty = _Gateway()..pairedHost = _truck;
    await _pair(tester, empty);
    expect(empty.actions, ['pairHost']);
    expect(_save, findsNothing);
    await _close(tester, empty);

    final back = _Gateway()..groups = [_group];
    await _pair(tester, back);
    expect(back.actions, ['pairHost']);
    expect(_save, findsNothing);
    await _close(tester, back);
  });
}
