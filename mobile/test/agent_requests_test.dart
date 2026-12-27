import 'dart:async';

import 'package:astation_mobile/src/account_connection.dart';
import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/agent_request.dart';
import 'package:astation_mobile/src/agent_requests.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/session_access.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:astation_mobile/src/workspace.dart' show ApprovalDeck;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway, launch, selectedTab, tapTab;

const _truck = 'Truck-1a2b3c4d';
const _genie = 'genie-preview';
const _studio = 'studio-preview';
const _astation = 'github.com/agora-build/astation';

const _truckGenie = AccountProject(
  id: 'p1',
  name: 'truck-genie',
  address: 'truck-genie',
  hosts: [_truck, _genie],
  messaging: true,
  repos: [_astation],
);
const _app = AccountProject(
  id: 'p2',
  name: 'Astation app',
  address: 'Astation-app',
  hosts: [_truck, _studio],
  messaging: false,
  repos: [_astation],
);
const _projects = [_truckGenie, _app];
const _hosts = {_genie: 'Genie', _studio: 'Studio', _truck: 'Truck'};

/// When the requests by name end, a day after they were made.
final _expires = DateTime.utc(2026, 12, 25, 9);

AgentRequest _request(
  String id,
  AgentRequestKind kind, {
  String ref = '',
  String why = 'Publish the test package',
  String host = _genie,
  String? session = 'ses-1',
  String? agent = 'Claude Code',
  String? project = 'p1',
  String? repo = _astation,
  DateTime? expiresAt,
}) => AgentRequest(
  id: id,
  kind: kind,
  ref: ref,
  why: why,
  host: host,
  session: session,
  agent: agent,
  workspace: session == null ? null : 'Astation',
  project: project,
  repo: repo,
  expiresAt: expiresAt ?? (kind == AgentRequestKind.need ? null : _expires),
);

AgentRequest _named(
  String id, {
  String host = _genie,
  String? session = 'ses-1',
  String? agent = 'Claude Code',
  String? project = 'p1',
  String? repo = _astation,
  DateTime? expiresAt,
}) => _request(
  id,
  AgentRequestKind.credential,
  ref: 'NPM_TOKEN',
  host: host,
  session: session,
  agent: agent,
  project: project,
  repo: repo,
  expiresAt: expiresAt,
);

final _token = _named('q1');
final _router = _request(
  'q2',
  AgentRequestKind.connection,
  ref: 'OpenRouter',
  why: 'Compare answers from two models',
  agent: 'Codex',
);
final _docker = _request(
  'q3',
  AgentRequestKind.need,
  why: 'I need a Docker Hub token that can push images, to publish the relay image.',
  host: _truck,
);

/// Asked at the host's terminal: no session, and so no agent, project or
/// repo.
final _terminal = _named(
  'q4',
  session: null,
  agent: null,
  project: null,
  repo: null,
);

AgentRequestReview _review(
  AgentRequest request, {
  List<AccountProject> projects = _projects,
}) => AgentRequestReview(request, projects, _hosts);

List<AgentAnswer> _answers(
  AgentRequest request, {
  List<AccountProject> projects = _projects,
}) => [
  for (final choice in _review(request, projects: projects).choices)
    choice.answer,
];

/// The cards as the approvals deck would show them, on a manager phone with
/// Genie, Studio and Truck.
class _Cards extends StatefulWidget {
  const _Cards(this.gateway, this.opened, this.now);
  final ManagerGateway gateway;

  /// What Add a credential and Add a connection were asked to open.
  final List<String> opened;

  /// The time, for a request's expiry.
  final DateTime Function() now;

  @override
  State<_Cards> createState() => _CardsState();
}

class _CardsState extends State<_Cards> {
  late final controller = WorkspaceController(widget.gateway);
  final title = GlobalKey();
  AgentRequests? requests;

  @override
  void initState() {
    super.initState();
    unawaited(controller.start());
  }

