import 'dart:async';
import 'dart:io';

import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/message_status.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/schedule_card.dart';
import 'package:astation_mobile/src/task_check_card.dart';
import 'package:astation_mobile/src/task_parts.dart';
import 'package:astation_mobile/src/theme.dart';
import 'package:astation_mobile/src/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

final _now = DateTime(2027, 1, 7, 9, 41);
const _codex = PreviewGateway.codex;
const _genie = 'genie-preview';
const _task = 'Check that last night’s tests passed';
const _each =
    'Check the newest night’s tests. Report only what changed since the run '
    'before.';
const _once = TaskCheck(
  TaskVerdict.once,
  question: 'Should each run look at the newest night?',
  texts: [_each],
);
const _hour = Duration(hours: 1);

Schedule _schedule([String id = 's1']) => PreviewGateway.repeated(id);

/// An agent's Tasks tab on a phone whose host repeats tasks, on January 7,
/// 2027 at 9:41 AM.
class _Station extends PreviewGateway {
  _Station() : super(signedIn: true, clock: _now) {
    canSendTask = true;
    canSchedule = true;
  }
  final asked = <(String, int?)>[];
  Object check = const TaskCheck(TaskVerdict.pass);
  Completer<void>? checking;
  String? folder;

  @override
  Future<TaskCheck> checkTask(
    String context,
    String task, {
    required String language,
    int? everyHours,
  }) async {
    asked.add((task, everyHours));
    await checking?.future;
    return check is TaskCheck ? check as TaskCheck : throw check;
  }

  @override
  Future<String?> earlierFolder() async => folder;
}

/// A page over the controller, which goes with it.
class _Home extends StatefulWidget {
  const _Home(this.controller, this.page);
  final WorkspaceController controller;
  final Widget Function() page;

  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  @override
  void dispose() {
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: astationTheme(),
    home: Scaffold(
      resizeToAvoidBottomInset: false,
      body: SafeArea(
        child: ListenableBuilder(
          listenable: widget.controller,
          builder: (_, _) => widget.page(),
        ),
      ),
    ),
  );
}

Finder _key<T>(T key) => find.byKey(ValueKey<T>(key));
Finder _in(Finder part, String text) =>
    find.descendant(of: part, matching: find.text(text));

