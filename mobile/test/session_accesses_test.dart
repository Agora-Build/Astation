import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/agent_request.dart';
import 'package:astation_mobile/src/agent_requests.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/scoped_item.dart';
import 'package:astation_mobile/src/scoped_items.dart';
import 'package:astation_mobile/src/session_access.dart';
import 'package:astation_mobile/src/session_accesses.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway;

const _truck = 'Truck-1a2b3c4d';
const _genie = 'genie-preview';
const _hosts = {_genie: 'Genie', _truck: 'Truck'};

const _truckGenie = AccountProject(
  id: 'p1',
  name: 'truck-genie',
  address: 'truck-genie',
  hosts: [_truck, _genie],
  messaging: true,
  repos: [],
);

const _token = SessionAccess(
  id: 's1',
  name: 'NPM_TOKEN',
  host: _genie,
  agent: 'Claude Code',
);
const _router = SessionAccess(
  id: 's2',
  name: 'OpenRouter',
  host: _truck,
  agent: 'Codex',
);

const _agora = AccountConnection(
  id: 'agora',
  source: 'Agora Console',
  service: 'Agora',
  only: {'a1'},
  items: [
    ConnectionItem(
      id: 'a1',
      name: 'Astation dev',
      ref: 'Agora:Astation dev',
      places: [ConnectionPlace.project('p1')],
    ),
  ],
);

const _named = ScopedItem(
  id: 'c1',
  kind: ScopedKind.credential,
  name: 'ANTHROPIC_API_KEY',
  scope: ConnectionPlace.project('p1'),
);

/// Claude Code on Genie asks, a day before the request ends.
AgentRequest _request(String id) => AgentRequest(
  id: id,
  kind: AgentRequestKind.credential,
  ref: 'NPM_TOKEN',
  why: 'Publish the test package',
  host: _genie,
  session: 'ses-1',
  agent: 'Claude Code',
  project: 'p1',
  expiresAt: DateTime.utc(2026, 12, 25, 9),
);

const _forSession = 'Let Claude Code on Genie use NPM_TOKEN until it stops';

/// Account › Credentials on a manager phone with Genie, Studio and Truck,
/// and the agents' requests that share its list.
class _Page extends StatefulWidget {
  const _Page(this.gateway, {required this.listed});
  final ManagerGateway gateway;

  /// The page is given the list.
  final bool listed;

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  late final controller = WorkspaceController(widget.gateway);
  WorkspaceSnapshot? reviewed;
  SessionAccesses? sessions;
  AgentRequests? requests;

  @override
  void initState() {
    super.initState();
    unawaited(controller.start());
  }

  /// Account reads the list as it opens the page.
  SessionAccesses _read(WorkspaceSnapshot opened) {
    final sessions = SessionAccesses(controller, opened);
    if (widget.listed) unawaited(sessions.read());
    return sessions;
  }

  @override
  void dispose() {
    requests?.dispose();
    sessions?.dispose();
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: astationTheme(),
    home: Scaffold(
      body: SafeArea(
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            final opened = reviewed ??= controller.snapshot;
            if (opened == null) return const SizedBox.shrink();
            final sessions = this.sessions ??= _read(opened);
            requests ??= AgentRequests(
              controller,
              opened,
              sessions: sessions,
              now: () => DateTime.utc(2026, 12, 24, 21),
            );
            return CredentialsPage(
              controller: controller,
              reviewed: opened,
              onBack: () {},
              sessions: widget.listed ? sessions : null,
            );
          },
        ),
      ),
    ),
  );
}

/// A manager's gateway that counts the reads of the list. They can wait for
/// the test.
class _HeldGateway extends ManagerGateway {
  int begun = 0;

  /// When set, each read waits here, in the order begun.
  List<Completer<List<SessionAccess>>>? reads;

  @override
  Future<List<SessionAccess>> sessionAccesses(String context, String account) {
    begun++;
    final reads = this.reads;
    if (reads == null) return super.sessionAccesses(context, account);
    final read = Completer<List<SessionAccess>>();
    reads.add(read);
    return read.future;
  }
}

_HeldGateway _gateway([List<SessionAccess> list = const [_token, _router]]) =>
    _HeldGateway()
      ..extraHosts = const [
        HostSummary(
          id: _truck,
          name: 'Truck',
          platform: 'macOS',
          status: HostStatus.available,
        ),
      ]
      ..projects = const [_truckGenie]
      ..connections = [_agora]
      ..scoped = [_named]
      ..forOneSession = [...list];

Future<void> _show(
  WidgetTester tester,
  ManagerGateway gateway, {
  bool listed = true,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_Page(gateway, listed: listed));
  await tester.pumpAndSettle();
}

_PageState _page(WidgetTester tester) =>
    tester.state<_PageState>(find.byType(_Page));
SessionAccesses _held(WidgetTester tester) => _page(tester).sessions!;
AgentRequests _requests(WidgetTester tester) => _page(tester).requests!;

