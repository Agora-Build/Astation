import 'dart:async';

import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart' show GatewayFailure;
import 'package:astation_mobile/src/host_lock.dart';
import 'package:astation_mobile/src/host_locks.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway;

const _truck = 'Truck-1a2b3c4d';
const _mini = 'Mini-83fe01b6';
const _genie = 'genie-preview';
const _studio = 'studio-preview';

const _claude = HostLockSession(
  id: 'ses-1',
  name: 'Claude Code in Astation',
  project: 'truck-genie',
);
const _codex = HostLockSession(id: 'ses-2', name: 'Codex in Atem');

/// Dec 22 at 10:00 PM, in the zone the tests run in.
final _now = DateTime(2026, 12, 22, 22);
final _at2140 = DateTime(2026, 12, 22, 21, 40);
final _at2112 = DateTime(2026, 12, 22, 21, 12);
final _dec21 = DateTime(2026, 12, 21, 9, 5);

/// A time as the sheets say it, on a 12-hour clock.
String _when(DateTime date) {
  if (date.day != _now.day) return 'on Dec ${date.day}';
  final hour = date.hour % 12 == 0 ? 12 : date.hour % 12;
  final minute = '${date.minute}'.padLeft(2, '0');
  return 'at $hour:$minute ${date.hour < 12 ? 'AM' : 'PM'}';
}

HostLockState _state(
  HostLockMode state,
  HostLockCause cause, {
  DateTime? since,
  String? by,
  List<HostLockSession> sessions = const [],
}) => HostLockState(
  state: state,
  since: since ?? _at2140,
  cause: cause,
  by: by,
  sessions: sessions,
);

final _unlocked = HostLock(
  state: _state(HostLockMode.unlocked, HostLockCause.grant),
);
final _byHand = HostLock(
  state: _state(HostLockMode.locked, HostLockCause.manager),
);
final _forClaude = HostLock(
  state: _state(
    HostLockMode.session,
    HostLockCause.grant,
    sessions: const [_claude],
  ),
);

/// It restarted on another network, so it asks.
final _restarted = HostLock(
  state: _state(HostLockMode.locked, HostLockCause.start, since: _at2112),
  request: const HostUnlockRequest.auto('u1', HostLockChange.network),
);

/// Locked by hand, and an agent needs a credential.
final _agentAsks = HostLock(
  state: _state(HostLockMode.locked, HostLockCause.manager),
  request: const HostUnlockRequest.session('u2', _claude),
);

HostUnlockReview _review(HostLock lock, String host) =>
    HostUnlockReview(lock.request!, state: lock.state, host: host, when: _when);

List<String> _lines(HostUnlockReview review) => [
  for (final line in review.lines) '${line.label}: ${line.value}',
];

/// Chats' cards over Account's Paired hosts, on a manager phone with Genie,
/// Studio, Truck and Mac mini.
class _Page extends StatefulWidget {
  const _Page(this.gateway, this.opened);
  final ManagerGateway gateway;

  /// The hosts Remove host was opened for, and the rows tapped.
  final List<String> opened;

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  late final controller = WorkspaceController(widget.gateway);
  final title = GlobalKey();
  HostLocks? locks;

  @override
  void initState() {
    super.initState();
    unawaited(controller.start());
  }

  @override
  void dispose() {
    locks?.dispose();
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
            final locks = this.locks ??= HostLocks(
              controller,
              state,
              now: () => _now,
            )..read();
            void remove(HostSummary host) =>
                widget.opened.add('remove ${host.id}');
            return SingleChildScrollView(
              padding: const EdgeInsets.all(22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('Astation', key: title),
                  LockedHostCards(
                    locks: locks,
                    onRemove: remove,
                    noteBelow: title,
                  ),
                  for (final host in state.hosts)
                    PairedHostRow(
                      locks: locks,
                      host: host,
                      onRemove: remove,
                      onTap: () => widget.opened.add('tap ${host.id}'),
                      noteBelow: title,
                    ),
                ],
              ),
            );
          },
        ),
      ),
    ),
  );
}

/// A manager's gateway whose reads of a lock wait for the test.
class _HeldGateway extends ManagerGateway {
  /// When set, each read waits here, in the order begun.
  List<({String host, Completer<HostLock> answer})>? reads;

  @override
  Future<HostLock> hostLock(String context, String account, String host) {
    final reads = this.reads;
    if (reads == null) return super.hostLock(context, account, host);
    final answer = Completer<HostLock>();
    reads.add((host: host, answer: answer));
    return answer.future;
  }
}

ManagerGateway _gateway(
  Map<String, HostLock> locks, [
  ManagerGateway? gateway,
]) => (gateway ?? ManagerGateway())
  ..extraHosts = const [
    HostSummary(
      id: _truck,
      name: 'Truck',
      platform: 'macOS',
      status: HostStatus.connected,
      pairedOn: 'Truck',
    ),
    HostSummary(
      id: _mini,
      name: 'Mac mini',
      platform: 'macOS',
      status: HostStatus.available,
      pairedOn: 'this phone',
    ),
  ]
  ..hostLocks = {...locks};

/// Shows the page. Gives what Remove host and the rows were asked to open.
Future<List<String>> _show(WidgetTester tester, ManagerGateway gateway) async {
  final opened = <String>[];
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_Page(gateway, opened));
  await tester.pumpAndSettle();
  return opened;
}

