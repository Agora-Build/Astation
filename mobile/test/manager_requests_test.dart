import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch, openSecurity;

final _id = 'A' * 43;
final _other = 'B' * 43;

class _ReviewGateway extends ManagerGateway {
  List<ManagerRequestNotice> notices = [];
  final reviews = <String>[];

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
      hosts: base.hosts,
      agents: base.agents,
      managerRequests: base.managesDeviceList ? notices : const [],
    );
  }

  @override
  Future<void> reviewManagerRequests(
    String context,
    String account, {
    required String request,
  }) async => reviews.add(request);
}

ManagerRequestNotice _notice(String id, String name) => ManagerRequestNotice(
  id,
  name,
  'astation-$name',
  DateTime.now().add(const Duration(minutes: 4)).toUtc(),
);

void main() {
  testWidgets('a due request shows on Home and opens the native reviewer', (
    tester,
  ) async {
    final gateway = _ReviewGateway()
      ..notices = [_notice(_id, 'Hai iPad'), _notice(_other, 'Hai Pixel')];
    await launch(tester, gateway, null);
    expect(find.text('MANAGER REQUESTS'), findsOneWidget);
    expect(find.text('Hai iPad'), findsOneWidget);
    expect(find.text('astation-Hai Pixel'), findsOneWidget);
    expect(find.text('No approvals waiting'), findsNothing);
    // A notice has no answer of its own: the only action is Review.
    expect(find.text('Approve'), findsNothing);
    await tester.ensureVisible(
      find.byKey(ValueKey('manager-request-review-$_other')),
    );
    await tester.tap(find.byKey(ValueKey('manager-request-review-$_other')));
    await tester.pumpAndSettle();
    expect(gateway.reviews, [_other]);

    // Decided elsewhere: native drops it, and its card closes.
    gateway
      ..notices = [_notice(_id, 'Hai iPad')]
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('Hai Pixel'), findsNothing);
    gateway
      ..notices = []
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('MANAGER REQUESTS'), findsNothing);
    expect(find.text('No approvals waiting'), findsOneWidget);
  });

  testWidgets('Devices shows a request only when a device asks a manager', (
    tester,
  ) async {
    final gateway = _ReviewGateway();
    await launch(tester, gateway, null);
    await openSecurity(tester);
    final card = find.byKey(ValueKey('manager-request-$_id'));
    expect(card, findsNothing);
    expect(find.text('Review Manager Requests'), findsNothing);

    gateway
      ..notices = [_notice(_id, 'Hai iPad')]
      ..emit();
    await tester.pumpAndSettle();
    expect(card, findsOneWidget);

    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    expect(card, findsNothing);
  });

  test('only a manager gets notices, each once with a request ID', () {
    Map<String, Object?> snapshot(
      List<Map<String, Object?>> requests, {
      bool manager = true,
    }) => {
      'bridgeVersion': 1,
      'context': 'context-1',
      'revision': 1,
      'environment': 'development',
      'account': {'id': 'account-1', 'name': 'Owner'},
      'access': 'control',
      'deviceName': 'This phone',
      'deviceId': 'astation-phone',
      'deviceListGenesis': 'a' * 64,
      'deviceListHead': 'b' * 64,
      'loginAvailable': true,
      'managesDeviceList': manager,
      'hosts': <Object?>[],
      'agents': <Object?>[],
      'approvals': <Object?>[],
      'profiles': <Object?>[],
      'conversations': <Object?>[],
      'rules': <Object?>[],
      'managerRequests': requests,
    };
    final row = {
      'id': _id,
      'name': 'Hai iPad',
      'device': 'astation-ipad',
      'expires': 1_800_000_000_000,
    };
    final parsed = WorkspaceSnapshot.fromJson(snapshot([row]));
    expect(parsed.managerRequests.single.name, 'Hai iPad');
    expect(
      parsed.managerRequests.single.expires,
      DateTime.fromMillisecondsSinceEpoch(1_800_000_000_000, isUtc: true),
    );
    for (final invalid in [
      snapshot([row], manager: false),
      snapshot([row, row]),
      snapshot([
        {...row, 'id': 'short'},
      ]),
      snapshot([
        {...row, 'name': 'x' * 81},
      ]),
      snapshot([
        {...row, 'expires': -1},
      ]),
    ]) {
      expect(
        () => WorkspaceSnapshot.fromJson(invalid),
        throwsFormatException,
        reason: '$invalid',
      );
    }
  });
}