  @override
  void dispose() {
    requests?.dispose();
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
            final state = controller.snapshot;
            if (state == null) return const SizedBox.shrink();
            final requests = this.requests ??= AgentRequests(
              controller,
              state,
              now: widget.now,
            )..read();
            return ListenableBuilder(
              listenable: requests,
              builder: (context, _) => SingleChildScrollView(
                padding: const EdgeInsets.all(22),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Chats', key: title),
                    for (final request in requests.open)
                      AgentRequestCard(
                        key: ValueKey('request-${request.id}'),
                        requests: requests,
                        request: request,
                        onAddCredential: () =>
                            widget.opened.add('credential ${request.id}'),
                        onAddConnection: () =>
                            widget.opened.add('connection ${request.id}'),
                        noteBelow: title,
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    ),
  );
}

/// A manager's gateway whose reads of the requests wait for the test.
class _HeldGateway extends ManagerGateway {
  /// When set, each read waits here, in the order begun.
  List<Completer<List<AgentRequest>>>? reads;

  @override
  Future<List<AgentRequest>> agentRequests(String context, String account) {
    final reads = this.reads;
    if (reads == null) return super.agentRequests(context, account);
    final read = Completer<List<AgentRequest>>();
    reads.add(read);
    return read.future;
  }
}

ManagerGateway _gateway([
  List<AgentRequest>? requests,
  ManagerGateway? gateway,
]) => (gateway ?? ManagerGateway())
  ..extraHosts = const [
    HostSummary(
      id: _truck,
      name: 'Truck',
      platform: 'macOS',
      status: HostStatus.available,
    ),
  ]
  ..projects = _projects
  ..openRequests = requests ?? [_token, _router, _docker];

/// Shows the cards. Gives what Add a credential and Add a connection were
/// asked to open.
Future<List<String>> _show(
  WidgetTester tester,
  ManagerGateway gateway, {
  DateTime Function()? now,
}) async {
  final opened = <String>[];
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    _Cards(gateway, opened, now ?? () => DateTime.utc(2026, 12, 24, 21)),
  );
  await tester.pumpAndSettle();
  return opened;
}

AgentRequests _held(WidgetTester tester) =>
    tester.state<_CardsState>(find.byType(_Cards)).requests!;

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Taps a sheet's button and stops while the note the answer leaves still
/// shows.
Future<void> _noted(WidgetTester tester, Finder button) async {
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _open(WidgetTester tester, String id) =>
    _tap(tester, _key('review-request-$id'));

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _card(String id) => _key('request-$id');
Finder _in(Finder row, String text) =>
    find.descendant(of: row, matching: find.text(text));
final _approve = _key('sheet-save');
final _deny = _key('request-deny');
String? _problem(WidgetTester tester) =>
    tester.widget<Text>(_key('sheet-problem')).data;
AgentAnswer? _picked(WidgetTester tester) => tester
    .widget<RadioGroup<AgentAnswer>>(find.byType(RadioGroup<AgentAnswer>))
    .groupValue;

void main() {
  group('a request', () {
    test('is read as it is written, and nothing else', () {
      for (final request in [_token, _router, _docker, _terminal]) {
        expect(AgentRequest.fromJson(request.toJson()), request);
      }
      expect(_token.toJson(), {
        'id': 'q1',
        'kind': 'credential',
        'ref': 'NPM_TOKEN',
        'why': 'Publish the test package',
        'host': _genie,
        'session': 'ses-1',
        'agent': 'Claude Code',
        'workspace': 'Astation',
        'project': 'p1',
        'repo': _astation,
        'expiresAt': _expires.millisecondsSinceEpoch,
      });
      // What doesn't apply is absent.
      expect(_terminal.toJson().keys, [
        'id',
        'kind',
        'ref',
        'why',
        'host',
        'expiresAt',
      ]);
      expect(_docker.toJson().containsKey('ref'), isFalse);
      expect(_docker.toJson().containsKey('expiresAt'), isFalse);
      // A request by name says when it ends.
      expect(
        () => AgentRequest.fromJson({..._token.toJson()}..remove('expiresAt')),
        throwsFormatException,
      );
      for (final bad in <Map<String, Object?>>[
        {'id': ''},
        {'kind': 'unlock'},
        {'ref': ''},
        {'ref': 3},
        {'kind': 'need'},
        {'why': null},
        {'host': ''},
        {'session': 3},
        {'agent': 3},
        {'workspace': 3},
        {'project': 3},
        {'repo': 3},
        {'expiresAt': 'tomorrow'},
      ]) {
        expect(
          () => AgentRequest.fromJson({..._token.toJson(), ...bad}),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });

    test('says who asks, and for what', () {
      expect(_token.asks, 'Asks for NPM_TOKEN');
      expect(_router.asks, 'Asks for OpenRouter');
      expect(_docker.asks, 'Needs something');
      expect(_token.who(_hosts), 'Claude Code on Genie');
      expect(_router.who(_hosts), 'Codex on Genie');
      expect(_docker.who(_hosts), 'Claude Code on Truck');
      expect(_token.quote, '“Publish the test package”');
      // From a terminal, the host alone.
      expect(_terminal.who(_hosts), 'Genie');
      expect(_token.who(const {}), 'Claude Code on $_genie');
    });

    test('ends at its expiry', () {
      expect(
        _token.expired(_expires.subtract(const Duration(seconds: 1))),
        isFalse,
      );
      expect(_token.expired(_expires), isTrue);
      expect(_token.expired(_expires.add(const Duration(days: 1))), isTrue);
      // One that needs something carries none.
      expect(_docker.expiresAt, isNull);
      expect(_docker.expired(_expires.add(const Duration(days: 400))), isFalse);
    });

    test('an approval gives access where the answer says', () {
      // This session's row is in the asking host's scope; a denial writes
      // nothing.
      expect(AgentAnswer.values.map(_token.place), [
        const ConnectionPlace.host(_genie),
        const ConnectionPlace.repo(_astation),
        const ConnectionPlace.project('p1'),
        const ConnectionPlace.host(_genie),
        ConnectionPlace.global,
        null,
      ]);
      expect(AgentAnswer.values.map(_terminal.place), [
        null,
        null,
        null,
        const ConnectionPlace.host(_genie),
        ConnectionPlace.global,
        null,
      ]);
    });
  });

  group('Review request', () {
    test('says who asks and why', () {
      final sheet = _review(_token);
      expect(sheet.title, 'Let agents use NPM_TOKEN?');
      expect(
        sheet.text,
        'Claude Code on Genie asks for it: “Publish the test package”',
      );
      expect(
        sheet.hint,
        'With access, an agent can also read the value. With any other choice than this session, every agent there can use it until you remove it.',
      );
      expect(AgentRequestReview.label, 'Choose the scope');
    });

    test('offers every scope, with this session picked first', () {
      final sheet = _review(_token);
      // As Atem writes them.
      expect(
        [for (final choice in sheet.choices) choice.answer.name],
        ['session', 'repo', 'project', 'host', 'global'],
      );
      expect(AgentAnswer.denied.name, 'denied');
      expect(
        [for (final choice in sheet.choices) choice.title],
        [
          'This session',
          'This Git repo: agora-build/astation',
          'This project: truck-genie',
          'This host: Genie',
          'Every host',
        ],
      );
      expect(
        [for (final choice in sheet.choices) choice.detail],
        [
          'Only Claude Code on Genie, until it stops',
          'Truck, Genie and Studio',
          'Truck and Genie',
          'Only Genie',
          'Every paired host',
        ],
      );
      expect(sheet.initial, AgentAnswer.session);
    });

    test('offers a scope only when the request carries it', () {
      const session = AgentAnswer.session, repo = AgentAnswer.repo;
      const project = AgentAnswer.project, host = AgentAnswer.host;
      const global = AgentAnswer.global;
      expect(_answers(_named('q', repo: null)), [
        session,
        project,
        host,
        global,
      ]);
      expect(_answers(_named('q', project: null)), [
        session,
        repo,
        host,
        global,
      ]);
      // A project this phone doesn't have.
      expect(_answers(_named('q', project: 'p9')), [
        session,
        repo,
        host,
        global,
      ]);
      // A repo's credentials go to the hosts of the projects that have it,
      // so the repo is offered only when one has it and the asking host.
      expect(_answers(_token, projects: const []), [session, host, global]);
      expect(_answers(_token, projects: const [_app]), [session, host, global]);
      expect(
        _answers(
          _token,
          projects: const [
            AccountProject(
              id: 'p1',
              name: 'truck-genie',
              address: 'truck-genie',
              hosts: [_truck, _genie],
              messaging: true,
              repos: [],
            ),
            _app,
          ],
        ),
        [session, project, host, global],
      );
      // Another project than the session's may be the one.
      expect(_answers(_named('q', host: _studio, project: null)), [
        session,
        repo,
        host,
        global,
      ]);
      expect(_answers(_terminal), [host, global]);
      // With no session, nothing is picked for the owner.
      expect(_review(_terminal).initial, isNull);
    });

    test('a connection’s sheet doesn’t say an agent can read the value', () {
      final sheet = _review(_router);
      expect(sheet.title, 'Let agents use OpenRouter?');
      expect(
        sheet.text,
        'Codex on Genie asks for it: “Compare answers from two models”',
      );
      expect(
        sheet.hint,
        'With any other choice than this session, every agent there can use it until you remove it.',
      );
      expect(
        [for (final choice in sheet.choices) choice.detail],
        [
          'Only Codex on Genie, until it stops',
          'Agents working in this repo',
          'Truck and Genie',
          'Only Genie',
          'Every paired host',
        ],
      );
    });

    test('each choice says what the device’s check confirms, and what the '
        'phone says once the host has the answer', () {
      final choices = _review(_token).choices;
      expect(
        [for (final choice in choices) choice.reason],
        [
          'Let Claude Code on Genie use NPM_TOKEN until it stops',
          'Let agents use NPM_TOKEN in agora-build/astation',
          'Let agents use NPM_TOKEN in truck-genie',
          'Let agents use NPM_TOKEN in Genie',
          'Let agents use NPM_TOKEN in Everywhere',
        ],
      );
      expect(
        [for (final choice in choices) choice.saved],
        [
          'Approved for this session. The agent was told.',
          'Approved for agora-build/astation. The agent was told.',
          'Approved for truck-genie. The agent was told.',
          'Approved for Genie. The agent was told.',
          'Approved for Everywhere. The agent was told.',
        ],
      );
      expect(
        _review(_router).choices.first.reason,
        'Let Codex on Genie use OpenRouter until it stops',
      );
    });
  });

  test('a reply to an agent that needs something needs a message', () {
    expect(
      AgentNeed.title(_docker, _hosts),
      'Claude Code on Truck needs something',
    );
    expect(AgentNeed.placeholder, 'Never put a password or key here');
    expect(AgentNeed.text(''), isNull);
    expect(AgentNeed.text('  \n '), isNull);
    expect(
      AgentNeed.text('  Use the GitHub registry\n'),
      'Use the GitHub registry',
    );
  });

  testWidgets('each request is a card that says who asks, for what and why', (
    tester,
  ) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    expect(find.text('Review request'), findsNWidgets(3));

    final token = _card('q1');
    expect(
      find.descendant(of: token, matching: find.byIcon(Icons.key_outlined)),
      findsOneWidget,
    );
    expect(_in(token, 'Asks for NPM_TOKEN'), findsOneWidget);
    expect(_in(token, 'Claude Code on Genie'), findsOneWidget);
    expect(_in(token, 'Publish the test package'), findsOneWidget);

    final router = _card('q2');
    expect(
      find.descendant(of: router, matching: find.byIcon(Icons.power_outlined)),
      findsOneWidget,
    );
    expect(_in(router, 'Asks for OpenRouter'), findsOneWidget);
    expect(_in(router, 'Codex on Genie'), findsOneWidget);
    expect(_in(router, 'Compare answers from two models'), findsOneWidget);

    final docker = _card('q3');
    expect(
      find.descendant(
        of: docker,
        matching: find.byIcon(Icons.chat_bubble_outline),
      ),
      findsOneWidget,
    );
    expect(_in(docker, 'Needs something'), findsOneWidget);
    expect(_in(docker, 'Claude Code on Truck'), findsOneWidget);
    expect(_in(docker, _docker.why), findsOneWidget);

    // Only a manager sees them.
    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('Review request'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a list that can’t be read stays as it was', (tester) async {
    final gateway = _gateway([_token, _router]);
    await _show(tester, gateway);
    gateway.requestFailure = 'Genie can’t be reached.';
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(_card('q1'), findsOneWidget);
    expect(_card('q2'), findsOneWidget);

    gateway
      ..requestFailure = null
      ..openRequests = [_router];
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(_card('q1'), findsNothing);
    expect(_card('q2'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Review request offers the scopes, and an approval is one '
      'check on the device', (tester) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    await _open(tester, 'q1');
    expect(find.text('Let agents use NPM_TOKEN?'), findsOneWidget);
    expect(
      find.text('Claude Code on Genie asks for it: “Publish the test package”'),
      findsOneWidget,
    );
    expect(find.text('Choose the scope'), findsOneWidget);
    expect(_picked(tester), AgentAnswer.session);
    expect(_in(_key('answer-session'), 'This session'), findsOneWidget);
    expect(
      _in(_key('answer-session'), 'Only Claude Code on Genie, until it stops'),
      findsOneWidget,
    );
    expect(
      _in(_key('answer-repo'), 'This Git repo: agora-build/astation'),
      findsOneWidget,
    );
    expect(
      _in(_key('answer-project'), 'This project: truck-genie'),
      findsOneWidget,
    );
    expect(_in(_key('answer-project'), 'Truck and Genie'), findsOneWidget);
    expect(_in(_key('answer-host'), 'This host: Genie'), findsOneWidget);
    expect(_in(_key('answer-global'), 'Every host'), findsOneWidget);
    expect(find.text(_review(_token).hint), findsOneWidget);
    expect(find.text('Approve with fingerprint'), findsOneWidget);
    expect(find.text('Deny'), findsOneWidget);

    await _tap(tester, _key('answer-project'));
    expect(_picked(tester), AgentAnswer.project);
    await _noted(tester, _approve);
    expect(gateway.requestAnswers, [
      (
        id: 'q1',
        answer: AgentAnswer.project,
        reason: 'Let agents use NPM_TOKEN in truck-genie',
      ),
    ]);
    expect(
      find.text('Approved for truck-genie. The agent was told.'),
      findsOneWidget,
    );
    // The note shows under the page's title.
    expect(
      tester.getRect(_key('note')).top,
      greaterThan(tester.getRect(find.text('Chats')).bottom),
    );
    await tester.pumpAndSettle();
    expect(_approve, findsNothing);
    expect(_card('q1'), findsNothing);
    expect(_card('q2'), findsOneWidget);

    // This session is picked for the owner.
    await _open(tester, 'q2');
    expect(find.text('Let agents use OpenRouter?'), findsOneWidget);
    expect(
      _in(_key('answer-repo'), 'Agents working in this repo'),
      findsOneWidget,
    );
    await _noted(tester, _approve);
    expect(gateway.requestAnswers.last, (
      id: 'q2',
      answer: AgentAnswer.session,
      reason: 'Let Codex on Genie use OpenRouter until it stops',
    ));
    expect(
      find.text('Approved for this session. The agent was told.'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(_card('q2'), findsNothing);
    expect(_card('q3'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Deny tells the agent with no check on the device', (
    tester,
  ) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    await _open(tester, 'q1');
    await _noted(tester, _deny);
    expect(gateway.requestAnswers, [
      (id: 'q1', answer: AgentAnswer.denied, reason: null),
    ]);
    expect(find.text('Denied. The agent was told.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_approve, findsNothing);
    expect(_card('q1'), findsNothing);
    expect(_card('q2'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an approval that isn’t confirmed leaves the request open', (
    tester,
  ) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    gateway.requestFailure = 'Nothing was approved.';
    await _open(tester, 'q1');
    await _tap(tester, _key('answer-global'));
    await _tap(tester, _approve);
    expect(_problem(tester), 'Nothing was approved.');
    expect(gateway.requestAnswers, isEmpty);
    expect(_held(tester).open, [_token, _router, _docker]);

    // The same sheet answers once the check passes.
    gateway.requestFailure = null;
    await _noted(tester, _approve);
    expect(gateway.requestAnswers.single.answer, AgentAnswer.global);
    expect(
      find.text('Approved for Everywhere. The agent was told.'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(_card('q1'), findsNothing);

    // Cancel answers nothing.
    await _open(tester, 'q2');
    await _tap(tester, find.text('Cancel'));
    expect(gateway.requestAnswers, hasLength(1));
    expect(_card('q2'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a request whose session has ended says so, and its card goes', (
    tester,
  ) async {
    final gateway = _gateway()..requestOutcome = AgentAnswerOutcome.ended;
    await _show(tester, gateway);
    await _open(tester, 'q1');
    await _noted(tester, _approve);
    expect(find.text('The agent’s session has ended.'), findsOneWidget);
    expect(find.textContaining('Approved'), findsNothing);
    await tester.pumpAndSettle();
    expect(_approve, findsNothing);
    expect(_card('q1'), findsNothing);

    await _open(tester, 'q2');
    await _noted(tester, _deny);
    expect(find.text('The agent’s session has ended.'), findsOneWidget);
    expect(find.textContaining('Denied'), findsNothing);
    await tester.pumpAndSettle();
    expect(_card('q2'), findsNothing);
    expect(_card('q3'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a request past its expiry isn’t offered, nor answered', (
    tester,
  ) async {
    var now = _expires.subtract(const Duration(hours: 1));
    final soon = _named(
      'q5',
      expiresAt: _expires.subtract(const Duration(minutes: 30)),
    );
    final gateway = _gateway([_token, soon, _docker]);
    await _show(tester, gateway, now: () => now);
    expect(_card('q1'), findsOneWidget);
    expect(_card('q5'), findsOneWidget);

    // It ends while its sheet is open: nothing is written or sent for it.
    await _open(tester, 'q5');
    now = _expires.subtract(const Duration(minutes: 30));
    await _noted(tester, _approve);
    expect(gateway.requestAnswers, isEmpty);
    expect(find.text(AgentRequestReview.ended), findsOneWidget);
    expect(find.textContaining('Approved'), findsNothing);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(_approve, findsNothing);
    expect(_card('q5'), findsNothing);
    expect(_card('q1'), findsOneWidget);

    // The hosts still list them, and the phone no longer shows them.
    gateway.openRequests = [_token, soon, _docker];
    now = _expires;
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(_held(tester).open, [_docker]);
    expect(_card('q1'), findsNothing);
    expect(_card('q5'), findsNothing);
    expect(_card('q3'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a read begun before an answer doesn’t bring its request back', (
    tester,
  ) async {
    final gateway = _HeldGateway();
    await _show(tester, _gateway([_token, _router], gateway));
    expect(_card('q1'), findsOneWidget);

    // The read holds what the host listed before the answer.
    final reads = gateway.reads = [];
    final reading = _held(tester).read();
    await _open(tester, 'q1');
    await _noted(tester, _deny);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(_card('q1'), findsNothing);
    reads.single.complete([_token, _router]);
    await reading;
    await tester.pumpAndSettle();
    expect(_card('q1'), findsNothing);
    expect(_card('q2'), findsOneWidget);

    // Nor does an older read's answer replace a newer one's.
    reads.clear();
    final older = _held(tester).read(), newer = _held(tester).read();
    reads[1].complete([_router, _docker]);
    await newer;
    reads[0].complete([_router]);
    await older;
    await tester.pumpAndSettle();
    expect(_card('q2'), findsOneWidget);
    expect(_card('q3'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a request from a terminal waits for a scope', (tester) async {
    final gateway = _gateway([_terminal]);
    await _show(tester, gateway);
    expect(_in(_card('q4'), 'Genie'), findsOneWidget);
    await _open(tester, 'q4');
    expect(
      find.text('Genie asks for it: “Publish the test package”'),
      findsOneWidget,
    );
    expect(_key('answer-session'), findsNothing);
    expect(_key('answer-repo'), findsNothing);
    expect(_key('answer-project'), findsNothing);
    expect(_picked(tester), isNull);
    await _tap(tester, _approve);
    expect(_problem(tester), 'Pick a scope.');
    expect(gateway.requestAnswers, isEmpty);

    await _tap(tester, _key('answer-host'));
    await _noted(tester, _approve);
    expect(gateway.requestAnswers, [
      (
        id: 'q4',
        answer: AgentAnswer.host,
        reason: 'Let agents use NPM_TOKEN in Genie',
      ),
    ]);
    await tester.pumpAndSettle();
    expect(_card('q4'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('an agent that needs something gets a credential, a connection '
      'or a reply', (tester) async {
    final gateway = _gateway();
    final opened = await _show(tester, gateway);
    await _open(tester, 'q3');
    expect(find.text('Claude Code on Truck needs something'), findsOneWidget);
    expect(find.text('“${_docker.why}”'), findsOneWidget);
    expect(find.text('Or reply'), findsOneWidget);
    expect(find.text('Never put a password or key here'), findsOneWidget);
    expect(find.text('Send reply'), findsOneWidget);

    // The caller opens where it is added, and the request stays.
    await _tap(tester, find.text('Add a credential'));
    expect(opened, ['credential q3']);
    expect(find.text('Send reply'), findsNothing);
    await _open(tester, 'q3');
    await _tap(tester, find.text('Add a connection'));
    expect(opened, ['credential q3', 'connection q3']);
    expect(find.text('Send reply'), findsNothing);
    expect(_card('q3'), findsOneWidget);

    await _open(tester, 'q3');
    await _tap(tester, _approve);
    expect(_problem(tester), 'Write a message first.');
    await tester.enterText(_key('need-reply'), '   ');
    await _tap(tester, _approve);
    expect(_problem(tester), 'Write a message first.');
    expect(gateway.requestReplies, isEmpty);

    // A reply that didn't go stays on the sheet.
    await tester.enterText(
      _key('need-reply'),
      ' Use the GitHub registry instead ',
    );
    gateway.requestFailure = 'Truck can’t be reached.';
    await _tap(tester, _approve);
    expect(_problem(tester), 'Truck can’t be reached.');
    expect(gateway.requestReplies, isEmpty);

    gateway.requestFailure = null;
    await _noted(tester, _approve);
    expect(gateway.requestReplies, [
      (id: 'q3', text: 'Use the GitHub registry instead'),
    ]);
    expect(gateway.requestAnswers, isEmpty);
    expect(find.text('Sent to the agent’s chat.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('Send reply'), findsNothing);
    expect(_card('q3'), findsNothing);
    expect(_card('q1'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a phone that stopped managing the account answers nothing', (
    tester,
  ) async {
    final gateway = _gateway();
    await _show(tester, gateway);
    await _open(tester, 'q1');
    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    await _tap(tester, _approve);
    expect(_problem(tester), 'Review the request again.');
    await _tap(tester, _deny);
    expect(_problem(tester), 'Review the request again.');
    expect(gateway.requestAnswers, isEmpty);
    await gateway.dispose();
  });

  group('in Chats', () {
    // The app's own clock.
    final open = _named('q1', expiresAt: DateTime.utc(2100));
    Finder deckTitle() => find.text('NEEDS YOUR APPROVAL');
    Finder count(String text) => find.descendant(
      of: find.byType(NavigationBar),
      matching: find.text(text),
    );

    testWidgets('requests join the approvals: count, arrows and Show all', (
      tester,
    ) async {
      final gateway = _gateway([open, _docker])..approvals = true;
      await launch(tester, gateway, null);
      final approvals = tester
          .widget<ApprovalDeck>(find.byType(ApprovalDeck))
          .controller
          .pendingApprovals
          .length;
      expect(approvals, greaterThan(0));
      final all = approvals + 2;
      expect(count('$all'), findsOneWidget);
      expect(find.text('1 of $all'), findsOneWidget);
      expect(_card('q1'), findsNothing);

      // The approvals first, and before the first comes the last request.
      await _tap(tester, find.byTooltip('Previous approval'));
      expect(find.text('$all of $all'), findsOneWidget);
      expect(_card('q3'), findsOneWidget);
      await _tap(tester, find.byTooltip('Previous approval'));
      expect(_card('q1'), findsOneWidget);
      expect(find.text('Asks for NPM_TOKEN'), findsOneWidget);

      // One answered leaves the deck and the count.
      await _open(tester, 'q1');
      await _tap(tester, _deny);
      expect(gateway.requestAnswers.single.id, 'q1');
      expect(count('${all - 1}'), findsOneWidget);
      expect(_card('q1'), findsNothing);

      await _tap(tester, find.text('Show all'));
      expect(find.text('Pending approvals'), findsOneWidget);
      final listed = find.descendant(
        of: find.byType(DraggableScrollableSheet),
        matching: _card('q3'),
      );
      await tester.scrollUntilVisible(
        listed,
        200,
        scrollable: find
            .descendant(
              of: find.byType(DraggableScrollableSheet),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(listed, findsOneWidget);
      await gateway.dispose();
    });

    testWidgets('requests alone make the deck, and only for a manager', (
      tester,
    ) async {
      final gateway = _gateway([open]);
      await launch(tester, gateway, null);
      expect(deckTitle(), findsOneWidget);
      expect(find.text('No approvals waiting'), findsNothing);
      expect(count('1'), findsOneWidget);

      // The phone says something changed, and the list is read again.
      gateway.openRequests = [];
      gateway.lockRevision++;
      gateway.emit();
      await tester.pumpAndSettle();
      expect(deckTitle(), findsNothing);
      expect(find.text('No approvals waiting'), findsOneWidget);

      gateway.openRequests = [open];
      gateway.lockRevision++;
      gateway.emit();
      await tester.pumpAndSettle();
      expect(deckTitle(), findsOneWidget);
      gateway
        ..managesList = false
        ..emit();
      await tester.pumpAndSettle();
      expect(deckTitle(), findsNothing);
      expect(count('1'), findsNothing);
      await gateway.dispose();
    });

    testWidgets('Add a credential opens Add credential in Account, once', (
      tester,
    ) async {
      final gateway = _gateway([_docker])
        ..forOneSession = const [
          SessionAccess(
            id: 's1',
            name: 'NPM_TOKEN',
            host: _genie,
            agent: 'Claude Code',
          ),
        ];
      await launch(tester, gateway, null);
      await _open(tester, 'q3');
      await _tap(tester, find.text('Add a connection'));
      expect(gateway.lastExternal?.path, '/account/');
      expect(selectedTab(tester), 0);

      await _open(tester, 'q3');
      await _tap(tester, find.text('Add a credential'));
      expect(selectedTab(tester), 2);
      expect(find.text('Pick where agents should find it.'), findsOneWidget);
      Navigator.pop(
        tester.element(find.text('Pick where agents should find it.')),
      );
      await tester.pumpAndSettle();
      expect(find.text('For one session'), findsOneWidget);

      // Opened from Account again, it only lists.
      await _tap(tester, _key('credentials-back'));
      await _tap(tester, find.text('Credentials'));
      expect(_key('add-scoped'), findsOneWidget);
      expect(find.text('Pick where agents should find it.'), findsNothing);
      await tapTab(tester, 'Chats');
      expect(_card('q3'), findsOneWidget);
      await gateway.dispose();
    });
  });
}
