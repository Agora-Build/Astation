import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:astation_mobile/src/unlock_custody.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'models_test.dart' show workspace;
import 'support/preview_gateway.dart';

UnlockRequest unlock(
  String id, {
  String host = 'host-a',
  String? name = 'Studio',
  UnlockStage stage = UnlockStage.review,
  String? staleKey,
  bool authenticating = false,
}) => UnlockRequest(
  id: id,
  host: host,
  hostName: name,
  bootId: 'boot-7f3a',
  requested: DateTime.utc(2026, 12, 18, 9, 30),
  keyMade: DateTime.utc(2026, 12, 1),
  stage: stage,
  staleKey: staleKey,
  authenticating: authenticating,
);

Future<PreviewGateway> pumpCustody(
  WidgetTester tester, {
  List<UnlockRequest> requests = const [],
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
    ..unlockRequests = requests
    ..hostRemovals = removals
    ..custodyNotices = notices;
  await tester.pumpWidget(AstationApp(gateway: gateway));
  await tester.pumpAndSettle();
  return gateway;
}

Future<void> tapKey(WidgetTester tester, String key) async {
  final button = find.byKey(ValueKey(key));
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'one unlock is shown at a time, its host isolated beside its atem_id',
    (tester) async {
      final gateway = await pumpCustody(
        tester,
        requests: [
          unlock('u-1'),
          unlock('u-2', host: 'host-b', name: null),
        ],
      );
      expect(find.text('UNLOCK REQUESTS'), findsOneWidget);
      expect(find.text('\u2068Studio\u2069 (host-a)'), findsOneWidget);
      expect(find.text('host-b'), findsNothing, reason: 'the next one waits');
      expect(find.text('1 more request is waiting.'), findsOneWidget);
      expect(find.text('boot-7f3a'), findsOneWidget);
      expect(find.text('Never by this phone'), findsOneWidget);
      expect(find.text('No approvals waiting'), findsNothing);

      await tapKey(tester, 'unlock-approve');
      await tapKey(tester, 'unlock-deny');
      await tapKey(tester, 'unlock-deny-revoke');
      expect(gateway.custodyCalls, [
        'approve u-1',
        'deny u-1',
        'denyAndRevoke u-1',
      ]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await gateway.dispose();
    },
  );

  testWidgets('an old key asks Release Old Key after the owner confirmed', (
    tester,
  ) async {
    const stale =
        'This key is 10 days old. Release it only if the host was off.';
    final gateway = await pumpCustody(
      tester,
      requests: [
        unlock('u-1', staleKey: stale, stage: UnlockStage.releaseOldKey),
      ],
    );
    expect(find.text(stale), findsOneWidget);
    expect(find.byKey(const ValueKey('unlock-approve')), findsNothing);
    await tapKey(tester, 'unlock-release-old-key');
    expect(gateway.custodyCalls, ['releaseOldKey u-1']);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

  testWidgets('a prompt waiting for Face ID takes no second answer', (
    tester,
  ) async {
    final gateway = await pumpCustody(
      tester,
      requests: [unlock('u-1', authenticating: true)],
    );
    expect(find.text('Confirming…'), findsOneWidget);
    await tapKey(tester, 'unlock-approve');
    await tapKey(tester, 'unlock-deny');
    expect(gateway.custodyCalls, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });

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
    testWidgets('the unlock prompt fits a small phone at text scale $scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final gateway = PreviewGateway(signedIn: true)
        ..unlockRequests = [
          unlock(
            'u-1',
            name: 'A long workstation name for the studio rack',
            staleKey: 'This key is 10 days old.',
          ),
          unlock('u-2'),
        ]
        ..hostRemovals = const [
          HostRemovalOffer(
            host: 'host-a',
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
    Map<String, Object?> request(String id) => {
      'id': id,
      'host': 'host-a',
      'hostName': 'Studio',
      'bootId': 'boot-1',
      'requested': '2026-12-18T09:30:00.000Z',
      'keyMade': '2026-12-01T00:00:00.000Z',
      'stage': 'review',
      'authenticating': false,
    };

    test('reads the queue, removals and notices', () {
      final state = WorkspaceSnapshot.fromJson(
        workspace()
          ..['unlockRequests'] = [
            request('u-1'),
            {
              ...request('u-2'),
              'stage': 'releaseOldKey',
              'staleKey': 'old',
              'lastRelease': '2026-12-10T00:00:00.000Z',
            },
          ]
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
      expect(state.unlockRequests.map((row) => row.id), ['u-1', 'u-2']);
      expect(
        state.unlockRequests.first.hostLabel,
        '\u2068Studio\u2069 (host-a)',
      );
      expect(state.unlockRequests.last.stage, UnlockStage.releaseOldKey);
      expect(state.unlockRequests.last.lastRelease, DateTime.utc(2026, 12, 10));
      expect(state.hostRemovals.single.hostLabel, 'host-a');
      expect(state.hostRemovals.single.canCancel, isTrue);
      expect(state.custodyNotices.single.title, 'Reset host-a');
      expect(WorkspaceSnapshot.fromJson(workspace()).unlockRequests, isEmpty);
    });

    test('refuses a repeated unlock or an unknown stage', () {
      for (final broken in [
        workspace()..['unlockRequests'] = [request('u-1'), request('u-1')],
        workspace()
          ..['unlockRequests'] = [
            {...request('u-1'), 'stage': 'approved'},
          ],
        workspace()
          ..['unlockRequests'] = [
            {...request('u-1'), 'id': 'x' * 65},
          ],
      ]) {
        expect(() => WorkspaceSnapshot.fromJson(broken), throwsFormatException);
      }
    });

    test('leaves custody out while the phone isn\'t enrolled', () {
      for (final access in ['unavailable', 'pending', 'revoked']) {
        final state = WorkspaceSnapshot.fromJson(
          workspace()
            ..['access'] = access
            ..['hosts'] = []
            ..['agents'] = []
            ..['unlockRequests'] = [request('u-1'), request('u-1')]
            ..['hostRemovals'] = [
              {
                'host': 'host-a',
                'generation': 1,
                'reason': 'busy',
                'canCancel': true,
              },
            ],
        );
        expect(state.unlockRequests, isEmpty, reason: access);
        expect(state.hostRemovals, isEmpty, reason: access);
      }
    });
  });
}
