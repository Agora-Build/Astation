import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:astation_mobile/src/unlock_custody.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'models_test.dart' show workspace;
import 'support/preview_gateway.dart';

Future<PreviewGateway> pumpCustody(
  WidgetTester tester, {
  List<HostRemovalOffer> removals = const [],
  List<CustodyNotice> notices = const [],
  Size size = const Size(390, 844),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final gateway = PreviewGateway(signedIn: true)
    ..hostRemovals = removals
    ..custodyNotices = notices;
  await tester.pumpWidget(AstationApp(gateway: gateway));
  await tester.pumpAndSettle();
  return gateway;
}

void main() {
  testWidgets(
    'a removal that didn’t finish offers Retry, Cancel Removal and Later',
    (tester) async {
      final gateway = await pumpCustody(
        tester,
        size: const Size(390, 1600),
        removals: const [
          HostRemovalOffer(
            host: 'host-a',
            hostName: 'Studio',
            generation: 1,
            reason: 'Another account change is in progress.',
            canCancel: true,
          ),
          HostRemovalOffer(
            host: 'host-b',
            generation: 2,
            reason: 'The removal wasn’t confirmed.',
          ),
        ],
      );
      expect(
        find.text('Removing \u2068Studio\u2069 (host-a) didn’t finish'),
        findsOneWidget,
      );
      expect(find.text('Removing host-b didn’t finish'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('host-removal-cancel')),
        findsOneWidget,
        reason: 'only a saved removal can be cancelled',
      );
      await tester.tap(find.byKey(const ValueKey('host-removal-cancel')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('host-removal-retry')).first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('host-removal-later')).last);
      await tester.pumpAndSettle();
      expect(gateway.custodyCalls, [
        'cancel host-a',
        'retry host-a',
        'later host-b',
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
      await gateway.dispose();
    },
  );

  testWidgets('a custody notice is dismissed', (tester) async {
    final gateway = await pumpCustody(
      tester,
      notices: const [
        CustodyNotice(
          id: 'n-1',
          title: 'Can’t Check \u2068Studio\u2069 (host-a)’s Unlock',
          text: 'The key store is locked.',
        ),
      ],
    );
    expect(
      find.text('Can’t Check \u2068Studio\u2069 (host-a)’s Unlock'),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pumpAndSettle();
    expect(gateway.custodyCalls, ['dismiss n-1']);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  for (final scale in [1.0, 1.8]) {
    testWidgets('custody fits a small phone at text scale $scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final gateway = PreviewGateway(signedIn: true)
        ..hostRemovals = const [
          HostRemovalOffer(
            host: 'host-a',
            hostName: 'A long workstation name for the studio rack',
            generation: 1,
            reason: 'Another account change is in progress.',
            canCancel: true,
          ),
        ];
      final controller = WorkspaceController(gateway);
      await controller.start();
      await tester.pumpWidget(
        MaterialApp(
          theme: astationTheme(),
          home: MediaQuery(
            data: MediaQueryData(
              size: const Size(320, 568),
              textScaler: TextScaler.linear(scale),
            ),
            child: Scaffold(
              body: ListView(
                padding: const EdgeInsets.all(22),
                children: [UnlockCustody(controller: controller)],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('host-removal-later')),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      await gateway.dispose();
    });
  }

  group('the native custody state', () {
    test('reads the lock revision, removals and notices', () {
      final state = WorkspaceSnapshot.fromJson(
        workspace()
          ..['lockRevision'] = 7
          ..['hostRemovals'] = [
            {
              'host': 'host-a',
              'generation': 1,
              'reason': 'busy',
              'canCancel': true,
            },
          ]
          ..['custodyNotices'] = [
            {'id': 'n-1', 'title': 'Reset host-a', 'text': ''},
          ],
      );
      expect(state.lockRevision, 7);
      expect(state.hostRemovals.single.hostLabel, 'host-a');
      expect(state.hostRemovals.single.canCancel, isTrue);
      expect(state.custodyNotices.single.title, 'Reset host-a');
      expect(WorkspaceSnapshot.fromJson(workspace()).lockRevision, 0);
      expect(
        () => WorkspaceSnapshot.fromJson(workspace()..['lockRevision'] = 'x'),
        throwsFormatException,
      );
    });

    test('leaves custody out while the phone isn\'t enrolled', () {
      for (final access in ['unavailable', 'pending', 'revoked']) {
        final state = WorkspaceSnapshot.fromJson(
          workspace()
            ..['access'] = access
            ..['hosts'] = []
            ..['agents'] = []
            ..['hostRemovals'] = [
              {
                'host': 'host-a',
                'generation': 1,
                'reason': 'busy',
                'canCancel': true,
              },
            ],
        );
        expect(state.hostRemovals, isEmpty, reason: access);
      }
    });
  });
}