/// Taps Remove and stops while the note it leaves still shows.
Future<void> _remove(WidgetTester tester, String id) async {
  await tester.tap(_key('remove-session-$id'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _row(String id) => _key('session-$id');
Finder _in(Finder row, String text) =>
    find.descendant(of: row, matching: find.text(text));
final _title = find.text('For one session');

void main() {
  group('what an agent has for one session', () {
    test('is read as it is written, and nothing else', () {
      const terminal = SessionAccess(id: 's3', name: 'NPM_TOKEN', host: _genie);
      for (final access in [_token, _router, terminal]) {
        expect(SessionAccess.fromJson(access.toJson()), access);
      }
      expect(_token.toJson(), {
        'id': 's1',
        'name': 'NPM_TOKEN',
        'host': _genie,
        'agent': 'Claude Code',
      });
      expect(terminal.toJson().keys, ['id', 'name', 'host']);
      for (final bad in <Map<String, Object?>>[
        {'id': ''},
        {'id': 1},
        {'name': ''},
        {'name': null},
        {'host': ''},
        {'agent': 3},
      ]) {
        expect(
          () => SessionAccess.fromJson({..._token.toJson(), ...bad}),
          throwsFormatException,
        );
      }
    });

    test('a row says what it is, and who has it', () {
      expect(SessionAccess.title, 'For one session');
      expect(SessionAccess.note, 'Ends when the agent stops');
      expect(_token.who(_hosts), 'Claude Code on Genie');
      expect(_router.who(_hosts), 'Codex on Truck');
      // A host this phone doesn't list is named by its ID.
      expect(_token.who(const {}), 'Claude Code on $_genie');
      expect(
        const SessionAccess(
          id: 's3',
          name: 'NPM_TOKEN',
          host: _genie,
        ).who(_hosts),
        'Genie',
      );
      expect(
        _token.removed(_hosts),
        'Claude Code on Genie can’t use NPM_TOKEN any more.',
      );
    });
  });

  testWidgets('Credentials lists them under For one session, over the rest', (
    tester,
  ) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    expect(_title, findsOneWidget);
    expect(find.text('Ends when the agent stops'), findsOneWidget);
    // Oldest first.
    expect(
      tester.getRect(_row('s1')).bottom,
      lessThanOrEqualTo(tester.getRect(_row('s2')).top),
    );
    expect(_in(_row('s1'), 'NPM_TOKEN'), findsOneWidget);
    expect(_in(_row('s1'), 'Claude Code on Genie'), findsOneWidget);
    expect(_in(_row('s1'), 'Remove'), findsOneWidget);
    expect(_in(_row('s2'), 'OpenRouter'), findsOneWidget);
    expect(_in(_row('s2'), 'Codex on Truck'), findsOneWidget);
    // Under the page's text, and over what the connections bring.
    expect(
      tester.getRect(_title).top,
      greaterThan(tester.getRect(find.text(ScopedList.allCredentials)).bottom),
    );
    expect(
      tester.getRect(_row('s2')).bottom,
      lessThan(tester.getRect(find.text('From connections')).top),
    );
    await gateway.dispose();
  });

  testWidgets('no agent has anything for its session: no For one session', (
    tester,
  ) async {
    final none = _gateway(const []);
    await _show(tester, none);
    expect(find.text(ScopedList.allCredentials), findsOneWidget);
    expect(_title, findsNothing);
    expect(find.text('Ends when the agent stops'), findsNothing);
    await none.dispose();

    // Nor on a page that isn't given the list.
    final unlisted = _gateway();
    await tester.pumpWidget(const SizedBox.shrink());
    await _show(tester, unlisted, listed: false);
    expect(find.text('From connections'), findsOneWidget);
    expect(_title, findsNothing);
    expect(unlisted.begun, 0);
    await unlisted.dispose();
  });

  testWidgets('a list that can’t be read stays as it was', (tester) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    gateway
      ..sessionReadFailure = 'Genie can’t be reached.'
      ..forOneSession = [_router];
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(_row('s1'), findsOneWidget);
    expect(_row('s2'), findsOneWidget);

    // Claude Code on Genie stopped.
    gateway.sessionReadFailure = null;
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(_row('s1'), findsNothing);
    expect(_row('s2'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Remove ends it at once, with no check on the device', (
    tester,
  ) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    await _remove(tester, 's1');
    // Nothing to confirm.
    expect(_key('sheet-save'), findsNothing);
    expect(gateway.sessionRemovals, ['s1']);
    expect(gateway.forOneSession, [_router]);
    expect(
      find.text('Claude Code on Genie can’t use NPM_TOKEN any more.'),
      findsOneWidget,
    );
    // The note shows under the page's title.
    expect(
      tester.getRect(_key('note')).top,
      greaterThan(tester.getRect(find.text('Credentials')).bottom),
    );
    await tester.pumpAndSettle();
    expect(_row('s1'), findsNothing);
    expect(_row('s2'), findsOneWidget);

    // The section goes with its last row.
    await _remove(tester, 's2');
    expect(
      find.text('Codex on Truck can’t use OpenRouter any more.'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(gateway.sessionRemovals, ['s1', 's2']);
    expect(_title, findsNothing);
    await gateway.dispose();
  });

  testWidgets('a removal that doesn’t go leaves the row and says why', (
    tester,
  ) async {
    final gateway = _gateway()..sessionFailure = 'Genie can’t be reached.';
    await _show(tester, gateway);
    await _remove(tester, 's1');
    expect(find.text('Genie can’t be reached.'), findsOneWidget);
    expect(find.textContaining('any more'), findsNothing);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(gateway.sessionRemovals, isEmpty);
    expect(_row('s1'), findsOneWidget);
    expect(_row('s2'), findsOneWidget);

    // The same row goes once the host can be reached.
    gateway.sessionFailure = null;
    await _remove(tester, 's1');
    await tester.pumpAndSettle();
    expect(_row('s1'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a removed row goes though the list can’t be read again', (
    tester,
  ) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    gateway.sessionReadFailure = 'Genie can’t be reached.';
    await _remove(tester, 's1');
    expect(
      find.text('Claude Code on Genie can’t use NPM_TOKEN any more.'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(_row('s1'), findsNothing);
    expect(_row('s2'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a read begun before a removal doesn’t bring its row back', (
    tester,
  ) async {
    final gateway = _gateway(const [_token]);
    await _show(tester, gateway);
    expect(_row('s1'), findsOneWidget);

    // The read holds what the hosts listed before the removal.
    final reads = gateway.reads = [];
    final reading = _held(tester).read();
    await tester.tap(_key('remove-session-s1'));
    await tester.pump();
    expect(reads, hasLength(2));
    reads[0].complete([_token, _router]);
    await reading;
    await tester.pump();
    // The rest waits for the read after the removal.
    expect(_title, findsNothing);
    reads[1].complete([_router]);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(_row('s1'), findsNothing);
    expect(_row('s2'), findsOneWidget);

    // Nor does an older read's answer replace a newer one's.
    reads.clear();
    final older = _held(tester).read(), newer = _held(tester).read();
    reads[1].complete(const []);
    await newer;
    reads[0].complete([_router]);
    await older;
    await tester.pumpAndSettle();
    expect(_title, findsNothing);
    await gateway.dispose();
  });

  testWidgets('an approval for this session is listed once it went', (
    tester,
  ) async {
    final gateway = _gateway(const [_router]);
    await _show(tester, gateway);
    expect(_row('q1'), findsNothing);
    await _requests(tester)
        .answer(_request('q1'), AgentAnswer.session, _forSession);
    await tester.pumpAndSettle();
    // Under what was approved before it.
    expect(
      tester.getRect(_row('s2')).bottom,
      lessThanOrEqualTo(tester.getRect(_row('q1')).top),
    );
    expect(_in(_row('q1'), 'NPM_TOKEN'), findsOneWidget);
    expect(_in(_row('q1'), 'Claude Code on Genie'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('only an approval for this session that went reads the list', (
    tester,
  ) async {
    final gateway = _gateway(const []);
    await _show(tester, gateway);
    final requests = _requests(tester);
    expect(gateway.begun, 1);

    // Another scope, a denial, a session that had ended, and an approval
    // that isn't confirmed.
    await requests.answer(
      _request('q1'),
      AgentAnswer.project,
      'Let agents use NPM_TOKEN in truck-genie',
    );
    await requests.answer(_request('q2'), AgentAnswer.denied, null);
    gateway.requestOutcome = AgentAnswerOutcome.ended;
    await requests.answer(_request('q3'), AgentAnswer.session, _forSession);
    gateway
      ..requestOutcome = AgentAnswerOutcome.recorded
      ..requestFailure = 'Nothing was approved.';
    await expectLater(
      requests.answer(_request('q4'), AgentAnswer.session, _forSession),
      throwsA(isA<GatewayFailure>()),
    );
    await tester.pumpAndSettle();
    expect(gateway.begun, 1);
    expect(_title, findsNothing);

    gateway.requestFailure = null;
    await requests.answer(_request('q5'), AgentAnswer.session, _forSession);
    await tester.pumpAndSettle();
    expect(gateway.begun, 2);
    expect(_row('q5'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a phone that stopped managing the account removes nothing', (
    tester,
  ) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    final sessions = _held(tester);
    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('Go back and open Credentials again.'), findsOneWidget);
    expect(_title, findsNothing);
    expect(sessions.list, isEmpty);
    await expectLater(
      sessions.remove(_token),
      throwsA(
        isA<GatewayFailure>().having(
          (failure) => failure.message,
          'message',
          'Go back and open this page again.',
        ),
      ),
    );
    await sessions.read();
    expect(gateway.sessionRemovals, isEmpty);
    expect(gateway.begun, 1);
    await gateway.dispose();
  });
}
