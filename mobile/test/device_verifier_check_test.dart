import 'dart:async';

import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch;

const unreachable = "Can't reach the Station. Check the connection.";
const changed =
    'The device or account changed. Reopen this check from Account.';

/// Native check results in order; a [GatewayFailure] is thrown.
class VerifierGateway extends ManagerGateway {
  final begins = <Object>[];
  final polls = <Object>[];
  final calls = <String>[];
  int runs = 0;

  /// While set, an open waits for it.
  Completer<void>? hold;

  @override
  Future<DeviceVerifierCheck> beginVerifierCheck(
    String context,
    String account,
  ) async {
    calls.add('begin');
    await hold?.future;
    final next = begins.isEmpty ? null : begins.removeAt(0);
    if (next is GatewayFailure) throw next;
    return DeviceVerifierCheck(
      'run-${++runs}',
      'preview-device',
      'phone',
      'process-1',
      3,
    );
  }

  @override
  Future<int> pollVerifierCheck(
    String context,
    String account,
    String id,
  ) async {
    calls.add('poll $id');
    final next = polls.isEmpty ? 0 : polls.removeAt(0);
    if (next is GatewayFailure) throw next;
    return next as int;
  }

  @override
  Future<void> endVerifierCheck(String id) async => calls.add('end $id');
}

Future<VerifierGateway> openCheck(
  WidgetTester tester, {
  List<Object> begins = const [],
  List<Object> polls = const [],
}) async {
  final gateway = VerifierGateway()
    ..begins.addAll(begins)
    ..polls.addAll(polls);
  await launch(tester, gateway, 'device-compatibility');
  await tester.tap(find.text('Device compatibility'));
  await tester.pumpAndSettle();
  return gateway;
}

Future<void> background(WidgetTester tester) async {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
  await tester.pump();
}

Future<void> foreground(WidgetTester tester) async {
  for (final state in [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
  await tester.pump();
}

void main() {
  testWidgets('a failed open shows why and retries', (tester) async {
    final gateway = await openCheck(
      tester,
      begins: [const GatewayFailure('verifier_unavailable', unreachable)],
    );
    expect(find.text('$unreachable Retrying…'), findsOneWidget);
    expect(gateway.calls, ['begin']);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(gateway.calls, ['begin', 'begin', 'poll run-1']);
    expect(find.text('Waiting for a manager request.'), findsOneWidget);
    expect(find.text('process-1'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a failed poll shows the native reason', (tester) async {
    final gateway = await openCheck(
      tester,
      polls: [const GatewayFailure('verifier_unavailable', unreachable), 1],
    );
    expect(find.text('$unreachable Retrying…'), findsOneWidget);
    expect(find.text('process-1'), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('Answered 1 compatibility request.'), findsOneWidget);
    expect(gateway.calls, ['begin', 'poll run-1', 'poll run-1']);
    await gateway.dispose();
  });

  testWidgets('leaving the app pauses the check and returning reopens it', (
    tester,
  ) async {
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    final gateway = await openCheck(tester);
    expect(gateway.calls, ['begin', 'poll run-1']);

    await background(tester);
    expect(gateway.calls, ['begin', 'poll run-1', 'end run-1']);
    await tester.pump(const Duration(seconds: 20));
    expect(gateway.calls, hasLength(3));

    gateway.hold = Completer();
    await foreground(tester);
    expect(find.text('Reopening the check…'), findsOneWidget);
    expect(find.text('process-1'), findsOneWidget);
    gateway.hold!.complete();
    await tester.pumpAndSettle();
    expect(gateway.calls.skip(3), ['begin', 'poll run-2']);
    expect(find.text('Waiting for a manager request.'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a reloading device list keeps the check', (tester) async {
    final gateway = await openCheck(tester);
    gateway
      ..deviceId = ''
      ..access = DeviceAccess.unavailable
      ..emit();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    expect(gateway.calls, ['begin', 'poll run-1', 'poll run-1']);
    expect(find.text('Waiting for a manager request.'), findsOneWidget);
    await gateway.dispose();
  });

  for (final (name, change) in [
    ('account', (VerifierGateway gateway) => gateway.accountId = 'other'),
    ('device', (VerifierGateway gateway) => gateway.deviceId = 'other'),
    (
      'access',
      (VerifierGateway gateway) => gateway.access = DeviceAccess.revoked,
    ),
  ]) {
    testWidgets('a changed $name closes the check for good', (tester) async {
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );
      final gateway = await openCheck(tester);
      change(gateway);
      gateway.emit();
      await tester.pumpAndSettle();
      expect(find.text(changed), findsOneWidget);
      expect(find.text('process-1'), findsNothing);
      expect(gateway.calls, ['begin', 'poll run-1', 'end run-1']);

      await background(tester);
      await foreground(tester);
      await tester.pump(const Duration(seconds: 20));
      expect(gateway.calls, hasLength(3));
      expect(find.text(changed), findsOneWidget);
      await gateway.dispose();
    });
  }

  testWidgets('a native context change closes the check for good', (
    tester,
  ) async {
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    const message =
        'The device or list changed. Reopen the check from Account.';
    final gateway = await openCheck(
      tester,
      polls: [const GatewayFailure('context_changed', message)],
    );
    expect(find.text(message), findsOneWidget);
    await background(tester);
    await foreground(tester);
    await tester.pump(const Duration(seconds: 20));
    expect(gateway.calls, ['begin', 'poll run-1', 'end run-1']);
    await gateway.dispose();
  });
}
