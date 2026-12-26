import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch, tapTab;

const _truck = 'Truck-1a2b3c4d';
const _genie = 'genie-preview';

const _project = AccountProject(
  id: 'p1',
  name: 'truck-genie',
  address: 'truck-genie',
  hosts: [_genie],
  messaging: false,
);

/// A manager's gateway whose next project change fails with [refusal].
class _Gateway extends ManagerGateway {
  GatewayFailure? refusal;

  @override
  Future<void> setAccountProject(
    String context,
    String account,
    AccountProject project,
    String reason,
    String revision,
  ) async {
    if (refusal case final failure?) {
      refusal = null;
      throw failure;
    }
    return super.setAccountProject(context, account, project, reason, revision);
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
  testWidgets('a paired host can go into a project', (tester) async {
    final gateway = _Gateway()
      ..pairedHost = _truck
      ..projects = [_project];
    await _pair(tester, gateway);
    expect(find.text('Add Truck to a project?'), findsOneWidget);
    expect(find.text(ProjectRules.hostsText), findsOneWidget);
    expect(find.text('Done'), findsOneWidget, reason: 'Not now is picked');

    await tester.tap(_key('pair-project-p1'));
    await tester.pumpAndSettle();
    // The projects changed since: the next try is based on what they are now.
    gateway
      ..refusal = const GatewayFailure(GatewayFailure.stale, 'Changed.')
      ..projects = [
        _project.copyWith(hosts: [_genie, 'studio-preview']),
      ];
    await tester.tap(find.text('Add with fingerprint'));
    await tester.pumpAndSettle();
    expect(find.textContaining('changed on another device'), findsOneWidget);
    await tester.tap(_save);
    await tester.pumpAndSettle();
    expect(gateway.projects.single.hosts, [_genie, 'studio-preview', _truck]);
    expect(gateway.projectReasons, ['Change the hosts in truck-genie']);
    expect(_save, findsNothing);
    await _close(tester, gateway);
  });

  testWidgets('Not now leaves it out of every project', (tester) async {
    final gateway = _Gateway()
      ..pairedHost = _truck
      ..projects = [_project];
    await _pair(tester, gateway);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(_save, findsNothing);
    expect(gateway.projectReasons, isEmpty);
    await _close(tester, gateway);
  });

  testWidgets('nothing is offered with no project, or no host paired', (
    tester,
  ) async {
    final empty = _Gateway()..pairedHost = _truck;
    await _pair(tester, empty);
    expect(empty.actions, ['pairHost']);
    expect(_save, findsNothing);
    await _close(tester, empty);

    final back = _Gateway()..projects = [_project];
    await _pair(tester, back);
    expect(back.actions, ['pairHost']);
    expect(_save, findsNothing);
    await _close(tester, back);
  });
}
