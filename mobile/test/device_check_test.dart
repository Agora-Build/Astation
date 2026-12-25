import 'dart:async';

import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, controllerOf, launch;

const unreachable = "Can't reach the Station. Check the connection.";

/// Native check results in order; a [GatewayFailure] is thrown.
class CheckGateway extends ManagerGateway {
  final begins = <Object>[];
  final polls = <Object>[];
  final calls = <String>[];
  int runs = 0;

  /// While set, a begin waits for it.
  Completer<void>? hold;

  @override
  Future<DeviceVerifierCheck> beginVerifierCheck(
    String context,
    String account,
  ) async {
    calls.add('begin $account');
    await hold?.future;
    final next = begins.isEmpty ? null : begins.removeAt(0);
    if (next is GatewayFailure) throw next;
    return DeviceVerifierCheck(
      'run-${++runs}',
      'preview-device',
      'app',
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

const tick = Duration(seconds: 4);
const started = ['begin preview-account', 'poll run-1'];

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

void restoreLifecycle(WidgetTester tester) => addTearDown(
  () =>
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
);

void main() {
  testWidgets('an enrolled phone answers from the first screen', (
    tester,
  ) async {
    final gateway = CheckGateway()..polls.addAll([0, 2]);
    await launch(tester, gateway, null);
    expect(gateway.calls, started);

    await tester.pump(tick);
    await tester.pump(tick);
    expect(gateway.calls, [...started, 'poll run-1', 'poll run-1']);
    expect(find.byType(AppBar), findsNothing);
    expect(controllerOf(tester).error, isNull);
    await gateway.dispose();
  });

  testWidgets('a failed call is tried again at the next tick, unseen', (
    tester,
  ) async {
    const failure = GatewayFailure('verifier_unavailable', unreachable);
    final gateway = CheckGateway()
      ..begins.add(failure)
      ..polls.addAll([
        failure,
        const GatewayFailure('context_changed', 'The list changed.'),
      ]);
    await launch(tester, gateway, null);
    expect(gateway.calls, ['begin preview-account']);

    // The open again, a failed answer on it, then the run ending natively.
    for (var ticks = 0; ticks < 3; ticks++) {
      await tester.pump(tick);
    }
    expect(gateway.calls.skip(1), [
      'begin preview-account',
      'poll run-1',
      'poll run-1',
      'begin preview-account',
      'poll run-2',
    ]);
    expect(controllerOf(tester).error, isNull);
    expect(find.textContaining(unreachable), findsNothing);
    expect(find.textContaining('The list changed.'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('leaving the app stops the answers, returning starts them', (
    tester,
  ) async {
    restoreLifecycle(tester);
    final gateway = CheckGateway();
    await launch(tester, gateway, null);
    await background(tester);
    expect(gateway.calls, [...started, 'end run-1']);
    await tester.pump(tick * 5);
    expect(gateway.calls, hasLength(3));

    await foreground(tester);
    await tester.pumpAndSettle();
    expect(gateway.calls.skip(3), ['begin preview-account', 'poll run-2']);
    await gateway.dispose();
  });

  testWidgets('a run that opens after the app left is ended', (tester) async {
    restoreLifecycle(tester);
    final gateway = CheckGateway()..hold = Completer();
    await launch(tester, gateway, null);
    await background(tester);
    gateway.hold!.complete();
    await tester.pump(tick * 2);
    expect(gateway.calls, ['begin preview-account', 'end run-1']);
    await gateway.dispose();
  });

  testWidgets('only an enrolled phone answers', (tester) async {
    final gateway = CheckGateway()..access = DeviceAccess.notEnrolled;
    await launch(tester, gateway, null);
    await tester.pump(tick * 2);
    expect(gateway.calls, isEmpty);

    gateway
      ..access = DeviceAccess.control
      ..emit();
    await tester.pumpAndSettle();
    expect(gateway.calls, started);

    gateway
      ..access = DeviceAccess.revoked
      ..emit();
    await tester.pumpAndSettle();
    await tester.pump(tick * 2);
    expect(gateway.calls, [...started, 'end run-1']);
    await gateway.dispose();
  });

  testWidgets('another account gets its own run, signing out ends it', (
    tester,
  ) async {
    final gateway = CheckGateway();
    await launch(tester, gateway, null);
    gateway
      ..accountId = 'other-account'
      ..emit();
    await tester.pumpAndSettle();
    expect(gateway.calls.skip(2), [
      'end run-1',
      'begin other-account',
      'poll run-2',
    ]);

    unawaited(controllerOf(tester).signOut());
    await tester.pumpAndSettle();
    await tester.pump(tick * 2);
    expect(gateway.calls.skip(5), ['end run-2']);
    await gateway.dispose();
  });
}