void main() {
  final composer = _key('message-composer');
  final save = _key('sheet-save'), words = _key('schedule-text');
  final summary = _key('schedule-summary'), repeat = _key('task-repeat');
  late _Station gateway;
  late WorkspaceController controller;

  setUp(() => gateway = _Station());

  Future<void> start(
    WidgetTester tester,
    Widget Function() page, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    controller = WorkspaceController(gateway, now: () => _now);
    await controller.start();
    await controller.selectConversation(_codex);
    await tester.pumpWidget(_Home(controller, page));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder part) async {
    await tester.ensureVisible(part);
    await tester.pumpAndSettle();
    await tester.tap(part);
    await tester.pumpAndSettle();
  }

  /// A note fades away by itself, so nothing settles before that.
  Future<void> reads(WidgetTester tester, Finder part, String note) async {
    await tester.tap(part);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.textContaining(note), findsOneWidget);
    await tester.pumpAndSettle();
  }

  Future<void> open(
    WidgetTester tester, {
    List<Schedule> schedules = const [],
    Size size = const Size(390, 844),
  }) async {
    gateway.schedules = schedules;
    for (final schedule in schedules) {
      gateway.scheduleDetails[schedule.id] ??= ScheduleDetail(
        schedule,
        '${schedule.text} All of it.',
        const [],
      );
    }
    await start(
      tester,
      () => ConversationPane(controller: controller, target: _codex),
      size: size,
    );
    await tap(tester, _key(('mode', 'Tasks')));
  }

  Future<void> change(
    WidgetTester tester,
    List<Schedule> schedules, {
    List<ScheduleRun> runs = const [],
  }) async {
    gateway.schedules = schedules;
    for (final schedule in schedules) {
      gateway.scheduleDetails[schedule.id] = ScheduleDetail(
        schedule,
        '${schedule.text} All of it.',
        runs,
      );
    }
    gateway.emit();
    await tester.pumpAndSettle();
  }

  Future<void> form(WidgetTester tester, [String text = _task]) async {
    if (text.isNotEmpty) await tester.enterText(composer, text);
    await tester.pumpAndSettle();
    await tap(tester, repeat);
  }

  String written(WidgetTester tester, Finder box) =>
      tester.widget<TextField>(box).controller!.text;
  String says(WidgetTester tester) => tester.widget<Text>(summary).data!;
  bool enabled(WidgetTester tester, Finder button) =>
      tester.widget<ButtonStyleButton>(button).enabled;
  bool chosen(WidgetTester tester, String chip) => tester
      .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, chip).first)
      .selected;
  Future<void> leave(WidgetTester tester) async {
    Navigator.pop(tester.element(find.byType(BottomSheet)));
    await tester.pumpAndSettle();
  }

  Finder button(String label) => find.ancestor(
    of: find.text(label),
    matching: find.bySubtype<ButtonStyleButton>(),
  );

  test('an interval is said in the largest whole unit', () {
    for (final (hours, text) in [
      (1, 'Every hour'),
      (4, 'Every 4 hours'),
      (24, 'Every day'),
      (36, 'Every 36 hours'),
      (48, 'Every 2 days'),
      (168, 'Every week'),
      (336, 'Every 2 weeks'),
      (720, 'Every 30 days'),
    ]) {
      expect(everyWords(Duration(hours: hours)), text);
    }
    expect(spanWords(const Duration(days: 1)), '1 day');
    expect(hourWords(const Duration(hours: 24)), '24 hours');
    expect(hourWords(const Duration(minutes: 90)), '90 minutes');
  });

  test('a text that the host cut ends in an ellipsis', () {
    expect(Schedule.cut('é' * 126), 'é' * 126);
    expect(Schedule.cut('é' * 127), '${'é' * 127}…');
  });

  test('the end is asked about in days of the calendar', () {
    for (final (endsAt, text) in [
      (DateTime(2027, 1, 7, 23), 'Ends today'),
      (DateTime(2027, 1, 8, 9), 'Ends tomorrow'),
      (DateTime(2027, 1, 10, 9), 'Ends in 3 days'),
    ]) {
      final schedule = PreviewGateway.repeated(
        's',
        endsAt: endsAt,
        state: ScheduleState.paused,
        asksRenewal: true,
      );
      expect(scheduleState(schedule, _now), (text, AppColors.amber));
    }
  });

  test('what Flutter and the phone say to each other', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('build.agora.astation/mobile.v1');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final calls = <List<Object?>>[];
    Object? answer;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add([call.method, call.arguments]);
      return answer;
    });
    const native = NativeGateway();
    const due = 1793350800000;
    final run = {
      'id': 'r1',
      'dueAt': due,
      'status': 'completed',
      'at': due + 420000,
      'answer': 'All 412 tests pass.',
    };
    final row = {
      'id': 's1',
      'rev': 4,
      'sender': 'member:mac',
      'provider': 'claude',
      'cwd': 'Vox',
      'session': 'ses-1',
      'text': 'Run the tests.',
      'every': 86400000,
      'length': 1209600000,
      'run': 7200000,
      'startsAt': due - 86400000,
      'endsAt': due + 1123200000,
      'state': 'active',
      'asksRenewal': false,
      'mayRenew': true,
      'nextAt': due + 86400000,
      'done': 2,
      'failed': 1,
      'missed': 3,
      'failures': 0,
      'last': run,
      'lastMissed': {'dueAt': due, 'reason': 'run_not_over'},
    };
    answer = {
      'schedule': row,
      'text': 'Run the tests. All of them.',
      'runs': [
        run,
        {
          'id': 'r0',
          'dueAt': due,
          'status': 'paused',
          'reason': 'failed',
          'at': due,
        },
      ],
    };
    final detail = await native.schedule('c', 'a', 'h', 's1');
    final schedule = detail.schedule;
    expect((schedule.endedAt, schedule.endedBy), (null, null));
    final ended = Schedule.fromJson({
      ...row,
      'state': 'ended',
      'endedAt': due,
      'endedBy': 'mac',
    });
    expect(ended.endedAt, DateTime.fromMillisecondsSinceEpoch(due));
    expect(ended.endedBy, 'mac');
    expect(detail.text, 'Run the tests. All of them.');
    expect(schedule.every, const Duration(days: 1));
    expect(schedule.length, const Duration(days: 14));
    expect(schedule.run, const Duration(hours: 2));
    expect(schedule.folder, 'Vox');
    expect(schedule.session, 'ses-1');
    expect(schedule.state, ScheduleState.active);
    expect((schedule.done, schedule.failed, schedule.missed), (2, 1, 3));
    expect((schedule.mayRenew, schedule.asks), (true, false));
    expect(schedule.last!.answer, 'All 412 tests pass.');
    expect(
      schedule.last!.at,
      DateTime.fromMillisecondsSinceEpoch(due + 420000),
    );
    expect(schedule.lastMissed!.reason, ScheduleReason.runNotOver);
    expect(schedule.waits, isNull);
    expect(detail.runs, hasLength(2));
    expect(detail.runs.last.task.needsDecision, isTrue);

    final orphan = Schedule.fromJson({
      ...row,
      'session': null,
      'state': 'paused',
      'reason': 'sender_removed',
      'nextAt': null,
      'waits': {'dueAt': due, 'reason': 'no_agent_running'},
    });
    expect((orphan.senderRemoved, orphan.asks), (true, true));
    expect(orphan.session, isNull);
    expect(orphan.waits!.reason, ScheduleReason.noAgentRunning);
    expect(
      () => Schedule.fromJson({
        ...row,
        'waits': {'dueAt': due, 'reason': 'else'},
      }),
      throwsFormatException,
    );
    // A new answer alone is another state to read.
    expect(Schedule.fromJson(row), schedule);
    expect(
      Schedule.fromJson({
        ...row,
        'last': {...run, 'answer': 'One fails.'},
      }),
      isNot(schedule),
    );

    answer = null;
    final firstAt = DateTime.fromMillisecondsSinceEpoch(due);
    await native.startSchedule(
      'c',
      _codex,
      'Run them',
      run: _hour,
      timing: (
        every: const Duration(hours: 4),
        length: const Duration(days: 30),
        firstAt: firstAt,
      ),
    );
    await native.changeSchedule('c', 'a', 'h', schedule, 'New', run: _hour);
    await native.actOnSchedule('c', 'a', 'h', schedule, ScheduleAct.letEnd);
    expect(calls, [
      [
        'schedule',
        {'context': 'c', 'account': 'a', 'host': 'h', 'id': 's1'},
      ],
      [
        'saveSchedule',
        {
          'context': 'c',
          'account': _codex.account,
          'host': _codex.host,
          'target': _codex.toJson(),
          'text': 'Run them',
          'run': 3600000,
          'timing': {'every': 14400000, 'length': 2592000000, 'firstAt': due},
        },
      ],
      [
        'saveSchedule',
        {
          'context': 'c',
          'account': 'a',
          'host': 'h',
          'id': 's1',
          'rev': 4,
          'text': 'New',
          'run': 3600000,
        },
      ],
      [
        'actOnSchedule',
        {
          'context': 'c',
          'account': 'a',
          'host': 'h',
          'id': 's1',
          'rev': 4,
          'act': 'let_end',
        },
      ],
    ]);
    calls.clear();
    answer = {'verdict': 'once'};
    final found = await native.checkTask(
      'c',
      'Run them',
      language: 'en-US',
      everyHours: 4,
    );
    expect(found.verdict, TaskVerdict.once);
    expect(calls.single.last, containsPair('everyHours', 4));
  });

  group('the card', () {
    testWidgets('says when it runs and what came of it', (tester) async {
      await open(
        tester,
        schedules: [
          PreviewGateway.repeated(
            's1',
            last: PreviewGateway.run(
              'r1',
              MessageStatus.completed,
              dueAt: DateTime(2027, 1, 7, 9),
              at: DateTime(2027, 1, 7, 9, 3),
              answer: '\n**All 412 tests passed.**\nNothing else.',
            ),
          ),
        ],
      );
      for (final text in [
        'Every 4 hours',
        'next at 1:00 PM',
        'Day 7 of 30',
        'ends Jan 31',
        '9:03 AM: All 412 tests passed.',
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(bar.value, closeTo(6 / 30, .01));
      // It has no buttons of its own, and is by the box.
      final card = find.byType(ScheduleCard);
      expect(
        find.descendant(
          of: card,
          matching: find.bySubtype<ButtonStyleButton>(),
        ),
        findsNothing,
      );
      expect(
        tester.getRect(composer).top - tester.getRect(card).bottom,
        lessThan(80),
      );
    });

    for (final (name, schedule, shown, missing) in [
      (
        'on another day',
        PreviewGateway.repeated(
          's',
          every: const Duration(days: 1),
          nextAt: DateTime(2027, 1, 8, 9),
          last: PreviewGateway.run(
            'r',
            MessageStatus.paused,
            dueAt: DateTime(2027, 1, 6, 9),
            reason: MessageReason.failed,
          ),
        ),
        ['Every day', 'next Jan 8, 9:00 AM', 'Jan 6, 9:00 AM: Paused · failed'],
        'next at 9:00 AM',
      ),
      (
        'that waits',
        PreviewGateway.repeated(
          's',
          waits: (at: _now, reason: ScheduleReason.agentWorking),
        ),
        ['Every 4 hours', 'waits', 'Waits: the agent is working.'],
        'next at 1:00 PM',
      ),
      (
        'before its start',
        PreviewGateway.repeated(
          's',
          startsAt: DateTime(2027, 1, 9, 9),
          nextAt: DateTime(2027, 1, 9, 9),
        ),
        ['Every 4 hours', 'Starts Jan 9, 9:00 AM', 'ends Jan 31'],
        'Day 1 of 22',
      ),
      (
        'paused',
        PreviewGateway.repeated('s', state: ScheduleState.paused),
        ['Paused', 'ends Jan 31'],
        'Day 7 of 30',
      ),
      (
        'renewed',
        PreviewGateway.repeated('s', endsAt: DateTime(2027, 3, 2, 9)),
        ['Day 7 of 60', 'ends Mar 2'],
        'Day 7 of 30',
      ),
    ]) {
      testWidgets(name, (tester) async {
        await open(tester, schedules: [schedule]);
        for (final text in shown) {
          expect(find.text(text), findsOneWidget, reason: text);
        }
        expect(find.text(missing), findsNothing);
      });
    }

    testWidgets('asks before the end', (tester) async {
      await open(
        tester,
        schedules: [
          _schedule(),
          PreviewGateway.repeated(
            's2',
            rev: 8,
            text: 'The older one',
            endsAt: DateTime(2027, 1, 10, 9),
            asksRenewal: true,
            mayRenew: true,
            runs: (156, 2, 4),
          ),
        ],
      );
      for (final text in [
        'Ends in 3 days',
        'Jan 10, 9:00 AM',
        '162 runs so far: 156 done, 2 failed, 4 missed.',
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(
        tester.getRect(find.text('The older one')).top,
        lessThan(tester.getRect(find.text(_schedule().text)).top),
        reason: 'it asks something',
      );
      await tap(tester, find.text('Renew for 30 days'));
      await tap(tester, find.text('Let It End'));
      expect(gateway.scheduleActs, [
        ('s2', 8, ScheduleAct.renew),
        ('s2', 8, ScheduleAct.letEnd),
      ]);
      await tap(tester, find.text('Change'));
      expect(find.text('Change this schedule'), findsOneWidget);
      await leave(tester);

      gateway.scheduleFailure = const GatewayFailure(
        'stale_target',
        'This schedule has changed. Look at it again.',
      );
      await reads(
        tester,
        find.text('Renew for 30 days'),
        'This schedule has changed. Look at it again.',
      );
    });

    testWidgets('asks whether to keep one whose maker is gone', (tester) async {
      await open(
        tester,
        schedules: [
          PreviewGateway.repeated(
            's1',
            state: ScheduleState.paused,
            senderRemoved: true,
          ),
        ],
      );
      expect(find.text('Paused'), findsOneWidget);
      expect(
        find.text('The device that made this schedule was removed. Keep it?'),
        findsOneWidget,
      );
      await tap(tester, find.text('Keep It'));
      await tap(tester, find.text('End Schedule'));
      expect(find.text('End this schedule?'), findsOneWidget);
      expect(
        find.text(
          'No further runs start. A run that has already started goes on.',
        ),
        findsOneWidget,
      );
      await tap(tester, find.text('Cancel'));
      expect(gateway.scheduleActs, [('s1', 3, ScheduleAct.resume)]);
      await tap(tester, find.text('End Schedule'));
      await tap(tester, button('End Schedule').last);
      expect(gateway.scheduleActs.last, ('s1', 3, ScheduleAct.end));
    });

    testWidgets('of an ended one goes, or starts it again', (tester) async {
      final ended = PreviewGateway.repeated(
        's1',
        state: ScheduleState.ended,
        every: const Duration(days: 1),
        length: const Duration(days: 7),
        endsAt: DateTime(2027, 1, 6, 9),
      );
      await open(tester, schedules: [ended]);
      expect(find.text('Ended'), findsOneWidget);
      expect(find.text('Jan 6, 9:00 AM'), findsOneWidget);
      await tester.enterText(composer, 'Something else');
      await tap(tester, find.text('Start Again'));
      expect(find.text('Repeat this task'), findsOneWidget);
      expect(written(tester, words), '${ended.text} All of it.');
      expect(chosen(tester, '1 day'), isTrue);
      expect(chosen(tester, '7 days'), isTrue);
      await tap(tester, save);
      expect(gateway.startedSchedules.single.timing, (
        every: const Duration(days: 1),
        length: const Duration(days: 7),
        firstAt: null,
      ));
      expect(written(tester, composer), 'Something else');

      await tap(tester, find.text('Delete'));
      expect(find.byType(ScheduleCard), findsNothing);
      await change(tester, [ended]);
      expect(find.byType(ScheduleCard), findsNothing);
      expect(gateway.scheduleActs, isEmpty);
    });

    testWidgets('stays while its host is away, without its buttons', (
      tester,
    ) async {
      final asking = PreviewGateway.repeated(
        's1',
        endsAt: DateTime(2027, 1, 10, 9),
        asksRenewal: true,
      );
      await open(tester, schedules: [asking]);
      expect(enabled(tester, button('Renew for 30 days')), isTrue);
      gateway.genieOnline = false;
      gateway.emit();
      await tester.pumpAndSettle();
      expect(find.text('Ends in 3 days'), findsOneWidget);
      for (final label in ['Renew for 30 days', 'Change', 'Let It End']) {
        expect(enabled(tester, button(label)), isFalse, reason: label);
      }
      expect(repeat, findsNothing);
    });
  });

  testWidgets('Repeat is there only where the host repeats tasks', (
    tester,
  ) async {
    gateway.canSchedule = false;
    await open(tester);
    expect(_key('task-deadline'), findsOneWidget);
    expect(repeat, findsNothing);
    gateway.canSchedule = true;
    gateway.emit();
    await tester.pumpAndSettle();
    expect(repeat, findsOneWidget);
    gateway.canSendTask = false;
    gateway.taskNotice = 'The agent isn’t ready.';
    gateway.emit();
    await tester.pumpAndSettle();
    expect(repeat, findsNothing);
  });

  group('the form', () {
    testWidgets('starts the task of the box', (tester) async {
      await open(tester);
      await form(tester);
      expect(find.text('Repeat this task'), findsOneWidget);
      expect(written(tester, words), _task);
      for (final chip in ['4 hours', '30 days', 'Now', '1 hour']) {
        expect(find.widgetWithText(ChoiceChip, chip), findsWidgets);
      }
      expect(chosen(tester, '4 hours'), isTrue);
      expect(chosen(tester, '30 days'), isTrue);
      expect(chosen(tester, 'Now'), isTrue);
      expect(
        says(tester),
        '180 runs over 30 days. You’re asked about renewing 3 days before '
        'the end.',
      );
      expect(tester.testTextInput.isVisible, isFalse);
      expect(
        FocusManager.instance.primaryFocus?.context?.widget,
        isNot(isA<EditableText>()),
      );

      // Both are one text, also once the form is closed.
      await tester.enterText(words, '$_task, please');
      await leave(tester);
      expect(written(tester, composer), '$_task, please');
      await tap(tester, repeat);
      expect(written(tester, words), '$_task, please');

      await tap(tester, save);
      expect(gateway.asked, [('$_task, please', 4)]);
      expect(gateway.startedSchedules, [
        (
          text: '$_task, please',
          run: _hour,
          timing: (
            every: const Duration(hours: 4),
            length: const Duration(days: 30),
            firstAt: null,
          ),
        ),
      ]);
      expect(find.byType(BottomSheet), findsNothing);
      expect(written(tester, composer), isEmpty);
      expect(gateway.sentTasks, isEmpty);
    });

    testWidgets('takes other numbers, within Atem’s limits', (tester) async {
      await open(tester);
      await form(tester);
      await tap(tester, find.text('12 hours'));
      await tap(tester, find.text('7 days'));
      expect(
        says(tester),
        '14 runs over 7 days. You’re asked about renewing 1 day before the '
        'end.',
      );
      await tap(tester, _key('often-other'));
      expect(written(tester, _key('often-count')), '12');
      await tester.enterText(_key('often-count'), '5');
      await tester.pumpAndSettle();
      expect(says(tester), startsWith('34 runs over 7 days.'));

      await tap(tester, find.widgetWithText(ChoiceChip, 'days'));
      expect(
        says(tester),
        '2 runs over 7 days. You’re asked about renewing 1 day before the '
        'end.',
      );
      await tap(tester, _key('long-other'));
      await tester.enterText(_key('long-count'), '5');
      await tester.pumpAndSettle();
      expect(says(tester), 'It has to run at least twice.');
      expect(enabled(tester, save), isFalse);

      await tap(tester, find.text('1 hour').first);
      await tester.enterText(_key('long-count'), '1');
      await tester.pumpAndSettle();
      expect(
        says(tester),
        '24 runs over 1 day. You’re asked about renewing at the last run.',
      );
      await tester.enterText(_key('long-count'), '91');
      await tester.pumpAndSettle();
      expect(says(tester), 'It can last 1 day to 90 days.');
      await tester.enterText(_key('long-count'), '40');
      await tester.pumpAndSettle();
      await tap(tester, _key('often-other'));
      await tap(tester, find.widgetWithText(ChoiceChip, 'days'));
      for (final count in ['', '0', '31']) {
        await tester.enterText(_key('often-count'), count);
        await tester.pumpAndSettle();
        expect(says(tester), 'It can run every 1 hour to 30 days.');
        expect(enabled(tester, save), isFalse);
      }
      await tester.enterText(_key('often-count'), '3');
      await tap(tester, find.widgetWithText(ChoiceChip, '24 hours'));
      await tap(tester, save);
      expect(gateway.asked.single.$2, 72);
      expect(gateway.startedSchedules.single.run, const Duration(hours: 24));
      expect(gateway.startedSchedules.single.timing, (
        every: const Duration(days: 3),
        length: const Duration(days: 40),
        firstAt: null,
      ));
    });

    testWidgets('has the deadline of the box, and a picked start', (
      tester,
    ) async {
      await open(tester);
      controller.setTaskDeadline(_codex, const Duration(hours: 24));
      await form(tester);
      expect(chosen(tester, '24 hours'), isTrue);
      await tap(tester, _key('schedule-pick'));
      await tester.tap(find.text('9'));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(chosen(tester, 'Jan 9, 10:00 AM'), isTrue);
      await tap(tester, save);
      expect(
        gateway.startedSchedules.single.timing.firstAt,
        DateTime(2027, 1, 9, 10),
      );
    });

    testWidgets('needs a text', (tester) async {
      await open(tester);
      await form(tester, '');
      expect(enabled(tester, save), isFalse);
      await tester.enterText(words, _task);
      await tester.pumpAndSettle();
      expect(enabled(tester, save), isTrue);
    });

    testWidgets('asks about a task that is done after one run', (tester) async {
      gateway.check = _once;
      await open(tester);
      await form(tester);
      await tap(tester, save);
      expect(find.text('Done after the first run'), findsOneWidget);
      expect(find.text(_once.question), findsOneWidget);
      expect(find.text('Send in Chat'), findsNothing);
      expect(find.text('Send Anyway'), findsNothing);
      expect(gateway.startedSchedules, isEmpty);
      final card = tester.getRect(find.text('Start Anyway'));
      expect(card.bottom, lessThan(tester.getRect(save).top));

      // The AI's own text isn't checked again.
      await tap(tester, find.text(_each));
      expect(written(tester, words), _each);
      expect(find.text('Done after the first run'), findsNothing);
      await tap(tester, save);
      expect(gateway.asked, hasLength(1));
      expect(gateway.startedSchedules.single.text, _each);
    });

    testWidgets('sends it once instead', (tester) async {
      gateway.check = const TaskCheck(TaskVerdict.once);
      await open(tester);
      await form(tester);
      await tap(tester, find.widgetWithText(ChoiceChip, '24 hours'));
      await tap(tester, save);
      expect(
        _in(find.byType(TaskCheckCard), 'What should each run do?'),
        findsOneWidget,
      );
      await tap(tester, find.text('Send It Once'));
      expect(gateway.sentTasks, [(_task, const Duration(hours: 24))]);
      expect(gateway.startedSchedules, isEmpty);
      expect(find.byType(BottomSheet), findsNothing);
      expect(written(tester, composer), isEmpty);
    });

    testWidgets('keeps everything when it can’t be sent once', (tester) async {
      gateway
        ..check = _once
        ..taskFailure = 'The host is busy.';
      await open(tester);
      await form(tester);
      await tap(tester, save);
      await tap(tester, find.text('Send It Once'));
      expect(find.text('The host is busy.'), findsOneWidget);
      expect(written(tester, words), _task);
      expect(controller.error, isNull);
    });

    testWidgets('starts anyway, or goes back to the text', (tester) async {
      gateway.check = const TaskCheck(
        TaskVerdict.result,
        question: 'A report, or a fix?',
      );
      await open(tester);
      await form(tester);
      await tap(tester, save);
      expect(find.text('What should come back?'), findsOneWidget);
      expect(find.text('Send It Once'), findsNothing);
      await tap(tester, find.text('Edit My Text'));
      expect(find.text('What should come back?'), findsNothing);
      expect(tester.testTextInput.isVisible, isTrue);
      await tap(tester, save);
      await tap(tester, find.text('Start Anyway'));
      expect(gateway.asked, hasLength(2));
      expect(gateway.startedSchedules.single.text, _task);
    });

    testWidgets('sends nothing once it was closed', (tester) async {
      gateway.checking = Completer();
      await open(tester);
      await form(tester);
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pump();
      expect(find.text('Checking…'), findsOneWidget);
      expect(enabled(tester, save), isFalse);
      Navigator.pop(tester.element(find.byType(BottomSheet)));
      await tester.pumpAndSettle();
      gateway.checking!.complete();
      await tester.pumpAndSettle();
      expect(gateway.startedSchedules, isEmpty);
      expect(written(tester, composer), _task);
    });

    testWidgets('sends a question in the chat', (tester) async {
      gateway.check = const TaskCheck(TaskVerdict.chat);
      await open(tester);
      await form(tester, 'How are you?');
      await tap(tester, save);
      await tap(tester, find.text('Send in Chat'));
      expect(find.byType(BottomSheet), findsNothing);
      expect(gateway.sent[_codex]!.last.markdown, 'How are you?');
      expect(gateway.startedSchedules, isEmpty);
    });

    testWidgets('goes unchecked without an answer, and says so', (
      tester,
    ) async {
      gateway.check = const GatewayFailure('ai_unavailable', '');
      await open(tester);
      await form(tester);
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await reads(tester, save, 'Sent without the check.');
      expect(gateway.startedSchedules, hasLength(1));

      controller.earlier.checksTasks = false;
      await form(tester);
      await tap(tester, save);
      expect(gateway.asked, hasLength(1));
      expect(gateway.startedSchedules, hasLength(2));
    });

    testWidgets('keeps everything when it is refused', (tester) async {
      await open(tester);
      await form(tester);
      await tap(tester, find.text('12 hours'));
      await tap(tester, find.widgetWithText(ChoiceChip, '24 hours'));
      const full = 'This host has 20 schedules. End one first.';
      gateway.scheduleFailure = const GatewayFailure('busy', full);
      await tap(tester, save);
      expect(_in(find.byType(BottomSheet), full), findsOneWidget);
      expect(
        tester.getRect(find.text(full)).top,
        greaterThan(tester.getRect(save).bottom),
      );
      expect(written(tester, words), _task);
      expect(chosen(tester, '12 hours'), isTrue);
      expect(chosen(tester, '24 hours'), isTrue);
      await tap(tester, save);
      expect(gateway.startedSchedules, hasLength(1));
      expect(find.byType(BottomSheet), findsNothing);
    });

    testWidgets('waits for a host that is away', (tester) async {
      await open(tester);
      await form(tester);
      gateway.genieOnline = false;
      gateway.emit();
      await tester.pumpAndSettle();
      expect(find.text('Genie isn’t connected.'), findsOneWidget);
      expect(enabled(tester, save), isFalse);
      expect(written(tester, words), _task);
      gateway.genieOnline = true;
      gateway.emit();
      await tester.pumpAndSettle();
      expect(enabled(tester, save), isTrue);
    });

    testWidgets('closes with the account', (tester) async {
      await open(tester);
      await form(tester);
      gateway
        ..signedIn = false
        ..generation += 1;
      gateway.emit();
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
    });
  });

  group('a change', () {
    Future<void> begin(WidgetTester tester, [Schedule? schedule]) async {
      await open(tester, schedules: [schedule ?? _schedule()]);
      await tap(tester, find.text(_schedule().text));
      await tap(tester, find.text('Change'));
    }

    final whole = '${_schedule().text} All of it.';

    testWidgets('of the words leaves the times alone', (tester) async {
      await begin(tester);
      expect(find.text('Change this schedule'), findsOneWidget);
      expect(written(tester, words), whole);
      expect(chosen(tester, 'As Planned'), isTrue);
      await tap(tester, save);
      expect(gateway.asked, isEmpty, reason: 'it is the same text');
      await tap(tester, find.text('Change'));
      await tester.enterText(words, 'New words');
      await tester.pumpAndSettle();
      await tap(tester, find.widgetWithText(ChoiceChip, '24 hours'));
      await tap(tester, save);
      expect(gateway.asked, [('New words', 4)]);
      expect(gateway.changedSchedules, [
        (id: 's1', rev: 3, text: whole, run: _hour, timing: null),
        (
          id: 's1',
          rev: 3,
          text: 'New words',
          run: const Duration(hours: 24),
          timing: null,
        ),
      ]);
    });

    testWidgets('of the times goes on from the next run', (tester) async {
      await begin(tester);
      await tap(tester, find.text('12 hours'));
      await tap(tester, save);
      expect(gateway.changedSchedules.single.timing, (
        every: const Duration(hours: 12),
        length: const Duration(days: 30),
        firstAt: DateTime(2027, 1, 7, 13),
      ));
      await tap(tester, find.text('Change'));
      await tap(tester, find.widgetWithText(ChoiceChip, 'Now'));
      await tap(tester, save);
      expect(gateway.changedSchedules.last.timing, (
        every: const Duration(hours: 4),
        length: const Duration(days: 30),
        firstAt: null,
      ));
    });

    testWidgets('keeps what was typed until it is sent or discarded', (
      tester,
    ) async {
      await begin(tester);
      await tester.enterText(words, 'Half a sentence');
      await leave(tester);
      await tap(tester, find.text('Change'));
      expect(written(tester, words), 'Half a sentence');
      await tap(tester, find.text('Discard my changes'));
      expect(written(tester, words), whole);
      expect(find.text('Discard my changes'), findsNothing);
      await leave(tester);
      await tap(tester, find.text('Change'));
      expect(written(tester, words), whole);
    });

    testWidgets('is refused once another device changed it', (tester) async {
      await begin(tester);
      await tester.enterText(words, 'New words');
      await tester.pumpAndSettle();
      final newer = PreviewGateway.repeated(
        's1',
        rev: 4,
        every: const Duration(hours: 12),
      );
      gateway
        ..scheduleFailure = const GatewayFailure(
          'stale_target',
          'This schedule has changed. Look at it again.',
        )
        ..onScheduleRequest = () {
          gateway.schedules = [newer];
          gateway.scheduleDetails['s1'] = ScheduleDetail(newer, 'Mine', []);
        };
      await tap(tester, save);
      expect(
        find.text('This schedule has changed. Look at it again.'),
        findsOneWidget,
      );
      expect(written(tester, words), 'New words');
      expect(chosen(tester, '12 hours'), isTrue);
      await tap(tester, save);
      expect(gateway.changedSchedules.single.rev, 4);
      expect(gateway.changedSchedules.single.text, 'New words');
      expect(gateway.changedSchedules.single.timing, isNull);
    });

    testWidgets('is asked about without sending it once', (tester) async {
      gateway.check = _once;
      await begin(tester);
      await tester.enterText(words, 'New words');
      await tester.pumpAndSettle();
      await tap(tester, save);
      expect(find.text('Done after the first run'), findsOneWidget);
      expect(find.text('Send It Once'), findsNothing);
      await tap(tester, find.text('Save Anyway'));
      expect(gateway.changedSchedules.single.text, 'New words');
    });

    testWidgets('waits for the whole text', (tester) async {
      await open(tester, schedules: [_schedule()]);
      gateway.scheduleDetails.clear();
      await tap(tester, find.text(_schedule().text));
      await tap(tester, find.text('Change'));
      expect(written(tester, words), isEmpty);
      expect(enabled(tester, save), isFalse);
      gateway.scheduleDetails['s1'] = ScheduleDetail(_schedule(), whole, []);
      await tap(tester, find.text('The host didn’t send the text. Try again'));
      expect(written(tester, words), whole);
      expect(enabled(tester, save), isTrue);
    });
  });

  group('the page', () {
    final report = PreviewGateway.run(
      'r2',
      MessageStatus.completed,
      dueAt: DateTime(2027, 1, 7, 9),
      answer: 'All 412 tests passed.\nNothing else.',
    );
    final failed = PreviewGateway.run(
      'r1',
      MessageStatus.paused,
      dueAt: DateTime(2027, 1, 6, 1),
      reason: 'needs a decision',
    );
    final facts = {
      'Next run': 'Today, 1:00 PM',
      'Repeats': 'Every 4 hours, 1 hour each',
      'Ends': 'Jan 31, 9:00 AM',
      'So far': '34 done, 1 failed, 2 missed',
      'Last missed': 'Today, 5:00 AM. No agent was running',
    };
    Schedule missed({ScheduleState state = ScheduleState.active}) =>
        PreviewGateway.repeated(
          's1',
          state: state,
          lastMissed: (
            at: DateTime(2027, 1, 7, 5),
            reason: ScheduleReason.noAgentRunning,
          ),
        );

    testWidgets('has the whole text and the runs', (tester) async {
      await open(tester);
      await change(tester, [missed()], runs: [report, failed]);
      await tap(tester, find.text(_schedule().text));
      expect(find.text('Schedule'), findsOneWidget);
      expect(find.text('Claude in Vox on Genie'), findsOneWidget);
      expect(find.text('${_schedule().text} All of it.'), findsOneWidget);
      for (final MapEntry(:key, :value) in facts.entries) {
        expect(find.text(key), findsOneWidget);
        expect(find.text(value), findsOneWidget);
      }
      expect(find.text('Renew for 30 days'), findsNothing);
      expect(find.text(report.answer!), findsOneWidget);
      expect(find.text('Today, 9:00 AM'), findsOneWidget);
      expect(find.text('Yesterday, 1:00 AM'), findsOneWidget);
      expect(find.text('Needs a decision'), findsOneWidget);
      expect(find.byType(TaskAction), findsNWidgets(3));
      await tap(tester, find.text('Mark done'));
      expect(gateway.workRequests, [(_genie, 'r1', WorkRequest.done)]);
      expect(gateway.readSchedules, [
        's1',
        's1',
      ], reason: 'the run may be another now');
    });

    testWidgets('follows the host', (tester) async {
      await open(tester);
      await change(tester, [missed()], runs: [failed]);
      await tap(tester, find.text(_schedule().text));
      await change(tester, [missed()], runs: [report, failed]);
      expect(gateway.readSchedules, ['s1'], reason: 'nothing of it changed');
      await change(
        tester,
        [PreviewGateway.repeated('s1', last: report)],
        runs: [report, failed],
      );
      expect(gateway.readSchedules, ['s1', 's1']);
      expect(find.text(report.answer!), findsOneWidget);

      await change(tester, [missed(state: ScheduleState.paused)]);
      expect(find.text('None while paused'), findsOneWidget);
      expect(find.text('Runs'), findsNothing);
      await tap(tester, find.text('Resume'));
      await change(tester, [_schedule()]);
      await tap(tester, find.text('Pause'));
      expect(gateway.scheduleActs, [
        ('s1', 3, ScheduleAct.resume),
        ('s1', 3, ScheduleAct.pause),
      ]);

      for (final (device, on) in [
        ('preview-device', ', on this phone'),
        ('elsewhere', ', on another device'),
        (null, ''),
      ]) {
        await change(tester, [
          PreviewGateway.repeated(
            's1',
            state: ScheduleState.ended,
            endedAt: DateTime(2027, 1, 7, 9),
            endedBy: device,
          ),
        ]);
        expect(find.text('Next run'), findsNothing);
        expect(find.text('Ended'), findsOneWidget);
        expect(find.text('Jan 7, 9:00 AM$on'), findsOneWidget);
      }
      expect(find.text('End Schedule'), findsNothing);
      expect(find.text('Start Again'), findsOneWidget);
      await change(tester, []);
      expect(find.text('This schedule is gone.'), findsOneWidget);
      expect(find.text('Claude in Vox on Genie'), findsOneWidget);
      expect(find.text('Start Again'), findsNothing);
    });

    testWidgets('closes when it is deleted here, and with the account', (
      tester,
    ) async {
      final ended = PreviewGateway.repeated('s1', state: ScheduleState.ended);
      await open(tester, schedules: [ended, _schedule('s2')]);
      await tap(tester, find.text(_schedule().text).first);
      await tap(tester, find.text('Delete').last);
      expect(find.text('Schedule'), findsNothing);
      expect(find.byType(ScheduleCard), findsOneWidget);
      await tap(tester, find.text(_schedule().text));
      await tap(tester, find.text('Change'));
      gateway
        ..signedIn = false
        ..generation += 1
        ..emit();
      await tester.pumpAndSettle();
      expect(find.text('Schedule'), findsNothing);
      expect(find.byType(BottomSheet), findsNothing);
    });

    testWidgets('asks whether to keep one whose maker is gone', (tester) async {
      await open(
        tester,
        schedules: [
          PreviewGateway.repeated(
            's1',
            state: ScheduleState.paused,
            senderRemoved: true,
          ),
        ],
      );
      await tap(tester, find.text(_schedule().text));
      expect(find.text(makerRemoved), findsOneWidget);
      await tap(tester, find.text('Keep It'));
      expect(gateway.scheduleActs, [('s1', 3, ScheduleAct.resume)]);
    });

    testWidgets('says that a host no longer has it', (tester) async {
      await open(tester, schedules: [_schedule()]);
      await tap(tester, find.text(_schedule().text));
      gateway
        ..scheduleFailure = const GatewayFailure(
          'forbidden',
          'This schedule is gone.',
        )
        ..onScheduleRequest = () {
          gateway
            ..schedules = []
            ..revision += 1;
        };
      await tap(tester, find.text('Pause'));
      expect(find.text('This schedule is gone.'), findsOneWidget);
    });

    testWidgets('renews and ends it', (tester) async {
      await open(tester);
      await change(tester, [
        PreviewGateway.repeated(
          's1',
          waits: (at: _now, reason: ScheduleReason.hostNotReady),
          mayRenew: true,
        ),
      ]);
      await tap(tester, find.text(_schedule().text));
      expect(find.text('The host isn’t ready'), findsOneWidget);
      await tap(tester, find.text('Renew for 30 days'));
      await tap(tester, find.text('End Schedule'));
      // It changes under the question.
      await change(tester, [PreviewGateway.repeated('s1', rev: 4)]);
      await tap(tester, button('End Schedule').last);
      expect(gateway.scheduleActs, [
        ('s1', 3, ScheduleAct.renew),
        ('s1', 4, ScheduleAct.end),
      ]);
    });

    testWidgets('asks again for the runs', (tester) async {
      await open(tester, schedules: [_schedule()]);
      gateway.scheduleDetails.clear();
      await tap(tester, find.text(_schedule().text));
      expect(find.text('The host didn’t send the runs.'), findsOneWidget);
      gateway.scheduleDetails['s1'] = ScheduleDetail(_schedule(), 'All', [
        report,
      ]);
      await tap(tester, find.text('Try again'));
      expect(find.text(report.answer!), findsOneWidget);
      expect(find.text('The host didn’t send the runs.'), findsNothing);
    });
  });

  testWidgets('a host says which schedules wait for an agent', (tester) async {
    Schedule orphan(String id, {ScheduleState state = ScheduleState.active}) =>
        PreviewGateway.repeated(
          id,
          session: null,
          state: state,
          text: 'Task $id',
          waits: (at: _now, reason: ScheduleReason.noAgentRunning),
        );
    await start(tester, () => AgentsHome(controller: controller));
    final line = _key('host-schedules-$_genie');
    await change(tester, [
      _schedule(),
      orphan('old', state: ScheduleState.ended),
    ]);
    expect(line, findsNothing);
    await change(tester, [_schedule(), orphan('one')]);
    expect(_in(line, '1 schedule waits for its agent'), findsOneWidget);
    await tap(tester, line);
    expect(find.text('Schedule'), findsOneWidget);
    expect(find.text('Task one All of it.'), findsOneWidget);
    await tap(tester, find.byTooltip('Back'));

    await change(tester, [orphan('one'), orphan('two')]);
    expect(_in(line, '2 schedules wait for their agents'), findsOneWidget);
    await tap(tester, line);
    expect(find.byType(ScheduleCard), findsNWidgets(2));
    await tap(tester, find.text('Task two'));
    expect(find.text('Task two All of it.'), findsOneWidget);
    await tap(tester, find.byTooltip('Back'));
    await change(tester, [_schedule()]);
    expect(find.text('No schedule waits for its agent.'), findsOneWidget);
    await tap(tester, find.byTooltip('Back'));
    expect(find.byType(AgentsHome), findsOneWidget);
    expect(line, findsNothing);
  });

  test(
    'a phone keeps what was typed and deleted, as long as it needs to',
    () async {
      final folder = await Directory.systemTemp.createTemp('schedules');
      addTearDown(() => folder.delete(recursive: true));
      gateway.folder = folder.path;
      final ended = PreviewGateway.repeated('s1', state: ScheduleState.ended);
      gateway.schedules = [ended, _schedule('s2')];
      Future<void> restart() async {
        controller = WorkspaceController(gateway, now: () => _now);
        await controller.start();
        await pumpEventQueue();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      Future<void> stop() async {
        controller.earlier.saveTyped();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        controller.dispose();
      }

      await restart();
      controller.deleteSchedule(_genie, ended);
      controller.earlier.typeSchedule(_genie, 's2', 'Half a sentence');
      await stop();
      gateway.schedulesRead = false;
      gateway.schedules = [];
      await restart();
      gateway
        ..schedulesRead = true
        ..schedules = [ended, _schedule('s2')]
        ..emit();
      await pumpEventQueue();
      expect(controller.schedule(_genie, 's1'), isNull);
      expect(controller.schedulesOf(_codex).single.id, 's2');
      expect(controller.earlier.typedSchedule(_genie, 's2'), 'Half a sentence');
      // The host forgets them, and so does the phone.
      gateway
        ..schedules = []
        ..emit();
      await pumpEventQueue();
      expect(controller.earlier.deletedSchedule(_genie, 's1'), isFalse);
      expect(controller.earlier.typedSchedule(_genie, 's2'), isEmpty);
      await stop();
    },
  );

  for (final (size, scale, keyboard) in [
    (const Size(320, 568), 1.0, 0.0),
    (const Size(320, 568), 1.0, 253.0),
    (const Size(320, 568), 2.0, 0.0),
    (const Size(320, 568), 2.0, 253.0),
    (const Size(667, 375), 1.0, 0.0),
    (const Size(667, 375), 1.0, 200.0),
  ]) {
    testWidgets('it fits ${size.width.round()}×${size.height.round()}, text '
        '×$scale, keyboard ${keyboard.round()}', (tester) async {
      for (final font in ['PlexSans', 'PlexSerif', 'PlexMono']) {
        await (FontLoader(
          font,
        )..addFont(rootBundle.load('assets/fonts/$font.ttf'))).load();
      }
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      var visible = Offset.zero & size;
      Future<void> shows(Finder part) async {
        await tester.ensureVisible(part);
        await tester.pumpAndSettle();
        final rect = tester.getRect(part);
        expect(visible.expandToInclude(rect), visible, reason: '$part $rect');
      }

      gateway.check = _once;
      await open(
        tester,
        size: size,
        schedules: [
          PreviewGateway.repeated(
            's1',
            endsAt: DateTime(2027, 1, 10, 9),
            asksRenewal: true,
            mayRenew: true,
            lastMissed: (at: _now, reason: ScheduleReason.runNotOver),
          ),
        ],
      );
      for (final label in ['Renew for 30 days', 'Change', 'Let It End']) {
        await shows(button(label));
      }
      await form(tester);
      await tap(tester, _key('often-other'));
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      visible = Offset.zero & Size(size.width, size.height - keyboard);
      await tester.pumpAndSettle();
      await shows(_key('often-count'));
      await shows(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      for (final label in ['Send It Once', 'Edit My Text', 'Start Anyway']) {
        await shows(button(label));
      }
      await shows(save);
      gateway.scheduleFailure = const GatewayFailure(
        'busy',
        'This host has 20 schedules. End one first.',
      );
      await tap(tester, find.text('Start Anyway'));
      await shows(_key('sheet-problem'));
      await shows(save);
      await leave(tester);
      tester.view.resetViewInsets();
      visible = Offset.zero & size;
      await tester.pumpAndSettle();
      await tap(tester, find.text('Ends in 3 days'));
      for (final label in ['Renew for 30 days', 'Pause', 'End Schedule']) {
        await shows(button(label));
      }
      expect(tester.takeException(), isNull);
    });
  }
}
