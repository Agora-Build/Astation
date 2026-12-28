import 'dart:async';

import 'package:astation_mobile/src/account_project.dart';
import 'package:astation_mobile/src/activity.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/message_status.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/projects.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'open_target_test.dart' show ManagerGateway;

const _truck = 'Truck-1a2b3c4d';
const _genie = 'genie-preview';
const _studio = 'studio-preview';
const _hosts = {_genie: 'Genie', _studio: 'Studio', _truck: 'Truck'};

const _projects = [
  AccountProject(
    id: 'p1',
    name: 'truck-genie',
    address: 'truck-genie',
    hosts: [_truck, _genie],
    messaging: true,
  ),
  AccountProject(
    id: 'p2',
    name: 'truck-studio',
    address: 'truck-studio',
    hosts: [_truck, _studio],
    messaging: true,
  ),
  AccountProject(
    id: 'p3',
    name: 'Quiet',
    address: 'Quiet',
    hosts: [_truck, _genie],
    messaging: false,
  ),
];

final _t0 = DateTime.utc(2026, 12, 24, 6);

/// A task from Truck to Genie, unless told otherwise.
ActivityEntry _entry(
  String id, {
  MessageKind kind = MessageKind.task,
  MessageStatus status = MessageStatus.sent,
  String? reason,
  int n = 0,
  String from = 'host:$_truck',
  String? to = _genie,
  int minutes = 0,
}) => ActivityEntry(
  id: id,
  kind: kind,
  from: from,
  host: to,
  project: 'p1',
  status: status,
  reason: reason,
  n: n,
  createdAt: _t0.add(Duration(minutes: minutes)),
);

ActivityEntry _message(
  String id, {
  MessageStatus status = MessageStatus.sent,
  String? reason,
  int n = 0,
  String from = 'host:$_truck',
  String? to = _genie,
  int minutes = 0,
}) => _entry(
  id,
  kind: MessageKind.message,
  status: status,
  reason: reason,
  n: n,
  from: from,
  to: to,
  minutes: minutes,
);

ActivityAnswer _page(
  List<ActivityEntry> entries,
  int next, {
  bool more = false,
}) => (entries: entries, next: next, more: more);

const _decision = 'b19e04d7-3c1a-4f6e-9a52-0d4c7be81f20';

/// What Truck lists for truck-genie, as the mock shows it: a task waiting
/// for a decision, a message that waits, a finished task, a failed one, a
/// read message and a cancelled task.
final _listed = [
  _entry('77aa0001', status: MessageStatus.cancelled, reason: 'by owner', n: 3),
  _message(
    '93d2aa01',
    status: MessageStatus.consumed,
    n: 2,
    from: 'host:$_genie',
    to: _truck,
    minutes: 1,
  ),
  _entry(
    'c4417f0e',
    status: MessageStatus.paused,
    reason: 'failed',
    n: 4,
    minutes: 2,
  ),
  _entry('5a0c7e12', status: MessageStatus.completed, n: 5, minutes: 3),
  _message(
    'fc116ea5',
    status: MessageStatus.delivered,
    reason: 'agent not ready',
    n: 1,
    minutes: 4,
  ),
  _entry(
    _decision,
    status: MessageStatus.paused,
    reason: 'needs a decision',
    n: 4,
    from: 'host:$_genie',
    to: _truck,
    minutes: 5,
  ),
];

/// Projects as Account would show it, on a manager phone with Genie, Studio
/// (offline) and Truck.
class _Page extends StatefulWidget {
  const _Page(this.gateway);
  final ManagerGateway gateway;

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  late final controller = WorkspaceController(widget.gateway);
  WorkspaceSnapshot? reviewed;

  @override
  void initState() {
    super.initState();
    unawaited(controller.start());
  }

  @override
  void dispose() {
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
            reviewed ??= controller.snapshot;
            final opened = reviewed;
            return opened == null
                ? const SizedBox.shrink()
                : ProjectsPage(
                    controller: controller,
                    reviewed: opened,
                    onBack: () {},
                  );
          },
        ),
      ),
    ),
  );
}

ManagerGateway _gateway({
  List<ActivityEntry>? truck,
  HostStatus status = HostStatus.connected,
}) => ManagerGateway()
  ..extraHosts = [
    HostSummary(id: _truck, name: 'Truck', platform: 'macOS', status: status),
  ]
  ..projects = _projects
  ..activityPages['$_truck 0'] = _page(truck ?? _listed, 9);