HostLocks _held(WidgetTester tester) =>
    tester.state<_PageState>(find.byType(_Page)).locks!;

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Taps a button and stops while the note the change leaves still shows.
Future<void> _noted(WidgetTester tester, Finder button) async {
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _card(String host) => _key('locked-host-$host');
Finder _in(Finder row, String text) =>
    find.descendant(of: row, matching: find.text(text));
Finder _status(String host, String text) =>
    _in(_key('paired-host-status-$host'), text);
Future<void> _openRequest(WidgetTester tester, String host) =>
    _tap(tester, _key('locked-host-review-$host'));
Future<void> _options(WidgetTester tester, String host) =>
    _tap(tester, _key('host-options-$host'));
final _save = _key('sheet-save');
final _deny = _key('host-unlock-deny');
String? _problem(WidgetTester tester) =>
    tester.widget<Text>(_key('sheet-problem')).data;

/// A line of the host's sheet.
String? _line(WidgetTester tester, String line) =>
    tester.widget<Text>(_key('host-$line')).data;

/// What the host's sheet says of a locked host.
String? _locked(WidgetTester tester) => _line(tester, 'locked');
bool _untilLocked(WidgetTester tester) =>
    tester.widget<RadioGroup<bool>>(find.byType(RadioGroup<bool>)).groupValue!;

void main() {
  group('a host’s lock', () {
    test('is read as the phone is given it', () {
      final lock = HostLock.fromJson({
        'state': {
          'state': 'session',
          'since': _at2140.millisecondsSinceEpoch,
          'cause': 'grant',
          'sessions': [
            {
              'id': 'ses-1',
              'name': 'Claude Code in Astation',
              'project': 'truck-genie',
            },
          ],
        },
        'automatic': false,
        'request': {
          'id': 'u5',
          'by': 'session',
          'session': {'id': 'ses-2', 'name': 'Codex in Atem'},
        },
      });
      expect(lock.state!.state, HostLockMode.session);
      expect(lock.state!.since, _at2140.toUtc());
      expect(lock.state!.cause, HostLockCause.grant);
      expect(lock.state!.sessions, [_claude]);
      expect(lock.automatic, isFalse);
      expect(lock.request!.id, 'u5');
      expect(lock.request!.session, _codex);

      // What doesn't apply is absent.
      expect(lock.copied, isFalse);
      expect(HostLock.fromJson(const {'copied': true}).copied, isTrue);
      final nothing = HostLock.fromJson(const {});
      expect(nothing.state, isNull);
      expect(nothing.automatic, isTrue);
      expect(nothing.request, isNull);

      final restarted = HostUnlockRequest.fromJson(const {
        'id': 'u1',
        'by': 'auto',
        'change': 'oldKey',
      });
      expect(restarted.change, HostLockChange.oldKey);
      expect(restarted.session, isNull);
      final typed = HostUnlockRequest.fromJson(const {
        'id': 'u4',
        'by': 'person',
      });
      expect(typed.change, isNull);
      expect(typed.session, isNull);

      const state = {'state': 'locked', 'since': 0, 'cause': 'manager'};
      for (final bad in <Map<String, Object?>>[
        {'automatic': 'yes'},
        {'state': 'locked'},
        {
          'state': {...state, 'state': 'open'},
        },
        {
          'state': {...state, 'cause': 'sessionEnd'},
        },
        {
          'state': {...state, 'since': 'today'},
        },
        {
          'state': {
            ...state,
            'sessions': [
              {'id': 'ses-1'},
            ],
          },
        },
        {
          'request': {'id': '', 'by': 'person'},
        },
        {
          'request': {'id': 'u', 'by': 'agent'},
        },
        {
          'request': {'id': 'u', 'by': 'auto'},
        },
        {
          'request': {'id': 'u', 'by': 'auto', 'change': 'weather'},
        },
        {
          'request': {'id': 'u', 'by': 'session'},
        },
      ]) {
        expect(
          () => HostLock.fromJson(bad),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });

    test('names a state and what caused it as Atem writes them', () {
      expect(
        [for (final state in HostLockMode.values) state.name],
        ['locked', 'unlocked', 'session'],
      );
      expect(
        [for (final cause in HostLockCause.values) cause.wire],
        ['start', 'command', 'manager', 'removed', 'grant', 'session_end'],
      );
      expect(
        HostLockState.fromJson(const {
          'state': 'locked',
          'since': 0,
          'cause': 'session_end',
        }).cause,
        HostLockCause.sessionEnd,
      );
    });

    test('is locked unless its keys are open for every agent', () {
      expect(_byHand.isLocked, isTrue);
      // Open for one session only.
      expect(_forClaude.isLocked, isTrue);
      expect(_unlocked.isLocked, isFalse);
      // Nothing says.
      expect(const HostLock().isLocked, isNull);
      // A host that asks to be unlocked is locked, also before the phone has
      // its report.
      expect(
        const HostLock(
          request: HostUnlockRequest.auto('u1', HostLockChange.network),
        ).isLocked,
        isTrue,
      );
    });

    test('is unlocked automatically until that is turned off', () {
      expect(const HostLock().automatic, isTrue);
      expect(
        HostLock(state: _byHand.state, automatic: false).automatic,
        isFalse,
      );
      // An answer to its request leaves the rest as it was.
      final answered = HostLock(
        state: _agentAsks.state,
        automatic: false,
        request: _agentAsks.request,
      ).answered;
      expect(answered.request, isNull);
      expect(answered.state, _agentAsks.state);
      expect(answered.automatic, isFalse);
    });

    test('shows as Locked or Unlocked after the host’s status', () {
      const connected = HostStatus.connected;
      expect(HostLockPage.status(_byHand, connected), 'Connected · Locked');
      expect(HostLockPage.status(_unlocked, connected), 'Connected · Unlocked');
      expect(HostLockPage.status(_forClaude, connected), 'Connected · Locked');
      expect(
        HostLockPage.status(_restarted, HostStatus.available),
        'Available · Locked',
      );
      // An offline host shows only Offline.
      expect(HostLockPage.status(_byHand, HostStatus.offline), 'Offline');
      expect(HostLockPage.word(_byHand, HostStatus.offline), isNull);
      // Nothing says whether it is locked.
      expect(HostLockPage.status(const HostLock(), connected), 'Connected');
      expect(HostLockPage.status(null, connected), 'Connected');
      // Station hasn't said whether it reaches the host.
      expect(HostLockPage.status(_byHand, null), 'Locked');
      expect(HostLockPage.status(null, null), '');
    });

    test('says on the host’s sheet how it is locked', () {
      expect(
        HostLockPage.locked(_byHand),
        'Locked. Agents there can’t use credentials.',
      );
      expect(
        HostLockPage.locked(_restarted),
        'Locked. Agents there can’t use credentials.',
      );
      expect(
        HostLockPage.locked(_forClaude),
        'Locked, except for Claude Code in Astation. That ends when the agent stops.',
      );
      expect(
        HostLockPage.locked(
          HostLock(
            state: _state(
              HostLockMode.session,
              HostLockCause.grant,
              sessions: const [_claude, _codex],
            ),
          ),
        ),
        'Locked, except for Claude Code in Astation and Codex in Atem. That ends when the agent stops.',
      );
      expect(HostLockPage.locked(_unlocked), isNull);
      expect(HostLockPage.locked(const HostLock()), isNull);
      expect(HostLockPage.locked(null), isNull);
    });

    test('says of the latest change when, why and by whom', () {
      String changed(
        HostLockMode state,
        HostLockCause cause, [
        String? device,
      ]) => HostLockPage.changed(_state(state, cause), _when, device: device);
      expect(
        HostLockPage.changed(
          _state(HostLockMode.locked, HostLockCause.manager),
          _when,
          device: 'Mac mini',
          copied: true,
        ),
        'Locked by Astation at 9:40 PM, because another machine says it is this host.',
      );
      const locked = HostLockMode.locked;
      expect(
        [
          for (final cause in HostLockCause.values) changed(locked, cause),
          changed(locked, HostLockCause.manager, 'Mac mini'),
          changed(HostLockMode.unlocked, HostLockCause.grant),
          changed(HostLockMode.unlocked, HostLockCause.grant, 'this phone'),
          changed(HostLockMode.session, HostLockCause.grant, 'this phone'),
        ],
        [
          'Locked at 9:40 PM, when it restarted.',
          'Locked at 9:40 PM with atem cred lock.',
          'Locked by you at 9:40 PM.',
          'Locked at 9:40 PM.',
          'Locked at 9:40 PM.',
          'Locked at 9:40 PM, when the agent it was unlocked for stopped.',
          'Locked by you at 9:40 PM from Mac mini.',
          'Unlocked at 9:40 PM.',
          'Unlocked at 9:40 PM from this phone.',
          'Last unlocked at 9:40 PM from this phone.',
        ],
      );
    });

    test('names the machine proof the host gives', () {
      expect(
        [
          for (final kind in ['secure_enclave', 'tpm2', 'fingerprint', null])
            HostLockPage.machineProof(kind),
        ],
        [
          'Machine proof: Secure Enclave',
          'Machine proof: TPM',
          'Machine proof: Fingerprint (weaker)',
          null,
        ],
      );
    });

    test('says what Unlock automatically does', () {
      expect(HostLockPage.automatic, 'Unlock automatically');
      expect(
        HostLockPage.automaticText(true),
        'After a restart, unless something changed',
      );
      expect(HostLockPage.automaticButton(true), 'Turn off');
      expect(
        HostLockPage.automaticText(false),
        'It asks you after every restart',
      );
      expect(HostLockPage.automaticButton(false), 'Turn on');
      expect(
        HostLockPage.automaticReason('Truck', true),
        'Unlock Truck by itself after a restart',
      );
      expect(
        HostLockPage.automaticReason('Truck', false),
        'Stop unlocking Truck by itself after a restart',
      );
      expect(
        HostLockPage.didSetAutomatic('Truck', true),
        'Truck is unlocked by itself after a restart.',
      );
      expect(
        HostLockPage.didSetAutomatic('Truck', false),
        'Truck asks you after every restart.',
      );
    });

    test('says what locking stops, and what a change did', () {
      expect(HostLockPage.lockTitle('Truck'), 'Lock Truck?');
      expect(
        HostLockPage.lockText,
        'Its keys are cleared from memory. Agents there can’t use credentials, and memory doesn’t sync, until you unlock it here, on a Mac, or with atem cred unlock. Astation won’t unlock it by itself.',
      );
      expect(
        HostLockPage.lockNote(HostStatus.connected),
        'Agents signed in on the host itself keep running, and so do messages between hosts.',
      );
      expect(
        HostLockPage.lockNote(HostStatus.offline),
        'Agents signed in on the host itself keep running, and so do messages between hosts. It’s offline now, so it locks when it’s back.',
      );
      expect(HostLockPage.lockButton, 'Lock host');
      expect(
        HostLockPage.didLock('Truck', HostStatus.connected),
        'Truck is locked.',
      );
      expect(
        HostLockPage.didLock('CI Runner', HostStatus.offline),
        'CI Runner locks when it’s back online.',
      );
      expect(HostLockPage.unlockReason('Truck'), 'Unlock Truck');
      expect(
        HostLockPage.unlockReason('Truck', _claude),
        'Unlock Truck for Claude Code in Astation',
      );
      expect(HostLockPage.didUnlock('Truck'), 'Truck is unlocked.');
      expect(
        HostLockPage.didUnlock('Truck', _claude),
        'Truck is unlocked for Claude Code in Astation.',
      );
      expect(HostLockPage.didEnd('Truck'), 'Truck is locked for every agent.');
      expect(HostLockPage.denied, 'Denied. It stays locked.');
    });
  });

  group('an unlock request', () {
    test('says on its card who asks, or what changed', () {
      expect(HostLockPage.section, 'Locked hosts');
      expect(HostLockPage.cardTitle('Mac mini'), 'Mac mini is locked');
      expect(
        _restarted.request!.asks,
        'It restarted on a different network, so Astation didn’t unlock it by itself.',
      );
      expect(
        [for (final change in HostLockChange.values.skip(1)) change.sentence],
        [
          'Another machine says it is this host, so Astation didn’t unlock it by itself.',
          'It restarted on a different machine, so Astation didn’t unlock it by itself.',
          'Its key copy is more than 7 days old, so Astation didn’t unlock it by itself.',
          'It restarted and what changed couldn’t be checked, so Astation didn’t unlock it by itself.',
        ],
      );
      expect(
        _agentAsks.request!.asks,
        'Claude Code in Astation asks to unlock it.',
      );
      expect(
        const HostUnlockRequest.person('u4').asks,
        'Someone in a terminal on this host asks to unlock it.',
      );
    });

    test('from a restarted host says what changed', () {
      final sheet = _review(_restarted, 'Mac mini');
      expect(sheet.title, 'Unlock Mac mini?');
      expect(_lines(sheet), [
        'Asked by: Atem on this host, after a restart',
        'Locked: When it restarted at 9:12 PM',
        'What changed: A different network',
      ]);
      // The whole host or nothing.
      expect(sheet.choices, isEmpty);
      expect(sheet.unlocksFor(untilLocked: false), isNull);
      expect(
        sheet.text,
        'Agents there can use their credentials again, until you lock it. If you didn’t expect this, deny it.',
      );
      expect(sheet.offersRemove, isTrue);
      expect(
        [for (final change in HostLockChange.values.skip(1)) change.text],
        [
          'Another machine says it is this host',
          'A different machine',
          'Its key copy is more than 7 days old',
          'Astation couldn’t check',
        ],
      );
    });

    test('from an agent is for this session or until locked', () {
      final sheet = _review(_agentAsks, 'Truck');
      expect(sheet.title, 'Unlock Truck?');
      expect(_lines(sheet), [
        'Asked by: Claude Code in Astation, project truck-genie',
        'Locked: By you at 9:40 PM',
        'What changed: Nothing',
      ]);
      expect(HostUnlockReview.label, 'For how long?');
      expect(
        [for (final choice in sheet.choices) choice.title],
        ['This session', 'Until locked'],
      );
      expect(
        [for (final choice in sheet.choices) choice.detail],
        [
          'Only Claude Code in Astation, until it stops. Truck stays locked for everything else.',
          'Every agent on Truck, until you lock it.',
        ],
      );
      // This session is picked first.
      expect(
        [for (final choice in sheet.choices) choice.untilLocked],
        [false, true],
      );
      expect(sheet.unlocksFor(untilLocked: false), _claude);
      expect(sheet.unlocksFor(untilLocked: true), isNull);
      expect(sheet.text, 'If you didn’t expect this, deny it.');
      expect(sheet.offersRemove, isFalse);
    });

    test('says only what is known', () {
      const terminal = HostUnlockRequest.person('u4');
      final typed = HostLock(
        state: _state(HostLockMode.locked, HostLockCause.command),
        request: terminal,
      );
      // It gave no reason.
      expect(_lines(_review(typed, 'Truck')), [
        'Asked by: Someone in a terminal on this host',
        'Locked: With atem cred lock at 9:40 PM',
        'What changed: Nothing',
      ]);
      expect(_review(typed, 'Truck').choices, isEmpty);
      expect(_review(typed, 'Truck').offersRemove, isTrue);
      // The phone has no report from the host.
      expect(_lines(_review(const HostLock(request: terminal), 'Mac mini')), [
        'Asked by: Someone in a terminal on this host',
        'What changed: Nothing',
      ]);
      // The host isn't locked for every session, and the session has no
      // project.
      final asked = HostLock(
        state: _forClaude.state,
        request: const HostUnlockRequest.session('u5', _codex),
      );
      expect(_lines(_review(asked, 'Truck')), [
        'Asked by: Codex in Atem',
        'What changed: Nothing',
      ]);
    });

    test('says how and when the host was locked', () {
      String? since(HostLockCause cause, [DateTime? at]) => HostLockPage.since(
        _state(HostLockMode.locked, cause, since: at),
        _when,
      );
      expect(since(HostLockCause.start), 'When it restarted at 9:40 PM');
      expect(since(HostLockCause.start, _dec21), 'When it restarted on Dec 21');
      expect(since(HostLockCause.manager), 'By you at 9:40 PM');
      expect(since(HostLockCause.command), 'With atem cred lock at 9:40 PM');
      expect(since(HostLockCause.sessionEnd), 'At 9:40 PM');
      expect(since(HostLockCause.sessionEnd, _dec21), 'On Dec 21');
      expect(HostLockPage.since(null, _when), isNull);
      expect(HostLockPage.since(_unlocked.state, _when), isNull);
    });
  });

  testWidgets('a time reads as a sentence has it', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    final dates = MaterialLocalizations.of(
      tester.element(find.byType(SizedBox)),
    );
    expect(lockTime(_at2112, _now, dates), 'at 9:12 PM');
    expect(lockTime(_at2112.toUtc(), _now, dates), 'at 9:12 PM');
    expect(lockTime(_dec21, _now, dates), 'on Dec 21');
  });

  testWidgets('each host that asks to be unlocked is a card', (tester) async {
    final gateway = _gateway({
      _mini: _restarted,
      _genie: _agentAsks,
      _truck: _byHand,
    });
    await _show(tester, gateway);
    expect(find.text('LOCKED HOSTS'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.text('Review'), findsNWidgets(2));
    expect(_in(_card(_mini), 'Mac mini is locked'), findsOneWidget);
    expect(
      _in(
        _card(_mini),
        'It restarted on a different network, so Astation didn’t unlock it by itself.',
      ),
      findsOneWidget,
    );
    expect(_in(_card(_genie), 'Genie is locked'), findsOneWidget);
    expect(
      _in(_card(_genie), 'Claude Code in Astation asks to unlock it.'),
      findsOneWidget,
    );
    // Locked with nothing to answer.
    expect(_card(_truck), findsNothing);

    // Only a manager sees them.
    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    expect(find.text('LOCKED HOSTS'), findsNothing);
    expect(find.text('Review'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('no host asks: no Locked hosts', (tester) async {
    final gateway = _gateway({_truck: _byHand, _genie: _unlocked});
    await _show(tester, gateway);
    expect(find.text('LOCKED HOSTS'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a restarted host’s request says what changed, and an approval '
      'unlocks the host', (tester) async {
    final gateway = _gateway({_mini: _restarted});
    await _show(tester, gateway);
    expect(_status(_mini, 'Available · Locked'), findsOneWidget);
    await _openRequest(tester, _mini);
    expect(find.text('Unlock Mac mini?'), findsOneWidget);
    expect(
      _in(_key('unlock-line-Asked by'), 'Atem on this host, after a restart'),
      findsOneWidget,
    );
    expect(
      _in(_key('unlock-line-Locked'), 'When it restarted at 9:12 PM'),
      findsOneWidget,
    );
    expect(
      _in(_key('unlock-line-What changed'), 'A different network'),
      findsOneWidget,
    );
    // No session asked, so there is nothing to choose.
    expect(find.text('For how long?'), findsNothing);
    expect(find.byType(RadioGroup<bool>), findsNothing);
    expect(
      find.text(
        'Agents there can use their credentials again, until you lock it. If you didn’t expect this, deny it.',
      ),
      findsOneWidget,
    );
    expect(find.text('Approve with fingerprint'), findsOneWidget);
    expect(find.text('Deny'), findsOneWidget);
    expect(find.text('Remove host'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    await _noted(tester, _save);
    expect(gateway.lockChanges, [
      (host: _mini, change: 'unlock', reason: 'Unlock Mac mini'),
    ]);
    expect(find.text('Mac mini is unlocked.'), findsOneWidget);
    // The note shows under the page's title.
    expect(
      tester.getRect(_key('note')).top,
      greaterThan(tester.getRect(find.text('Astation')).bottom),
    );
    await tester.pumpAndSettle();
    expect(_save, findsNothing);
    expect(_card(_mini), findsNothing);
    expect(find.text('LOCKED HOSTS'), findsNothing);
    expect(_status(_mini, 'Available · Unlocked'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an agent’s request is approved for this session, or until '
      'locked', (tester) async {
    final gateway = _gateway({_genie: _agentAsks, _truck: _agentAsks});
    await _show(tester, gateway);
    await _openRequest(tester, _genie);
    expect(find.text('Unlock Genie?'), findsOneWidget);
    expect(
      _in(
        _key('unlock-line-Asked by'),
        'Claude Code in Astation, project truck-genie',
      ),
      findsOneWidget,
    );
    expect(
      _in(_key('unlock-line-Locked'), 'By you at 9:40 PM'),
      findsOneWidget,
    );
    expect(_in(_key('unlock-line-What changed'), 'Nothing'), findsOneWidget);
    expect(find.text('For how long?'), findsOneWidget);
    expect(_untilLocked(tester), isFalse);
    expect(_in(_key('unlock-this-session'), 'This session'), findsOneWidget);
    expect(
      _in(
        _key('unlock-this-session'),
        'Only Claude Code in Astation, until it stops. Genie stays locked for everything else.',
      ),
      findsOneWidget,
    );
    expect(_in(_key('unlock-until-locked'), 'Until locked'), findsOneWidget);
    expect(
      _in(
        _key('unlock-until-locked'),
        'Every agent on Genie, until you lock it.',
      ),
      findsOneWidget,
    );
    expect(find.text('If you didn’t expect this, deny it.'), findsOneWidget);
    // Remove host is for a request no session made.
    expect(find.text('Remove host'), findsNothing);

    // This session is picked for the owner.
    await _noted(tester, _save);
    expect(gateway.lockChanges, [
      (
        host: _genie,
        change: 'unlock ses-1',
        reason: 'Unlock Genie for Claude Code in Astation',
      ),
    ]);
    expect(
      find.text('Genie is unlocked for Claude Code in Astation.'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(_card(_genie), findsNothing);
    // It stays locked for everything else.
    expect(_status(_genie, 'Connected · Locked'), findsOneWidget);

    await _openRequest(tester, _truck);
    await _tap(tester, _key('unlock-until-locked'));
    expect(_untilLocked(tester), isTrue);
    await _noted(tester, _save);
    expect(gateway.lockChanges.last, (
      host: _truck,
      change: 'unlock',
      reason: 'Unlock Truck',
    ));
    expect(find.text('Truck is unlocked.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_card(_truck), findsNothing);
    expect(_status(_truck, 'Connected · Unlocked'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Deny needs no check on the device, and the host stays locked', (
    tester,
  ) async {
    final gateway = _gateway({_mini: _restarted, _genie: _agentAsks});
    await _show(tester, gateway);
    await _openRequest(tester, _mini);
    await _noted(tester, _deny);
    expect(gateway.lockChanges, [
      (host: _mini, change: 'deny u1', reason: null),
    ]);
    expect(find.text('Denied. It stays locked.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_save, findsNothing);
    expect(_card(_mini), findsNothing);
    expect(_card(_genie), findsOneWidget);
    expect(_status(_mini, 'Available · Locked'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an approval that isn’t confirmed leaves the request open', (
    tester,
  ) async {
    final gateway = _gateway({_mini: _restarted});
    await _show(tester, gateway);
    gateway.lockFailure = 'Nothing was unlocked.';
    await _openRequest(tester, _mini);
    await _tap(tester, _save);
    expect(_problem(tester), 'Nothing was unlocked.');
    expect(gateway.lockChanges, isEmpty);
    expect(_card(_mini), findsOneWidget);

    // The same sheet answers once the check passes.
    gateway.lockFailure = null;
    await _noted(tester, _save);
    expect(gateway.lockChanges.single.change, 'unlock');
    await tester.pumpAndSettle();
    expect(_card(_mini), findsNothing);
    await gateway.dispose();
  });

  testWidgets('Cancel answers nothing, and Remove host opens it', (
    tester,
  ) async {
    final gateway = _gateway({_mini: _restarted});
    final opened = await _show(tester, gateway);
    await _openRequest(tester, _mini);
    await _tap(tester, find.text('Cancel'));
    expect(_save, findsNothing);
    expect(gateway.lockChanges, isEmpty);
    expect(_card(_mini), findsOneWidget);

    // The caller opens Remove host, and the request stays.
    await _openRequest(tester, _mini);
    await _tap(tester, _key('host-unlock-remove'));
    expect(opened, ['remove $_mini']);
    expect(_save, findsNothing);
    expect(gateway.lockChanges, isEmpty);
    expect(_card(_mini), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a request answered elsewhere closes its sheet', (tester) async {
    final gateway = _gateway({_mini: _restarted, _truck: _unlocked});
    await _show(tester, gateway);
    await _openRequest(tester, _mini);

    // Another host's lock changes nothing here.
    gateway.hostLocks[_truck] = _byHand;
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(find.text('Unlock Mac mini?'), findsOneWidget);

    gateway.hostLocks[_mini] = _unlocked;
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(find.text('Unlock Mac mini?'), findsNothing);
    expect(_card(_mini), findsNothing);
    expect(gateway.lockChanges, isEmpty);
    await gateway.dispose();
  });

  testWidgets('a paired host’s row says Locked or Unlocked after its status', (
    tester,
  ) async {
    final gateway = _gateway({
      _truck: _unlocked,
      _genie: _forClaude,
      _mini: _restarted,
      _studio: _byHand,
    });
    final opened = await _show(tester, gateway);
    expect(_status(_truck, 'Connected · Unlocked'), findsOneWidget);
    expect(_status(_genie, 'Connected · Locked'), findsOneWidget);
    expect(_status(_mini, 'Available · Locked'), findsOneWidget);
    // An offline host shows only Offline.
    expect(_status(_studio, 'Offline'), findsOneWidget);
    expect(find.byTooltip('Options for Truck'), findsOneWidget);

    // The row's own tap stays.
    await _tap(tester, find.text('Truck'));
    expect(opened, ['tap $_truck']);

    // A host that has reported nothing says neither.
    gateway.hostLocks.remove(_truck);
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(_status(_truck, 'Connected'), findsOneWidget);

    // Only a manager sees a lock.
    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    expect(_status(_genie, 'Connected'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a host’s sheet locks it once the owner has read what stops', (
    tester,
  ) async {
    final gateway = _gateway({_truck: _unlocked});
    final opened = await _show(tester, gateway);
    await _options(tester, _truck);
    expect(find.text('Truck'), findsNWidgets(2), reason: 'the row and sheet');
    expect(find.text('Paired on Truck'), findsOneWidget);
    expect(_key('host-locked'), findsNothing);
    expect(find.text('Lock host'), findsOneWidget);
    expect(find.text('Unlock host'), findsNothing);
    expect(find.text('End now'), findsNothing);
    expect(_in(_key('host-automatic'), 'Unlock automatically'), findsOneWidget);
    expect(
      _in(_key('host-automatic'), 'After a restart, unless something changed'),
      findsOneWidget,
    );
    expect(_in(_key('host-automatic'), 'Turn off'), findsOneWidget);
    expect(find.text('Remove host'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    await _tap(tester, _key('host-lock'));
    expect(find.text('Lock Truck?'), findsOneWidget);
    expect(find.text(HostLockPage.lockText), findsOneWidget);
    expect(
      find.text(
        'Agents signed in on the host itself keep running, and so do messages between hosts.',
      ),
      findsOneWidget,
    );
    // Nothing is locked until the owner says so.
    expect(gateway.lockChanges, isEmpty);
    await _tap(tester, find.text('Cancel'));
    expect(gateway.lockChanges, isEmpty);

    await _options(tester, _truck);
    await _tap(tester, _key('host-lock'));
    await _noted(tester, _save);
    expect(gateway.lockChanges, [(host: _truck, change: 'lock', reason: null)]);
    expect(find.text('Truck is locked.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(_save, findsNothing);
    expect(_status(_truck, 'Connected · Locked'), findsOneWidget);

    await _options(tester, _truck);
    expect(_locked(tester), 'Locked. Agents there can’t use credentials.');
    expect(find.text('Unlock host'), findsOneWidget);
    expect(find.text('Lock host'), findsNothing);
    expect(find.text('End now'), findsNothing);

    // The caller opens Remove host.
    await _tap(tester, _key('host-remove'));
    expect(opened, ['remove $_truck']);
    expect(find.text('Unlock host'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a host’s sheet says its proof and its latest change', (
    tester,
  ) async {
    final gateway =
        _gateway({
            _truck: HostLock(
              state: _state(
                HostLockMode.locked,
                HostLockCause.manager,
                since: _dec21,
                by: 'dev-mac',
              ),
            ),
            _mini: HostLock(
              state: _state(
                HostLockMode.unlocked,
                HostLockCause.grant,
                by: 'preview-device',
              ),
            ),
          })
          ..extraHosts = const [
            HostSummary(
              id: _truck,
              name: 'Truck',
              platform: 'macOS',
              status: HostStatus.connected,
              machineProof: 'secure_enclave',
            ),
            HostSummary(
              id: _mini,
              name: 'Mac mini',
              platform: 'macOS',
              status: HostStatus.available,
              machineProof: 'fingerprint',
            ),
          ]
          ..devices = [
            TrustedDevice('1' * 64, '2' * 64, 'dev-mac', const [
              'manage',
              'view',
            ], name: 'Mac mini'),
          ];
    await _show(tester, gateway);
    await _options(tester, _truck);
    expect(_line(tester, 'machine'), 'Machine proof: Secure Enclave');
    expect(_line(tester, 'changed'), 'Locked by you on Dec 21 from Mac mini.');
    await _tap(tester, find.text('Cancel'));

    await _options(tester, _mini);
    expect(_line(tester, 'machine'), 'Machine proof: Fingerprint (weaker)');
    expect(_line(tester, 'changed'), 'Unlocked at 9:40 PM from this phone.');
    await gateway.dispose();
  });

  testWidgets('an offline host’s sheet keeps the last change it reported', (
    tester,
  ) async {
    final gateway = _gateway({_truck: _byHand});
    Future<void> set(HostStatus status) async {
      gateway
        ..extraHosts = [
          HostSummary(
            id: _truck,
            name: 'Truck',
            platform: 'macOS',
            status: status,
          ),
        ]
        ..emit();
      await _held(tester).read();
      await tester.pumpAndSettle();
    }

    await _show(tester, gateway);
    // The link closed, so nothing says how Truck is locked now.
    gateway.hostLocks.remove(_truck);
    await set(HostStatus.offline);
    expect(_status(_truck, 'Offline'), findsOneWidget);
    await _options(tester, _truck);
    expect(_line(tester, 'changed'), 'Locked by you at 9:40 PM.');
    expect(_key('host-locked'), findsNothing);
    await _tap(tester, find.text('Cancel'));

    // A page opened later in this run says it too.
    final page = tester.state<_PageState>(find.byType(_Page));
    final later = HostLocks(page.controller, page.controller.snapshot!);
    addTearDown(later.dispose);
    final truck = page.controller.host(_truck)!;
    expect(later.of(truck), isNull);
    expect(later.changed(truck)?.state, _byHand.state);

    // Studio reported nothing in this run.
    await _options(tester, _studio);
    expect(_key('host-changed'), findsNothing);
    await _tap(tester, find.text('Cancel'));

    // Back, Truck can be locked another way by now.
    await set(HostStatus.available);
    await _options(tester, _truck);
    expect(_key('host-changed'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('an offline host locks when it is back', (tester) async {
    final gateway = _gateway(const {});
    await _show(tester, gateway);
    await _options(tester, _studio);
    // Studio paired with no device named.
    expect(find.textContaining('Paired on'), findsNothing);
    await _tap(tester, _key('host-lock'));
    expect(find.text('Lock Studio?'), findsOneWidget);
    expect(
      find.text(
        'Agents signed in on the host itself keep running, and so do messages between hosts. It’s offline now, so it locks when it’s back.',
      ),
      findsOneWidget,
    );
    await _noted(tester, _save);
    expect(gateway.lockChanges, [
      (host: _studio, change: 'lock', reason: null),
    ]);
    expect(find.text('Studio locks when it’s back online.'), findsOneWidget);
    await tester.pumpAndSettle();
    // It shows Locked once the host says so.
    expect(_status(_studio, 'Offline'), findsOneWidget);
    await _options(tester, _studio);
    expect(find.text('Lock host'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('Unlock host unlocks it for every agent, with one check on the '
      'device', (tester) async {
    final gateway = _gateway({_truck: _byHand, _mini: _restarted});
    await _show(tester, gateway);
    await _options(tester, _truck);
    await _noted(tester, _key('host-unlock'));
    expect(gateway.lockChanges, [
      (host: _truck, change: 'unlock', reason: 'Unlock Truck'),
    ]);
    expect(find.text('Truck is unlocked.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('Unlock host'), findsNothing);
    expect(_status(_truck, 'Connected · Unlocked'), findsOneWidget);

    // A host that asks is unlocked the same way, and its card goes.
    await _options(tester, _mini);
    expect(find.text('Paired on this phone'), findsOneWidget);
    await _noted(tester, _key('host-unlock'));
    expect(gateway.lockChanges.last, (
      host: _mini,
      change: 'unlock',
      reason: 'Unlock Mac mini',
    ));
    await tester.pumpAndSettle();
    expect(_card(_mini), findsNothing);
    expect(_status(_mini, 'Available · Unlocked'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('End now locks a host that was unlocked for one session', (
    tester,
  ) async {
    final gateway = _gateway({_genie: _forClaude});
    await _show(tester, gateway);
    await _options(tester, _genie);
    expect(
      _locked(tester),
      'Locked, except for Claude Code in Astation. That ends when the agent stops.',
    );
    expect(find.text('Unlock host'), findsOneWidget);
    expect(find.text('End now'), findsOneWidget);
    await _noted(tester, _key('host-end-now'));
    expect(gateway.lockChanges, [(host: _genie, change: 'end', reason: null)]);
    expect(find.text('Genie is locked for every agent.'), findsOneWidget);
    await tester.pumpAndSettle();

    await _options(tester, _genie);
    expect(_locked(tester), 'Locked. Agents there can’t use credentials.');
    expect(find.text('End now'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('Unlock automatically is turned off and on, each with the '
      'check’s text', (tester) async {
    final gateway = _gateway({_truck: _unlocked});
    await _show(tester, gateway);
    await _options(tester, _truck);
    await _noted(tester, _key('host-automatic-change'));
    expect(gateway.lockChanges, [
      (
        host: _truck,
        change: 'automatic off',
        reason: 'Stop unlocking Truck by itself after a restart',
      ),
    ]);
    expect(find.text('Truck asks you after every restart.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('Unlock automatically'), findsNothing);

    await _options(tester, _truck);
    expect(
      _in(_key('host-automatic'), 'It asks you after every restart'),
      findsOneWidget,
    );
    expect(_in(_key('host-automatic'), 'Turn on'), findsOneWidget);
    await _noted(tester, _key('host-automatic-change'));
    expect(gateway.lockChanges.last, (
      host: _truck,
      change: 'automatic on',
      reason: 'Unlock Truck by itself after a restart',
    ));
    expect(
      find.text('Truck is unlocked by itself after a restart.'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();

    // On also for a host that has reported nothing.
    await _options(tester, _studio);
    expect(_in(_key('host-automatic'), 'Turn off'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a change that doesn’t go says why', (tester) async {
    final gateway = _gateway({_truck: _byHand, _genie: _unlocked});
    await _show(tester, gateway);
    gateway.lockFailure = 'Nothing was unlocked.';
    await _options(tester, _truck);
    await _noted(tester, _key('host-unlock'));
    expect(find.text('Nothing was unlocked.'), findsOneWidget);
    expect(find.text('Truck is unlocked.'), findsNothing);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(_status(_truck, 'Connected · Locked'), findsOneWidget);

    // A sheet of its own keeps it, and goes on from there.
    gateway.lockFailure = 'Genie can’t be reached.';
    await _options(tester, _genie);
    await _tap(tester, _key('host-lock'));
    await _tap(tester, _save);
    expect(_problem(tester), 'Genie can’t be reached.');
    expect(_status(_genie, 'Connected · Unlocked'), findsOneWidget);
    gateway.lockFailure = null;
    await _noted(tester, _save);
    expect(find.text('Genie is locked.'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(gateway.lockChanges, [(host: _genie, change: 'lock', reason: null)]);
    expect(_status(_genie, 'Connected · Locked'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a lock that can’t be read stays as it was', (tester) async {
    final gateway = _gateway({_truck: _byHand});
    await _show(tester, gateway);
    gateway
      ..lockReadFailure = 'Truck can’t be reached.'
      ..hostLocks[_truck] = _unlocked;
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(_status(_truck, 'Connected · Locked'), findsOneWidget);

    gateway.lockReadFailure = null;
    await _held(tester).read();
    await tester.pumpAndSettle();
    expect(_status(_truck, 'Connected · Unlocked'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a read begun before a change doesn’t undo what it left', (
    tester,
  ) async {
    final gateway = _HeldGateway();
    await _show(tester, _gateway({_mini: _restarted}, gateway));
    expect(_card(_mini), findsOneWidget);
    // Answers each waiting read with what [mini] says, and nothing of the
    // other hosts.
    void answer(
      List<({String host, Completer<HostLock> answer})> reads,
      HostLock mini,
    ) {
      for (final read in reads) {
        read.answer.complete(read.host == _mini ? mini : const HostLock());
      }
    }

    // The read holds what the host said before the answer.
    final reads = gateway.reads = [];
    final reading = _held(tester).read();
    final before = [...reads];
    await _openRequest(tester, _mini);
    await tester.tap(_deny);
    await tester.pump();
    // The read after the denial fails, and the one before it answers.
    answer(before, _restarted);
    reads.last.answer.completeError(StateError('unreachable'));
    await reading;
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(gateway.lockChanges.single.change, 'deny u1');
    expect(_card(_mini), findsNothing);
    expect(_status(_mini, 'Available · Locked'), findsOneWidget);

    // Nor does an older read's answer replace a newer one's.
    reads.clear();
    final older = _held(tester).read();
    final first = [...reads];
    reads.clear();
    final newer = _held(tester).read();
    answer(reads, _unlocked);
    await newer;
    answer(first, _byHand);
    await older;
    await tester.pumpAndSettle();
    expect(_status(_mini, 'Available · Unlocked'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a change that is refused reads the lock again', (tester) async {
    final gateway = _HeldGateway();
    await _show(tester, _gateway({_mini: _restarted}, gateway));
    final locks = _held(tester);
    final mini = locks.controller.snapshot!.hosts.firstWhere(
      (host) => host.id == _mini,
    );
    // A read is on its way when the change is refused.
    final reads = gateway.reads = [];
    final reading = locks.read();
    final before = [...reads];
    reads.clear();
    gateway.lockFailure = 'This wasn’t confirmed.';
    await expectLater(locks.lock(mini), throwsA(isA<GatewayFailure>()));
    for (final read in before) {
      read.answer.complete(read.host == _mini ? _byHand : const HostLock());
    }
    await reading;
    // The earlier read's answer is set aside, and the one made again counts.
    expect(reads.map((read) => read.host), [_mini]);
    reads.single.answer.complete(_unlocked);
    await tester.pumpAndSettle();
    expect(_status(_mini, 'Available · Unlocked'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('an unlock that went leaves no request, even when unread', (
    tester,
  ) async {
    final gateway = _gateway({_mini: _restarted});
    await _show(tester, gateway);
    expect(_card(_mini), findsOneWidget);
    final locks = _held(tester);
    final mini = locks.controller.snapshot!.hosts.firstWhere(
      (host) => host.id == _mini,
    );
    gateway.lockReadFailure = 'Mac mini can’t be reached.';
    await locks.unlock(mini);
    await tester.pumpAndSettle();
    expect(gateway.lockChanges.single.change, 'unlock');
    expect(locks.asking, isEmpty);
    expect(_card(_mini), findsNothing);
    await gateway.dispose();
  });

  testWidgets('a phone that stopped managing the account changes nothing', (
    tester,
  ) async {
    final gateway = _gateway({_mini: _restarted});
    await _show(tester, gateway);
    await _openRequest(tester, _mini);
    gateway
      ..managesList = false
      ..emit();
    await tester.pumpAndSettle();
    await _tap(tester, _save);
    expect(_problem(tester), 'Open the page again.');
    await _tap(tester, _deny);
    expect(_problem(tester), 'Open the page again.');
    expect(gateway.lockChanges, isEmpty);
    await gateway.dispose();
  });
}
