import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_lifecycle_test.dart' show lifecycle;
import 'open_target_test.dart' show ManagerGateway, launch;
import 'support/preview_gateway.dart';

const connecting = 'atem-wait-22222222';
const failed = 'atem-fail-33333333';
const free = 'atem-free-44444444';
const studio = 'studio-preview';
const genie = 'genie-preview';

const others = [
  HostSummary(
    id: connecting,
    name: connecting,
    platform: 'Atem host',
    status: HostStatus.connecting,
    trustGeneration: 1,
  ),
  HostSummary(
    id: failed,
    name: failed,
    platform: 'Atem host',
    status: HostStatus.disconnected,
    trustGeneration: 1,
    connectionNotice: 'The host disconnected. Select the host to reconnect.',
  ),
  HostSummary(
    id: free,
    name: free,
    platform: 'Atem host',
    status: HostStatus.available,
    trustGeneration: 1,
  ),
];

/// The connecting spinner never settles, so these pump a fixed while.
Future<void> settle(WidgetTester tester) async {
  for (var frame = 0; frame < 10; frame++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<PreviewGateway> agents(
  WidgetTester tester, {
  List<HostSummary> hosts = others,
}) async {
  tester.view.physicalSize = const Size(402, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final gateway = PreviewGateway(signedIn: true)..extraHosts = hosts;
  await tester.pumpWidget(AstationApp(gateway: gateway));
  await settle(tester);
  // The launch connects what Station reaches; these tests count their own.
  gateway.connects.clear();
  await tester.tap(find.text('Agents').last);
  await settle(tester);
  return gateway;
}

Finder inHost(String id, Finder finder) =>
    find.descendant(of: find.byKey(ValueKey('host-$id')), matching: finder);

void main() {
  test('the five statuses read from the bridge by name, with their labels', () {
    HostSummary host(Object? status) => HostSummary.fromJson({
      'id': 'host-a',
      'name': 'host-a',
      'platform': 'Atem host',
      'status': ?status,
    });
    for (final status in HostStatus.values) {
      expect(host(status.name).status, status);
    }
    expect(HostStatus.values.map((status) => status.label), [
      'Connected',
      'Connecting…',
      'Disconnected',
      'Available',
      'Offline',
    ]);
    expect(HostStatus.values.where((status) => status.canConnect), [
      HostStatus.disconnected,
      HostStatus.available,
    ]);
    expect(host(null).status, isNull, reason: 'Station has not answered yet');
    for (final invalid in ['Connected', 'online', 'not connected', true]) {
      expect(() => host(invalid), throwsFormatException, reason: '$invalid');
    }
  });

  testWidgets('each host row shows its status, mark and what it can do', (
    tester,
  ) async {
    final gateway = await agents(tester);
    String detail(String id) =>
        tester.widget<Text>(find.byKey(ValueKey('host-detail-$id'))).data!;
    expect(detail(genie), 'Connected · 2 agents · Linux');
    expect(detail(connecting), 'Connecting…');
    expect(detail(failed), 'Disconnected');
    expect(detail(free), 'Available');
    expect(detail(studio), 'Offline · macOS');

    BoxDecoration dot(String id) =>
        tester
                .widget<DecoratedBox>(
                  find.descendant(
                    of: find.byKey(ValueKey('host-dot-$id')),
                    matching: find.byType(DecoratedBox),
                  ),
                )
                .decoration
            as BoxDecoration;
    expect(dot(genie).color, AppColors.live);
    expect(dot(failed).color, AppColors.amber);
    expect(dot(studio).color, AppColors.muted);
    expect(dot(free).color, Colors.white);
    expect(
      dot(free).border,
      Border.all(color: AppColors.live, width: 1.5),
      reason: 'a green outline shows on the near-white cards',
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('host-dot-$connecting')),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );

    // New agent connects first, so it is off only where no attempt can work.
    for (final id in [genie, connecting, failed, free, studio]) {
      final button = tester.widget<OutlinedButton>(
        inHost(id, find.widgetWithText(OutlinedButton, 'New agent')),
      );
      expect(button.onPressed == null, id == studio, reason: id);
    }
    expect(
      tester
          .getSemantics(find.byKey(const ValueKey('machine-atem-fail')))
          .label,
      contains('$failed, Disconnected'),
    );
    Color card(String machine) => tester
        .widget<QuietCard>(find.byKey(ValueKey('machine-$machine')))
        .color;
    expect(
      card('studio-preview'),
      AppColors.sage,
      reason: 'all its hosts offline',
    );
    expect(card('atem-free'), AppColors.surface);
    expect(gateway.connects, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a host Station has not answered for shows no status yet', (
    tester,
  ) async {
    const unknown = 'atem-new-55555555';
    final gateway = await agents(
      tester,
      hosts: [
        ...others,
        const HostSummary(
          id: unknown,
          name: unknown,
          platform: 'Atem host',
          status: null,
          trustGeneration: 1,
        ),
      ],
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('host-detail-$unknown')))
          .data,
      isEmpty,
      reason: 'no Offline before Station answers',
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('host-dot-$unknown')),
        matching: find.byType(DecoratedBox),
      ),
      findsNothing,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            inHost(unknown, find.widgetWithText(OutlinedButton, 'New agent')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester.getSemantics(find.byKey(const ValueKey('machine-atem-new'))).label,
      isNot(contains('Offline')),
    );

    await tester.tap(inHost(unknown, find.text('View agents')));
    await settle(tester);
    expect(find.byKey(const ValueKey('host-page-status')), findsNothing);
    expect(find.text('Connect to host'), findsNothing);
    expect(find.text('Retry'), findsNothing);
    expect(gateway.connects, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a host page offers Retry, Connect or nothing, by status', (
    tester,
  ) async {
    final gateway = await agents(tester);
    Future<void> open(String id) async {
      await tester.tap(inHost(id, find.text('View agents')));
      await settle(tester);
    }

    Future<void> back() async {
      await tester.tap(find.byKey(const ValueKey('all-machines')));
      await settle(tester);
    }

    Finder status(String label) => find.descendant(
      of: find.byKey(const ValueKey('host-page-status')),
      matching: find.text(label),
    );

    await open(failed);
    expect(status('Disconnected'), findsOneWidget);
    expect(
      find.text('The host disconnected. Select the host to reconnect.'),
      findsOneWidget,
    );
    expect(find.widgetWithText(TextButton, 'Retry'), findsOneWidget);
    expect(find.text('Connect to host'), findsNothing);
    expect(gateway.connects, [failed], reason: 'opening it retries');
    await tester.tap(find.widgetWithText(TextButton, 'Retry'));
    await settle(tester);
    expect(gateway.connects, [failed, failed]);
    await back();

    await open(free);
    expect(status('Available'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Connect to host'), findsOneWidget);
    expect(gateway.connects, [failed, failed, free]);
    await back();

    await open(studio);
    expect(status('Offline'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Connect to host'), findsNothing);
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'New agent'),
          )
          .onPressed,
      isNull,
    );
    expect(gateway.connects, [
      failed,
      failed,
      free,
    ], reason: 'an offline host opens without an attempt');
    await back();

    await open(connecting);
    expect(status('Connecting…'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Connect to host'), findsNothing);
    await back();

    await open(genie);
    expect(status('Connected'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Connect to host'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Paired hosts shows each status and taps only to connect', (
    tester,
  ) async {
    // A connecting host's spinner would never let the launch settle.
    final gateway = ManagerGateway()
      ..extraHosts = [
        for (final host in others)
          if (host.status != HostStatus.connecting) host,
      ];
    await launch(tester, gateway, 'paired-hosts', size: const Size(402, 2400));
    final context = gateway.state().context;
    expect(gateway.presenceWatches.last, (context, true));
    for (final (id, label) in [
      (genie, 'Connected'),
      (failed, 'Disconnected'),
      (free, 'Available'),
      (studio, 'Offline'),
    ]) {
      final row = find.byKey(ValueKey('paired-host-status-$id'));
      expect(
        find.descendant(of: row, matching: find.text(label)),
        findsOneWidget,
      );
      final tile = tester.widget<ListTile>(
        find.ancestor(of: row, matching: find.byType(ListTile)),
      );
      expect(tile.onTap != null, id == failed || id == free, reason: id);
    }
    await tester.tap(find.text('Paired hosts'));
    await tester.pumpAndSettle();
    expect(gateway.presenceWatches.last, (context, false));
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('Station is asked only while a host list shows in front', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    final context = gateway.state().context;
    expect(gateway.presenceWatches, isEmpty, reason: 'Chats lists no hosts');

    await tester.tap(find.text('Agents').last);
    await tester.pumpAndSettle();
    expect(gateway.presenceWatches, [(context, true)]);

    await lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    expect(gateway.presenceWatches, [
      (context, true),
    ], reason: 'a prompt over the app is still in front');

    await lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]);
    expect(gateway.presenceWatches.last, (context, false));
    await lifecycle(tester, [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    expect(gateway.presenceWatches.last, (context, true));

    // A native screen over the app hides the list.
    gateway
      ..nativeScreen = true
      ..emit();
    await tester.pumpAndSettle();
    expect(gateway.presenceWatches.last, (context, false));
    gateway
      ..nativeScreen = false
      ..emit();
    await tester.pumpAndSettle();
    expect(gateway.presenceWatches.last, (context, true));

    await tester.tap(find.text('Chats').last);
    await tester.pumpAndSettle();
    expect(gateway.presenceWatches.last, (context, false));
    final asked = gateway.presenceWatches.length;
    gateway.emit();
    await tester.pumpAndSettle();
    expect(gateway.presenceWatches, hasLength(asked), reason: 'only changes');
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  test('a new context asks again for a list still on screen', () async {
    final gateway = PreviewGateway(signedIn: true);
    final controller = WorkspaceController(gateway);
    await controller.start();
    controller.showHostList(true);
    final first = gateway.state().context;
    expect(gateway.presenceWatches, [(first, true)]);
    await controller.signOut();
    await gateway.signIn();
    await Future<void>.delayed(Duration.zero);
    final next = gateway.state().context;
    expect(next, isNot(first));
    expect(gateway.presenceWatches.last, (next, true));
    controller.showHostList(false);
    expect(gateway.presenceWatches.last, (next, false));
    controller.dispose();
    await gateway.dispose();
  });
}