/// A project's page, on Activity.
Future<void> _open(
  WidgetTester tester,
  ManagerGateway gateway, {
  String project = 'p1',
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_Page(gateway));
  await tester.pumpAndSettle();
  await _tap(tester, _key('project-$project'));
  await _tap(tester, find.text('Activity'));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _row(String id, [String host = _genie]) => _key('entry-$id $host');
Finder _in(Finder row, String text) =>
    find.descendant(of: row, matching: find.text(text));
Finder _button(Finder row, String title) => find.descendant(
  of: row,
  matching: find.widgetWithText(OutlinedButton, title),
);

/// The rows' items, in the order they show.
List<String> _rows(WidgetTester tester) => [
  for (final key
      in tester
          .widgetList(
            find.byWidgetPredicate((widget) => widget.key is ValueKey<String>),
          )
          .map((widget) => (widget.key! as ValueKey<String>).value))
    if (key.startsWith('entry-'))
      key.substring('entry-'.length).split(' ').first,
];

/// A row's buttons, in order.
List<String> _buttons(WidgetTester tester, Finder row) => [
  for (final button in tester.widgetList<OutlinedButton>(
    find.descendant(of: row, matching: find.byType(OutlinedButton)),
  ))
    (button.child! as Text).data!,
];

/// The colors of a row's step bar.
List<Color?> _bar(WidgetTester tester, Finder row) => [
  for (final step in tester.widgetList<Container>(
    find.descendant(
      of: find.descendant(of: row, matching: _key('steps')),
      matching: find.byType(Container),
    ),
  ))
    (step.decoration! as BoxDecoration).color,
];

void main() {
  group('a message or a task', () {
    test('has a status that is its lowercase name on the wire', () {
      expect(
        [for (final status in MessageStatus.values) status.name],
        [
          'sent',
          'relayed',
          'delivered',
          'consumed',
          'working',
          'paused',
          'completed',
          'cancelled',
        ],
      );
      expect(
        [for (final status in MessageStatus.values) status.label],
        [
          'Sent',
          'Relayed',
          'Delivered',
          'Consumed',
          'Working',
          'Paused',
          'Completed',
          'Cancelled',
        ],
      );
      expect(
        [for (final kind in MessageKind.values) kind.name],
        ['message', 'task'],
      );
    });

    test('is read as the gateway hands it over', () {
      final entry = ActivityEntry.fromJson({
        'id': _decision,
        'kind': 'task',
        'from': 'host:$_genie',
        'host': _truck,
        'project': 'p1',
        'status': 'paused',
        'reason': 'needs a decision',
        'n': 4,
        'createdAt': _t0.millisecondsSinceEpoch,
      });
      expect(entry.id, _decision);
      expect(entry.kind, MessageKind.task);
      expect(entry.from, 'host:$_genie');
      expect(entry.host, _truck);
      expect(entry.project, 'p1');
      expect(entry.status, MessageStatus.paused);
      expect(entry.reason, 'needs a decision');
      expect(entry.n, 4);
      expect(entry.createdAt, _t0);

      // To the people in Astation, with no project and no reason.
      final note = ActivityEntry.fromJson({
        'id': 'fc116ea5',
        'kind': 'message',
        'from': 'host:$_truck',
        'status': 'sent',
        'n': 0,
        'createdAt': 0,
      });
      expect(note.host, isNull);
      expect(note.project, isNull);
      expect(note.reason, isNull);

      Map<String, Object?> json([Map<String, Object?> changed = const {}]) => {
        'id': 'fc116ea5',
        'kind': 'message',
        'from': 'host:$_truck',
        'host': _genie,
        'status': 'sent',
        'n': 0,
        'createdAt': 0,
        ...changed,
      };
      expect(ActivityEntry.fromJson(json()).row, 'fc116ea5 $_genie');
      for (final bad in [
        {'id': ''},
        {'kind': 'ping'},
        {'from': null},
        {'host': 7},
        // There is no Failed status, and a status is lowercase.
        {'status': 'failed'},
        {'status': 'Paused'},
        {'reason': 3},
        {'n': -1},
        {'n': '1'},
        {'createdAt': '22:41'},
      ]) {
        expect(
          () => ActivityEntry.fromJson(json(bad)),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });

    test('ends at Consumed for a message, and at Completed or Cancelled', () {
      expect(
        _message('m', status: MessageStatus.consumed, n: 2).isFinal,
        isTrue,
      );
      // A task goes on past Consumed.
      expect(
        _entry('t', status: MessageStatus.consumed, n: 2).isFinal,
        isFalse,
      );
      expect(
        _entry('t', status: MessageStatus.completed, n: 5).isFinal,
        isTrue,
      );
      expect(
        _entry(
          't',
          status: MessageStatus.cancelled,
          reason: 'by sender',
        ).isFinal,
        isTrue,
      );
      expect(
        _message(
          'm',
          status: MessageStatus.cancelled,
          reason: 'expired',
        ).isFinal,
        isTrue,
      );
      for (final status in [
        MessageStatus.sent,
        MessageStatus.relayed,
        MessageStatus.delivered,
        MessageStatus.working,
        MessageStatus.paused,
      ]) {
        expect(
          _entry('t', status: status).isFinal,
          isFalse,
          reason: status.name,
        );
      }
    });

    test('offers Cancel until it is finished', () {
      const cancel = [MessageAction.cancel];
      for (final status in [
        MessageStatus.sent,
        MessageStatus.relayed,
        MessageStatus.delivered,
      ]) {
        expect(_message('m', status: status).actions, cancel);
        expect(_entry('t', status: status).actions, cancel);
      }
      // A message can be cancelled until Consumed.
      expect(
        _message('m', status: MessageStatus.consumed, n: 2).actions,
        isEmpty,
      );
      expect(_entry('t', status: MessageStatus.consumed, n: 2).actions, cancel);
      // Cancelling a Working task interrupts the turn.
      expect(_entry('t', status: MessageStatus.working, n: 3).actions, cancel);
      expect(
        _entry('t', status: MessageStatus.completed, n: 5).actions,
        isEmpty,
      );
      expect(
        _entry('t', status: MessageStatus.cancelled, reason: 'expired').actions,
        isEmpty,
      );
    });

    test('offers a decision only when it is paused with its turn over', () {
      List<MessageAction> paused(String? reason) => _entry(
        't',
        status: MessageStatus.paused,
        reason: reason,
        n: 4,
      ).actions;
      expect(paused('failed'), [MessageAction.tryAgain, MessageAction.cancel]);
      for (final reason in [
        'needs a decision',
        'interrupted',
        'answer not read',
      ]) {
        expect(paused(reason), [
          MessageAction.resume,
          MessageAction.markDone,
          MessageAction.cancel,
        ], reason: reason);
      }
      // The turn waits for an answer in the chat and goes on by itself.
      for (final reason in [
        'waiting for approval',
        'waiting for an answer',
        null,
      ]) {
        expect(paused(reason), [MessageAction.cancel], reason: '$reason');
      }
      // A reason is matched exactly.
      expect(paused('failed: exit code 1'), [MessageAction.cancel]);
      expect(paused('Failed'), [MessageAction.cancel]);
      // Only a paused task waits for a decision.
      expect(
        _entry(
          't',
          status: MessageStatus.delivered,
          reason: 'failed',
          n: 1,
        ).actions,
        [MessageAction.cancel],
      );
    });

    test('names each decision, and Try again is a resume', () {
      expect(
        [for (final action in MessageAction.values) action.title],
        ['Try again', 'Resume', 'Mark done', 'Cancel'],
      );
      expect(MessageAction.tryAgain.request, WorkRequest.resume);
      expect(MessageAction.resume.request, WorkRequest.resume);
      expect(MessageAction.markDone.request, WorkRequest.done);
      expect(MessageAction.cancel.request, WorkRequest.cancel);
      expect(
        [for (final request in WorkRequest.values) request.name],
        ['cancel', 'resume', 'done'],
      );
    });

    test('says its status and its reason, naming an offline host', () {
      String line(ActivityEntry entry) => entry.line(_hosts);
      expect(
        line(
          _message(
            'm',
            status: MessageStatus.delivered,
            reason: 'agent not ready',
          ),
        ),
        'Delivered · agent not ready',
      );
      expect(
        line(_entry('t', status: MessageStatus.paused, reason: 'failed')),
        'Paused · failed',
      );
      expect(
        line(_entry('t', status: MessageStatus.cancelled, reason: 'by owner')),
        'Cancelled · by owner',
      );
      expect(
        line(_entry('t', status: MessageStatus.completed, n: 5)),
        'Completed',
      );
      expect(
        line(
          _entry(
            't',
            status: MessageStatus.relayed,
            reason: '$_genie is offline',
          ),
        ),
        'Relayed · Genie is offline',
      );
      // A host this phone has no name for keeps its ID.
      expect(
        line(
          _entry(
            't',
            status: MessageStatus.relayed,
            reason: 'wraith is offline',
          ),
        ),
        'Relayed · wraith is offline',
      );
      expect(
        line(
          _entry(
            't',
            status: MessageStatus.cancelled,
            reason: 'several agents match: ses-a, ses-b',
          ),
        ),
        'Cancelled · several agents match: ses-a, ses-b',
      );
    });

    test('shows the first eight characters of its ID', () {
      expect(_entry(_decision).shortId, 'b19e04d7');
      expect(_entry('b19e').shortId, 'b19e');
    });

    test('names its sender and its target', () {
      expect(_entry('t').route(_hosts), 'Truck → Genie');
      expect(
        _entry('t', from: 'host:$_genie', to: _truck).route(_hosts),
        'Genie → Truck',
      );
      expect(_message('m', to: null).route(_hosts), 'Truck → Astation');
      // Without a name, a host shows its ID and any other sender as it is.
      expect(_entry('t', from: 'host:wraith').route(_hosts), 'wraith → Genie');
      expect(
        _entry('t', from: 'member:mac-1').route(_hosts),
        'Astation → Genie',
      );
      expect(_entry('t').fromHost, _truck);
      expect(_entry('t', from: 'member:mac-1').fromHost, isNull);
    });

    test('has a message’s four steps or a task’s six', () {
      final message = _message(
        'm',
        status: MessageStatus.delivered,
        reason: 'agent not ready',
        n: 1,
      );
      expect(message.steps.map((step) => step.name), [
        'sent',
        'relayed',
        'delivered',
        'consumed',
      ]);
      expect(message.current, 2);
      expect(message.waiting, isTrue);
      expect(
        _message('m', status: MessageStatus.consumed, n: 2).waiting,
        isFalse,
      );

      final sent = _entry('t');
      expect(sent.steps.map((step) => step.name), [
        'sent',
        'relayed',
        'delivered',
        'consumed',
        'working',
        'completed',
      ]);
      expect(sent.current, 0);
      expect(sent.waiting, isFalse);
      expect(_entry('t', status: MessageStatus.working, n: 3).current, 4);

      // Paused takes Working's place.
      final paused = _entry('t', status: MessageStatus.paused, n: 4);
      expect(paused.steps[4], MessageStatus.paused);
      expect(paused.current, 4);
      expect(paused.waiting, isTrue);
      expect(_entry('t', status: MessageStatus.completed, n: 5).current, 5);

      // An entry doesn't say where a cancelled item stopped.
      final cancelled = _entry(
        't',
        status: MessageStatus.cancelled,
        reason: 'by sender',
        n: 3,
      );
      expect(cancelled.steps, isEmpty);
      expect(cancelled.current, -1);
    });

    test('sends a decision to the one of its hosts the phone is connected '
        'to, else to one that isn’t offline', () {
      final entry = _entry('t');
      const connected = HostStatus.connected;
      const available = HostStatus.available;
      const offline = HostStatus.offline;
      String? to(HostStatus? genie, HostStatus? truck) =>
          entry.sendTo((host) => {_genie: genie, _truck: truck}[host]);
      expect(to(connected, connected), _genie);
      expect(to(connected, available), _genie);
      expect(to(available, connected), _truck);
      expect(to(available, available), _genie);
      expect(to(offline, available), _truck);
      // Nothing says it can't be reached.
      expect(to(null, offline), _genie);
      expect(to(offline, offline), isNull);
      // A message to Astation stays on the host that sent it.
      expect(_message('m', to: null).sendTo((host) => available), _truck);
    });
  });

  group('the newer entry', () {
    test('is the one with the higher number', () {
      final working = _entry('t', status: MessageStatus.working, n: 3);
      final failed = _entry(
        't',
        status: MessageStatus.paused,
        reason: 'failed',
        n: 4,
      );
      expect(failed.replaces(working), isTrue);
      // Working and Paused alternate.
      expect(
        _entry('t', status: MessageStatus.working, n: 5).replaces(failed),
        isTrue,
      );
      // An older receipt never moves it back, whatever its status.
      expect(
        _entry('t', status: MessageStatus.consumed, n: 2).replaces(working),
        isFalse,
      );
      expect(
        _entry('t', status: MessageStatus.completed, n: 2).replaces(working),
        isFalse,
      );
      // The same receipt changes nothing.
      expect(
        _entry('t', status: MessageStatus.working, n: 3).replaces(working),
        isFalse,
      );
      // A newer receipt at the same status brings its reason.
      expect(
        _message(
          'm',
          status: MessageStatus.delivered,
          reason: 'taken by 1 of 2 agents',
          n: 2,
        ).replaces(_message('m', status: MessageStatus.delivered, n: 1)),
        isTrue,
      );
    });

    test('is the later status at the same number', () {
      final sent = _message('m');
      final relayed = _message(
        'm',
        status: MessageStatus.relayed,
        reason: '$_genie is offline',
      );
      // Sent and Relayed come before the target's first receipt.
      expect(relayed.replaces(sent), isTrue);
      expect(sent.replaces(relayed), isFalse);
      expect(sent.replaces(sent), isFalse);
      final delivered = _message('m', status: MessageStatus.delivered, n: 1);
      expect(delivered.replaces(relayed), isTrue);
      expect(relayed.replaces(delivered), isFalse);

      // The sender's own cancel, after the receipt it holds.
      final working = _entry('t', status: MessageStatus.working, n: 3);
      final cancelled = _entry(
        't',
        status: MessageStatus.cancelled,
        reason: 'messaging off',
        n: 3,
      );
      expect(cancelled.replaces(working), isTrue);
      expect(working.replaces(cancelled), isFalse);
      // The target's later receipt is the item's status.
      expect(
        _entry('t', status: MessageStatus.completed, n: 4).replaces(cancelled),
        isTrue,
      );
    });

    test('is of the same item, target and kind', () {
      final listed = _entry('t', status: MessageStatus.delivered, n: 1);
      const consumed = MessageStatus.consumed;
      expect(_entry('u', status: consumed, n: 2).replaces(listed), isFalse);
      // An item has one status for each host.
      expect(
        _entry('t', status: consumed, n: 2, to: _studio).replaces(listed),
        isFalse,
      );
      expect(
        _entry('t', status: consumed, n: 2, to: null).replaces(listed),
        isFalse,
      );
      expect(_message('t', status: consumed, n: 2).replaces(listed), isFalse);
      // Whichever host lists it.
      expect(
        _entry(
          't',
          status: consumed,
          n: 2,
          from: 'host:$_genie',
        ).replaces(listed),
        isTrue,
      );
    });
  });

  group('the list', () {
    test('is newest first, with one row for each target', () {
      final list = ActivityList();
      [
        _entry('a', minutes: 1),
        _entry('c', minutes: 3),
        _entry('b', minutes: 3),
        _entry('a', to: _studio, minutes: 1),
      ].forEach(list.take);
      expect(list.entries.map((entry) => entry.row), [
        'b $_genie',
        'c $_genie',
        'a $_genie',
        'a $_studio',
      ]);

      // Only that target's row changes, where it is.
      list.take(_entry('a', status: MessageStatus.delivered, n: 1, minutes: 1));
      expect(list.entries.map((entry) => entry.status.name), [
        'sent',
        'sent',
        'delivered',
        'sent',
      ]);
      list.take(_message('d', to: null, minutes: 2));
      expect(list.entries.map((entry) => entry.row), [
        'b $_genie',
        'c $_genie',
        'd astation',
        'a $_genie',
        'a $_studio',
      ]);
    });

    test('gives two hosts’ views of an item one row, in either order', () {
      final senders = _entry('t', status: MessageStatus.consumed, n: 2);
      final targets = _entry(
        't',
        status: MessageStatus.paused,
        reason: 'needs a decision',
        n: 4,
      );
      final first = ActivityList(), second = ActivityList();
      [senders, targets].forEach(first.take);
      [targets, senders].forEach(second.take);
      List<String> lines(ActivityList list) => [
        for (final entry in list.entries) entry.line(_hosts),
      ];
      expect(lines(first), ['Paused · needs a decision']);
      expect(lines(second), ['Paused · needs a decision']);

      first.take(
        _entry(
          't',
          status: MessageStatus.cancelled,
          reason: 'sender removed',
          n: 4,
        ),
      );
      expect(lines(first), ['Cancelled · sender removed']);
      first.take(targets);
      expect(lines(first), ['Cancelled · sender removed']);
      first.take(_entry('t', status: MessageStatus.completed, n: 5));
      expect(lines(first), ['Completed']);
    });

    test(
      'a host’s later listing replaces its own at the same n and status',
      () {
        final list = ActivityList();
        String line() => list.entries.single.line(_hosts);
        final offline = _entry(
          't',
          status: MessageStatus.relayed,
          reason: '$_genie is offline',
        );
        final relayed = _entry('t', status: MessageStatus.relayed);
        list.take(offline, _truck);
        expect(line(), 'Relayed · Genie is offline');
        // Its reason passed, at the same n and status.
        list.take(relayed, _truck);
        expect(line(), 'Relayed');
        // Another host's listing is no newer than it.
        list.take(offline, _genie);
        expect(line(), 'Relayed');
        // Nor does the host's own replace a higher n, or a later status.
        list.take(_entry('t', status: MessageStatus.delivered, n: 1), _genie);
        list.take(relayed, _truck);
        expect(line(), 'Delivered');
        list.take(
          _entry(
            't',
            status: MessageStatus.delivered,
            reason: 'agent not ready',
            n: 1,
          ),
          _genie,
        );
        expect(line(), 'Delivered · agent not ready');
      },
    );
  });

  test('an item of today shows its time, and an earlier one its date too', () {
    const dates = DefaultMaterialLocalizations();
    final now = DateTime(2026, 12, 24, 23, 5);
    expect(
      activityTime(DateTime(2026, 12, 24, 22, 41), now, dates),
      '10:41 PM',
    );
    expect(
      activityTime(DateTime(2026, 12, 24, 22, 41), now, dates, use24Hour: true),
      '22:41',
    );
    expect(activityTime(DateTime(2026, 12, 24, 0, 0), now, dates), '12:00 AM');
    expect(
      activityTime(DateTime(2026, 12, 23, 22, 41), now, dates),
      'Dec 23 · 10:41 PM',
    );
    // The same time, however it is written.
    expect(
      activityTime(DateTime(2026, 12, 24, 22, 41).toUtc(), now, dates),
      '10:41 PM',
    );
  });

  testWidgets('Activity is the project’s fifth tab, with its messages and '
      'tasks newest first', (tester) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    final tabs = tester.widget(
      find.byWidgetPredicate((widget) => widget is SegmentedButton),
    );
    expect(
      [
        for (final segment in (tabs as SegmentedButton).segments)
          ((segment.label! as FittedBox).child! as Text).data,
      ],
      ['Overview', 'Credentials', 'Memory', 'Vault', 'Activity'],
    );
    expect(_key('project-messaging'), findsNothing);
    // The mock's test buttons aren't part of the app.
    expect(find.textContaining('Send test'), findsNothing);

    expect(_rows(tester), [
      _decision,
      'fc116ea5',
      '5a0c7e12',
      'c4417f0e',
      '93d2aa01',
      '77aa0001',
    ]);

    // Waiting for a decision: who, the short ID, where it stands, what to do.
    final decision = _row(_decision, _truck);
    expect(_in(decision, 'Task · Genie → Truck'), findsOneWidget);
    expect(_in(decision, 'b19e04d7'), findsOneWidget);
    expect(_in(decision, _decision), findsNothing);
    expect(
      _in(
        decision,
        activityTime(
          _t0.add(const Duration(minutes: 5)),
          DateTime.now(),
          const DefaultMaterialLocalizations(),
        ),
      ),
      findsOneWidget,
    );
    final waits = tester.widget<Text>(
      _in(decision, 'Paused · needs a decision'),
    );
    expect(waits.style!.color, AppColors.amber);
    expect(_bar(tester, decision), [
      AppColors.live,
      AppColors.live,
      AppColors.live,
      AppColors.live,
      AppColors.amber,
      AppColors.line,
    ]);
    expect(_buttons(tester, decision), ['Resume', 'Mark done', 'Cancel']);

    // A message that waits has four steps and can only be cancelled.
    final waiting = _row('fc116ea5');
    expect(_in(waiting, 'Message · Truck → Genie'), findsOneWidget);
    final held = tester.widget<Text>(
      _in(waiting, 'Delivered · agent not ready'),
    );
    expect(held.style!.color, AppColors.muted);
    expect(_bar(tester, waiting), [
      AppColors.live,
      AppColors.live,
      AppColors.amber,
      AppColors.line,
    ]);
    expect(_buttons(tester, waiting), ['Cancel']);

    // A failed task offers Try again in Resume's place.
    final failed = _row('c4417f0e');
    expect(_in(failed, 'Paused · failed'), findsOneWidget);
    expect(_buttons(tester, failed), ['Try again', 'Cancel']);

    // A finished row offers nothing.
    final done = _row('5a0c7e12');
    expect(_in(done, 'Completed'), findsOneWidget);
    expect(_bar(tester, done), List.filled(6, AppColors.live));
    expect(_buttons(tester, done), isEmpty);
    final read = _row('93d2aa01', _truck);
    expect(_in(read, 'Message · Genie → Truck'), findsOneWidget);
    expect(_in(read, 'Consumed'), findsOneWidget);
    expect(_bar(tester, read), List.filled(4, AppColors.live));
    expect(_buttons(tester, read), isEmpty);

    // A cancelled one has no bar either.
    final cancelled = _row('77aa0001');
    expect(_in(cancelled, 'Cancelled · by owner'), findsOneWidget);
    expect(
      find.descendant(of: cancelled, matching: _key('steps')),
      findsNothing,
    );
    expect(_buttons(tester, cancelled), isEmpty);

    await _tap(tester, find.text('Overview'));
    expect(_key('project-messaging'), findsOneWidget);
    expect(_row(_decision, _truck), findsNothing);
    await gateway.dispose();
  });

  testWidgets('each host is read to its last page, and their views of an item '
      'are one row', (tester) async {
    final gateway = _gateway()
      ..activityPages['$_truck 0'] = _page(
        [_entry('aaaaaaaa', minutes: 1), _entry('bbbbbbbb', minutes: 2)],
        2,
        more: true,
      )
      ..activityPages['$_truck 2'] = _page([_entry('cccccccc', minutes: 3)], 3)
      ..activityPages['$_genie 0'] = _page([
        _entry('aaaaaaaa', status: MessageStatus.delivered, n: 1, minutes: 1),
      ], 12);
    await _open(tester, gateway);
    expect(gateway.activityReads, [
      '$_truck p1 0',
      '$_truck p1 2',
      '$_genie p1 0',
    ]);
    // The newest are on the last page, and first in the list.
    expect(_rows(tester), ['cccccccc', 'bbbbbbbb', 'aaaaaaaa']);
    // Genie's receipt is newer than what Truck holds.
    expect(_in(_row('aaaaaaaa'), 'Delivered'), findsOneWidget);
    expect(_in(_row('bbbbbbbb'), 'Sent'), findsOneWidget);
    await gateway.dispose();
  });

  testWidgets('a connected host that says an item changed is read on', (
    tester,
  ) async {
    HostSummary truck(int changes) => HostSummary(
      id: _truck,
      name: 'Truck',
      platform: 'macOS',
      status: HostStatus.connected,
      activityChanges: changes,
    );
    final gateway = _gateway()
      ..extraHosts = [truck(3)]
      ..activityPages['$_truck 0'] = _page([_entry('aaaaaaaa')], 1)
      ..activityPages['$_truck 1'] = _page([
        _entry('aaaaaaaa', status: MessageStatus.delivered, n: 1),
        _entry('bbbbbbbb', minutes: 1),
      ], 3);
    await _open(tester, gateway);
    expect(_rows(tester), ['aaaaaaaa']);
    gateway.activityReads.clear();

    gateway
      ..extraHosts = [truck(5)]
      ..emit();
    await tester.pumpAndSettle();
    expect(gateway.activityReads, ['$_truck p1 1'], reason: 'only that host');
    expect(_rows(tester), ['bbbbbbbb', 'aaaaaaaa']);
    expect(_in(_row('aaaaaaaa'), 'Delivered'), findsOneWidget);

    // Anything else the phone says reads nothing.
    gateway.emit();
    await tester.pumpAndSettle();
    expect(gateway.activityReads, ['$_truck p1 1']);
    await gateway.dispose();
  });

  testWidgets('a page whose cursor doesn’t move ends that host’s read', (
    tester,
  ) async {
    final gateway = _gateway()
      ..activityPages['$_truck 0'] = _page([_entry('aaaaaaaa')], 0, more: true);
    await _open(tester, gateway);
    expect(gateway.activityReads, ['$_truck p1 0', '$_genie p1 0']);
    expect(_rows(tester), ['aaaaaaaa']);
    await gateway.dispose();
  });

  testWidgets('an empty list says so, and why when messaging is off', (
    tester,
  ) async {
    final gateway = _gateway(truck: const []);
    await _open(tester, gateway);
    expect(find.text('No messages or tasks yet.'), findsOneWidget);
    expect(
      find.text('Enable messaging to let these hosts talk to each other.'),
      findsNothing,
    );

    await _tap(tester, _key('projects-back'));
    await _tap(tester, _key('project-p3'));
    await _tap(tester, find.text('Activity'));
    expect(gateway.activityReads.last, '$_genie p3 0');
    expect(
      find.text('Enable messaging to let these hosts talk to each other.'),
      findsOneWidget,
    );
    expect(find.text('No messages or tasks yet.'), findsNothing);
    await gateway.dispose();
  });

  const offline = GatewayFailure('offline', 'The host is offline.');

  testWidgets('a host that isn’t read is named, and can be read again', (
    tester,
  ) async {
    final gateway = _gateway(status: HostStatus.available)
      ..activityFailures['$_truck 0'] = offline
      ..activityFailures['$_genie 0'] = offline;
    await _open(tester, gateway);
    const truck = 'Not shown: Truck. This phone isn’t connected to it.';
    expect(find.text(truck), findsOneWidget);
    expect(
      find.text('Couldn’t read this project’s messages and tasks.'),
      findsOneWidget,
    );
    expect(find.text('No messages or tasks yet.'), findsNothing);

    // Genie answers now. It lists the same items, sent and received.
    gateway
      ..activityFailures.remove('$_genie 0')
      ..activityPages['$_genie 0'] = _page(_listed, 40);
    await _tap(tester, find.widgetWithText(TextButton, 'Try again'));
    expect(
      find.text('Couldn’t read this project’s messages and tasks.'),
      findsNothing,
    );
    expect(find.text(truck), findsOneWidget);
    expect(_rows(tester).length, 6);
    // The connected host is read first.
    expect(gateway.activityReads, [
      '$_genie p1 0',
      '$_truck p1 0',
      '$_genie p1 0',
      '$_truck p1 0',
    ]);

    // Both hosts' items take their decisions through the connected one, and
    // the other isn't connected to for it.
    await _tap(tester, _button(_row(_decision, _truck), 'Mark done'));
    await _tap(tester, _button(_row('fc116ea5'), 'Cancel'));
    expect(gateway.workRequests, [
      (_genie, _decision, WorkRequest.done),
      (_genie, 'fc116ea5', WorkRequest.cancel),
    ]);
    expect(gateway.activityReads.sublist(4), [
      '$_genie p1 40',
      '$_genie p1 40',
    ]);
    expect(find.text(truck), findsOneWidget);

    // Truck answers too.
    gateway.activityFailures.remove('$_truck 0');
    await _tap(tester, find.widgetWithText(TextButton, 'Try again'));
    expect(find.text(truck), findsNothing);
    expect(find.widgetWithText(TextButton, 'Try again'), findsNothing);
    await gateway.dispose();
  });

  testWidgets('hosts this phone isn’t connected to are read after the '
      'connected one, until the owner declines', (tester) async {
    const declined = GatewayFailure(
      'owner_declined',
      'The request wasn’t confirmed.',
    );
    final gateway = _gateway(status: HostStatus.available)
      ..activityFailures['$_truck 0'] = declined
      ..activityPages['$_genie 0'] = _page(_listed, 40);
    await _open(tester, gateway);
    expect(gateway.activityReads, ['$_genie p1 0', '$_truck p1 0']);
    expect(_rows(tester).length, 6);
    const truck = 'Not shown: Truck. This phone isn’t connected to it.';
    expect(find.text(truck), findsOneWidget);

    // Try again starts over: the owner is asked again.
    await _tap(tester, find.widgetWithText(TextButton, 'Try again'));
    expect(gateway.activityReads.sublist(2), ['$_genie p1 40', '$_truck p1 0']);
    expect(find.text(truck), findsOneWidget);

    gateway.activityFailures.clear();
    await _tap(tester, find.widgetWithText(TextButton, 'Try again'));
    expect(find.text(truck), findsNothing);
    await gateway.dispose();
  });

  testWidgets('with no host connected, a no ends the read, and an item still '
      'takes its decision', (tester) async {
    const declined = GatewayFailure(
      'owner_declined',
      'The request wasn’t confirmed.',
    );
    final gateway = _gateway(status: HostStatus.available)
      ..genieOnline = false
      ..activityFailures['$_truck 0'] = declined;
    await _open(tester, gateway);
    // Genie isn't asked after the no.
    expect(gateway.activityReads, ['$_truck p1 0']);
    expect(
      find.text(
        'Not shown: Truck and Genie. This phone isn’t connected to them.',
      ),
      findsOneWidget,
    );

    gateway.activityFailures.clear();
    await _tap(tester, find.widgetWithText(TextButton, 'Try again'));
    expect(gateway.activityReads.sublist(1), ['$_truck p1 0', '$_genie p1 0']);
    await _tap(tester, _button(_row('fc116ea5'), 'Cancel'));
    expect(gateway.workRequests, [(_genie, 'fc116ea5', WorkRequest.cancel)]);
    // Only the host the decision went to is read again.
    expect(gateway.activityReads.sublist(3), ['$_genie p1 0']);
    await gateway.dispose();
  });

  testWidgets(
    'an offline host isn’t connected to, and with all of them offline '
    'there is nothing to try again',
    (tester) async {
      final gateway = _gateway(status: HostStatus.offline)
        ..genieOnline = false
        ..genieAway = HostStatus.offline;
      await _open(tester, gateway);
      expect(gateway.activityReads, isEmpty);
      expect(
        find.text(
          'Not shown: Truck and Genie. This phone isn’t connected to them.',
        ),
        findsOneWidget,
      );
      expect(find.text('Try again'), findsNothing);
      expect(find.text('No messages or tasks yet.'), findsNothing);
      await gateway.dispose();
    },
  );

  testWidgets('a decision with both hosts offline by now isn’t sent', (
    tester,
  ) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    gateway
      ..genieOnline = false
      ..genieAway = HostStatus.offline
      ..extraHosts = _gateway(status: HostStatus.offline).extraHosts
      ..emit();
    await tester.pumpAndSettle();
    final cancel = _button(_row('fc116ea5'), 'Cancel');
    await tester.ensureVisible(cancel);
    await tester.pumpAndSettle();
    await tester.tap(cancel);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('The request wasn’t sent. Try again.'), findsOneWidget);
    expect(gateway.workRequests, isEmpty);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    await gateway.dispose();
  });

  testWidgets('a decision goes to the target host, and the row changes where '
      'it is', (tester) async {
    final gateway = _gateway();
    await _open(tester, gateway);
    final decision = _row(_decision, _truck);

    // What Truck lists once the task is marked done.
    gateway.activityPages['$_truck 9'] = _page([
      _entry(
        _decision,
        status: MessageStatus.completed,
        n: 5,
        from: 'host:$_genie',
        to: _truck,
        minutes: 5,
      ),
    ], 10);
    await _tap(tester, _button(decision, 'Mark done'));
    expect(gateway.workRequests, [(_truck, _decision, WorkRequest.done)]);
    expect(gateway.activityReads.sublist(2), ['$_truck p1 9', '$_genie p1 0']);
    expect(_rows(tester).first, _decision);
    expect(_in(decision, 'Completed'), findsOneWidget);
    expect(_bar(tester, decision), List.filled(6, AppColors.live));
    expect(_buttons(tester, decision), isEmpty);
    expect(_key('note'), findsNothing);

    // Try again is a resume, and a message is cancelled by its ID too.
    await _tap(tester, _button(_row('c4417f0e'), 'Try again'));
    await _tap(tester, _button(_row('fc116ea5'), 'Cancel'));
    expect(gateway.workRequests.sublist(1), [
      (_genie, 'c4417f0e', WorkRequest.resume),
      (_genie, 'fc116ea5', WorkRequest.cancel),
    ]);
    expect(gateway.activityReads.last, '$_genie p1 0');
    expect(
      gateway.activityReads[gateway.activityReads.length - 2],
      '$_truck p1 10',
    );
    await gateway.dispose();
  });

  testWidgets(
    'a host’s reason that passed leaves the row when it is read again',
    (tester) async {
      final waiting = _entry(
        'aaaaaaaa',
        status: MessageStatus.paused,
        reason: 'needs a decision',
        n: 3,
        from: 'host:$_genie',
        to: _truck,
      );
      final gateway = _gateway(truck: [waiting]);
      await _open(tester, gateway);
      final row = _row('aaaaaaaa', _truck);
      expect(_in(row, 'Paused · needs a decision'), findsOneWidget);

      // Truck lists it again with another reason, at the same n and status.
      gateway.activityPages['$_truck 9'] = _page([
        _entry(
          'aaaaaaaa',
          status: MessageStatus.paused,
          reason: 'interrupted',
          n: 3,
          from: 'host:$_genie',
          to: _truck,
        ),
      ], 10);
      await _tap(tester, _button(row, 'Resume'));
      expect(_in(row, 'Paused · interrupted'), findsOneWidget);
      expect(_in(row, 'Paused · needs a decision'), findsNothing);
      await gateway.dispose();
    },
  );

  testWidgets('a decision for an offline host goes to the sending host', (
    tester,
  ) async {
    final gateway = _gateway()
      ..activityPages['$_truck 0'] = _page([
        _entry(
          'dddddddd',
          status: MessageStatus.relayed,
          reason: '$_studio is offline',
          to: _studio,
        ),
      ], 4);
    await _open(tester, gateway, project: 'p2');
    final row = _row('dddddddd', _studio);
    expect(_in(row, 'Task · Truck → Studio'), findsOneWidget);
    expect(_in(row, 'Relayed · Studio is offline'), findsOneWidget);
    expect(_bar(tester, row).take(3), [
      AppColors.live,
      AppColors.amber,
      AppColors.line,
    ]);

    gateway.activityPages['$_truck 4'] = _page([
      _entry(
        'dddddddd',
        status: MessageStatus.cancelled,
        reason: 'by owner',
        to: _studio,
      ),
    ], 5);
    await _tap(tester, _button(row, 'Cancel'));
    expect(gateway.workRequests, [(_truck, 'dddddddd', WorkRequest.cancel)]);
    expect(_in(row, 'Cancelled · by owner'), findsOneWidget);
    expect(_buttons(tester, row), isEmpty);
    await gateway.dispose();
  });

  testWidgets('a decision that isn’t sent says why, and the row stays', (
    tester,
  ) async {
    final gateway = _gateway()..workFailure = 'Genie didn’t answer.';
    await _open(tester, gateway);
    final row = _row('fc116ea5');
    await tester.ensureVisible(_button(row, 'Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(_button(row, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.descendant(
        of: _key('note'),
        matching: find.text('Genie didn’t answer.'),
      ),
      findsOneWidget,
    );
    expect(gateway.workRequests, isEmpty);
    expect(gateway.activityReads.length, 2);
    await tester.pumpAndSettle();
    expect(_in(row, 'Delivered · agent not ready'), findsOneWidget);

    // The button works again.
    gateway.workFailure = null;
    await _tap(tester, _button(row, 'Cancel'));
    expect(gateway.workRequests, [(_genie, 'fc116ea5', WorkRequest.cancel)]);
    await gateway.dispose();
  });

  testWidgets('a stale cursor reads that host again from the start', (
    tester,
  ) async {
    final gateway = _gateway(truck: [_message('eeeeeeee')]);
    await _open(tester, gateway);
    expect(_in(_row('eeeeeeee'), 'Sent'), findsOneWidget);

    // Truck started over: its sequence is behind this phone's cursor.
    gateway
      ..activityFailures['$_truck 9'] = const GatewayFailure(
        'stale_target',
        'Read from the start.',
      )
      ..activityPages['$_truck 0'] = _page([
        _message(
          'eeeeeeee',
          status: MessageStatus.cancelled,
          reason: 'by owner',
        ),
      ], 2);
    await _tap(tester, _button(_row('eeeeeeee'), 'Cancel'));
    expect(gateway.activityReads.sublist(2), [
      '$_truck p1 9',
      '$_truck p1 0',
      '$_genie p1 0',
    ]);
    expect(_in(_row('eeeeeeee'), 'Cancelled · by owner'), findsOneWidget);
    await gateway.dispose();
  });
}
