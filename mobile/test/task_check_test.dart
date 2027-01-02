import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/earlier.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/message_status.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/cupertino.dart' show CupertinoSwitch;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

const _task = 'Look into the login tests';
const _report =
    'Look into the login tests. Tell me which ones fail and why. Change '
    'nothing.';
const _fix =
    'Look into the login tests. Fix the ones that fail and tell me what you '
    'changed.';
const _result = TaskCheck(
  TaskVerdict.result,
  question: 'A report of what is wrong, or a fix?',
  texts: [_report, _fix],
);

class _Station extends PreviewGateway {
  _Station() : super(signedIn: true) {
    canSendTask = true;
  }
  final asked = <(String, String)>[];
  var answer = Completer<TaskCheck>();

  /// The host takes the task only then.
  Completer<void>? host;

  @override
  Future<TaskCheck> checkTask(
    String context,
    String task, {
    required String language,
    int? everyHours,
  }) {
    asked.add((task, language));
    return answer.future;
  }

  final prompts = <String>[];

  @override
  Future<void> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    List<String> files = const [],
  }) {
    prompts.add(text);
    return super.sendPrompt(context, target, text, files: files);
  }

  @override
  Future<void> removeTask(
    String context,
    AgentTarget target,
    String taskId,
  ) async {
    await host?.future;
    return super.removeTask(context, target, taskId);
  }
}

void main() {
  const codex = PreviewGateway.codex;
  final composer = find.byKey(const ValueKey('message-composer'));
  final send = find.byKey(const ValueKey('send-message'));
  final tasks = find.byKey(const ValueKey(('mode', 'Tasks')));
  final chat = find.byKey(const ValueKey(('mode', 'Chat')));
  final edit = find.text('Edit My Text');
  final anyway = find.text('Send Anyway');
  const unanswered = 'Sent without the check. The AI didn’t answer.';

  String written(WidgetTester tester) =>
      tester.widget<TextField>(composer).controller!.text;
  WorkspaceController controller(WidgetTester tester) =>
      tester.widget<ConversationPane>(find.byType(ConversationPane)).controller;

  Future<_Station> open(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    void Function(_Station gateway)? prepare,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gateway = _Station();
    prepare?.call(gateway);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    await tester.tap(tasks);
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> close(WidgetTester tester, _Station gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  // While it checks a ring turns, so nothing settles.
  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> submit(WidgetTester tester, [String text = _task]) async {
    await tester.enterText(composer, text);
    await tester.pump();
    await tester.tap(send);
    await pump(tester);
  }

  Future<void> answer(
    WidgetTester tester,
    _Station gateway,
    TaskCheck found,
  ) async {
    gateway.answer.complete(found);
    gateway.answer = Completer();
    await tester.pumpAndSettle();
  }

  Future<void> refuse(
    WidgetTester tester,
    _Station gateway,
    String code,
  ) async {
    gateway.answer.completeError(GatewayFailure(code, ''));
    gateway.answer = Completer();
    await tester.pumpAndSettle();
  }

  testWidgets('a clear task goes once it is checked', (tester) async {
    final gateway = await open(tester);
    await submit(tester, '  $_task ');
    expect(gateway.asked, [(_task, 'en-US')]);
    expect(find.text('Checking…'), findsOneWidget);
    expect(send, findsNothing);
    expect(gateway.sentTasks, isEmpty);
    await tester.enterText(composer, 'Something else');
    await tester.pump();
    expect(written(tester), '  $_task ', reason: 'it is being read');

    await answer(tester, gateway, const TaskCheck(TaskVerdict.pass));
    expect(gateway.sentTasks, [(_task, const Duration(hours: 1))]);
    expect(written(tester), isEmpty);
    expect(find.text('Checking…'), findsNothing);
    expect(find.textContaining('Sent without'), findsNothing);
    expect(send, findsOneWidget);
    await tester.enterText(composer, 'The next one');
    await tester.pump();
    expect(written(tester), 'The next one');
    await close(tester, gateway);
  });

  for (final (verdict, title) in [
    (TaskVerdict.result, 'What should come back?'),
    (TaskVerdict.goal, 'What should be done?'),
  ]) {
    testWidgets('a task without its ${verdict.name} is asked about', (
      tester,
    ) async {
      final gateway = await open(tester);
      await submit(tester);
      await answer(
        tester,
        gateway,
        TaskCheck(verdict, question: _result.question, texts: _result.texts),
      );
      expect(find.text(title), findsOneWidget);
      expect(find.text(_result.question), findsOneWidget);
      expect(find.text(_report), findsOneWidget);
      expect(find.text('Send in Chat'), findsNothing);
      expect(edit, findsOneWidget);
      expect(anyway, findsOneWidget);
      expect(gateway.sentTasks, isEmpty);
      expect(written(tester), _task);
      // It stands over the deadline, and that over the box.
      final deadline = tester.getRect(
        find.byKey(const ValueKey('task-deadline')),
      );
      expect(tester.getRect(anyway).bottom, lessThan(deadline.top));
      expect(deadline.bottom, lessThan(tester.getRect(composer).top));

      // A ready text only goes in the box.
      await tester.tap(find.text(_fix));
      await tester.pumpAndSettle();
      expect(find.text(title), findsNothing);
      expect(written(tester), _fix);
      expect(gateway.sentTasks, isEmpty);
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(gateway.asked, hasLength(1), reason: 'the AI wrote it');
      expect(gateway.sentTasks.single.$1, _fix);
      await close(tester, gateway);
    });
  }

  testWidgets('a ready text that was changed is checked', (tester) async {
    final gateway = await open(tester);
    await submit(tester);
    await answer(tester, gateway, _result);
    await tester.tap(find.text(_report));
    await tester.pumpAndSettle();
    await submit(tester, '$_report Be quick.');
    expect(gateway.asked.last.$1, '$_report Be quick.');
    expect(gateway.sentTasks, isEmpty);
    await answer(tester, gateway, const TaskCheck(TaskVerdict.pass));
    expect(gateway.sentTasks.single.$1, '$_report Be quick.');
    await close(tester, gateway);
  });

  testWidgets('one edits the own text, or sends it anyway', (tester) async {
    final gateway = await open(tester);
    bool hasCursor() => tester.widget<TextField>(composer).focusNode!.hasFocus;
    await submit(tester);
    await answer(tester, gateway, _result);
    expect(hasCursor(), isFalse, reason: 'the card has the keyboard’s room');
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(find.text(_report), findsNothing);
    expect(hasCursor(), isTrue);
    expect(written(tester), _task);
    expect(gateway.sentTasks, isEmpty);

    // Writing closes it too.
    await submit(tester);
    await answer(tester, gateway, _result);
    expect(anyway, findsOneWidget);
    await tester.enterText(composer, '$_task, please');
    await tester.pumpAndSettle();
    expect(anyway, findsNothing);

    await submit(tester);
    await answer(tester, gateway, _result);
    await tester.tap(anyway);
    await tester.pumpAndSettle();
    expect(gateway.asked, hasLength(3));
    expect(gateway.sentTasks.single.$1, _task);
    expect(written(tester), isEmpty);
    expect(anyway, findsNothing);
    expect(find.textContaining('Sent without'), findsNothing);
    await close(tester, gateway);
  });

  group('a chat message', () {
    const greeting = TaskCheck(TaskVerdict.chat);

    testWidgets('goes to the chat', (tester) async {
      final gateway = await open(tester);
      await submit(tester, 'Hello');
      await answer(tester, gateway, greeting);
      expect(find.text('This looks like a chat message'), findsOneWidget);
      expect(
        find.text(
          'Codex can answer it in the chat. A task is for work with a result.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Send in Chat'));
      await tester.pumpAndSettle();
      expect(controller(tester).chatTab(codex), ChatTab.chat);
      expect(gateway.prompts, ['Hello']);
      expect(gateway.sentTasks, isEmpty);
      expect(written(tester), isEmpty);
      await tester.tap(tasks);
      await tester.pumpAndSettle();
      expect(written(tester), isEmpty);
      expect(find.text('Send in Chat'), findsNothing);
      await close(tester, gateway);
    });

    testWidgets('waits in the box beside a file', (tester) async {
      final gateway = await open(tester);
      await tester.tap(chat);
      await tester.pumpAndSettle();
      gateway.picks = [
        (
          file: const ChatFile(
            id: 'a',
            name: 'a.log',
            size: 84,
            mediaType: 'text/plain',
          ),
          refusal: null,
        ),
      ];
      await controller(tester).addFiles(codex, FileSource.photos);
      await tester.pumpAndSettle();
      await tester.tap(tasks);
      await tester.pumpAndSettle();
      await submit(tester, 'Hello');
      await answer(tester, gateway, greeting);
      await tester.tap(find.text('Send in Chat'));
      await tester.pumpAndSettle();
      expect(controller(tester).chatTab(codex), ChatTab.chat);
      expect(find.text('a.log'), findsOneWidget);
      expect(written(tester), 'Hello');
      expect(gateway.prompts, isEmpty);
      await close(tester, gateway);
    });

    testWidgets('waits in the box when it can’t go now', (tester) async {
      final gateway = await open(tester);
      await submit(tester, '!ls');
      await answer(tester, gateway, greeting);
      await tester.tap(find.text('Send in Chat'));
      await tester.pumpAndSettle();
      expect(written(tester), '!ls', reason: 'a command would run at once');

      await tester.tap(tasks);
      await tester.pumpAndSettle();
      await submit(tester, 'Hello');
      await answer(tester, gateway, greeting);
      gateway.codexControl = false;
      gateway.emit();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send in Chat'));
      await tester.pumpAndSettle();
      expect(controller(tester).chatTab(codex), ChatTab.chat);
      expect(written(tester), 'Hello');
      expect(gateway.prompts, isEmpty);
      expect(gateway.sentTasks, isEmpty);
      await close(tester, gateway);
    });
  });

  group('without an answer', () {
    testWidgets('the task goes after 10 seconds', (tester) async {
      final gateway = await open(tester);
      await submit(tester);
      await tester.pump(const Duration(seconds: 9));
      expect(gateway.sentTasks, isEmpty);
      final late = gateway.answer;
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpAndSettle();
      expect(gateway.sentTasks.single.$1, _task);
      expect(find.text(unanswered), findsOneWidget);
      late.complete(_result);
      await tester.pumpAndSettle();
      expect(anyway, findsNothing);
      expect(find.text(unanswered), findsOneWidget);

      await tester.enterText(composer, 'N');
      await tester.pumpAndSettle();
      expect(find.text(unanswered), findsNothing);
      await close(tester, gateway);
    });

    for (final (code, line) in [
      ('unavailable', unanswered),
      ('ai_no_answer', unanswered),
      ('sign_in_required', unanswered),
      ('ai_daily_limit', 'Sent without the check. Today’s checks are used up.'),
      ('ai_not_set_up', null),
    ]) {
      testWidgets('the task goes, and why: $code', (tester) async {
        final gateway = await open(tester);
        await submit(tester);
        await refuse(tester, gateway, code);
        expect(gateway.sentTasks.single.$1, _task);
        expect(written(tester), isEmpty);
        expect(
          find.textContaining('Sent without'),
          line == null ? findsNothing : findsOneWidget,
        );
        if (line != null) {
          expect(find.text(line), findsOneWidget);
          // Another tab, and it is over.
          await tester.tap(chat);
          await tester.pumpAndSettle();
          await tester.tap(tasks);
          await tester.pumpAndSettle();
          expect(find.text(line), findsNothing);
        }
        await close(tester, gateway);
      });
    }

    testWidgets('a task the host refuses wasn’t sent', (tester) async {
      final gateway = await open(
        tester,
        prepare: (gateway) => gateway.taskFailure = 'The agent is gone.',
      );
      await submit(tester);
      gateway.answer.completeError(const GatewayFailure('unavailable', ''));
      await pump(tester);
      expect(find.text('The agent is gone.'), findsOneWidget);
      expect(find.textContaining('Sent without'), findsNothing);
      expect(written(tester), _task);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await close(tester, gateway);
    });

    testWidgets('the line goes with the next task', (tester) async {
      final gateway = await open(
        tester,
        prepare: (gateway) => gateway.tasks = [
          PreviewGateway.task('done', MessageStatus.completed, prompt: 'Tidy'),
        ],
      );
      await submit(tester);
      await refuse(tester, gateway, 'unavailable');
      expect(find.text(unanswered), findsOneWidget);
      await tester.ensureVisible(find.text('Send again'));
      await tester.tap(find.text('Send again'));
      await tester.pumpAndSettle();
      expect(gateway.sentTasks.last.$1, 'Tidy');
      expect(gateway.asked, hasLength(1), reason: 'it went before');
      expect(find.text(unanswered), findsNothing);
      await close(tester, gateway);
    });
  });

  group('whoever leaves while it is checked sends nothing', () {
    for (final (where, leave)
        in <(String, Future<void> Function(WidgetTester))>[
          (
            'to the chat and back',
            (tester) async {
              await tester.tap(chat);
              await pump(tester);
              await tester.tap(tasks);
            },
          ),
          ('to Chats', (tester) => tester.tap(find.byTooltip('Back to chats'))),
          (
            'to another chat',
            (tester) =>
                controller(tester).selectConversation(PreviewGateway.claude),
          ),
          (
            'to another app',
            (tester) async {
              for (final foreground in [false, true]) {
                await controller(tester).setForeground(foreground);
              }
            },
          ),
        ]) {
      testWidgets(where, (tester) async {
        final gateway = await open(tester);
        final kept = controller(tester);
        await submit(tester);
        await leave(tester);
        await pump(tester);
        await answer(tester, gateway, const TaskCheck(TaskVerdict.pass));
        expect(gateway.sentTasks, isEmpty);
        expect(kept.draft(codex), _task);
        expect(find.text('Checking…'), findsNothing);
        await close(tester, gateway);
      });
    }

    testWidgets('and nothing is asked later', (tester) async {
      final gateway = await open(tester);
      await submit(tester);
      await tester.tap(chat);
      await pump(tester);
      await answer(tester, gateway, _result);
      await tester.tap(tasks);
      await tester.pumpAndSettle();
      expect(anyway, findsNothing);
      expect(written(tester), _task);
      await close(tester, gateway);
    });

    testWidgets('nor when all is closed', (tester) async {
      final gateway = await open(tester);
      await submit(tester);
      final late = gateway.answer;
      await close(tester, gateway);
      late.complete(const TaskCheck(TaskVerdict.pass));
      await tester.idle();
      expect(gateway.sentTasks, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('the question stays while one looks at another app', (
    tester,
  ) async {
    final gateway = await open(tester);
    await submit(tester);
    await answer(tester, gateway, _result);
    for (final foreground in [false, true]) {
      await controller(tester).setForeground(foreground);
      await tester.pumpAndSettle();
    }
    expect(find.text(_report), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('a checked task waits for another request', (tester) async {
    final gateway = await open(
      tester,
      prepare: (gateway) => gateway.tasks = [
        PreviewGateway.task('done', MessageStatus.completed, prompt: 'Tidy'),
      ],
    );
    await submit(tester);
    gateway.host = Completer();
    await tester.ensureVisible(find.text('Delete'));
    await tester.tap(find.text('Delete'));
    await pump(tester);
    gateway.answer.complete(const TaskCheck(TaskVerdict.pass));
    await pump(tester);
    expect(gateway.sentTasks, isEmpty);
    gateway.host!.complete();
    await tester.pumpAndSettle();
    expect(gateway.removedTasks, ['done']);
    expect(gateway.sentTasks.single.$1, _task);
    await close(tester, gateway);
  });

  testWidgets('only a task is checked, and one that can go', (tester) async {
    final gateway = await open(tester);
    await submit(tester, 'a' * (17 * 1024 + 1));
    expect(
      find.text('This task is too large. Shorten it and try again.'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(chat);
    await tester.pumpAndSettle();
    await tester.enterText(composer, 'Hello');
    await tester.pump();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(gateway.prompts, ['Hello']);
    expect(gateway.asked, isEmpty);
    await close(tester, gateway);
  });

  testWidgets('Account switches it off', (tester) async {
    final gateway = await open(tester);
    await tester.tap(find.byTooltip('Back to chats'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Account').last);
    await tester.pumpAndSettle();
    final row = find.widgetWithText(ListTile, 'Check tasks before sending');
    final toggle = find.descendant(
      of: row,
      matching: find.byType(CupertinoSwitch),
    );
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    expect(
      find.text(
        'The Station’s AI reads the task’s text and asks if something is '
        'missing.',
      ),
      findsOneWidget,
    );
    expect(tester.widget<CupertinoSwitch>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<CupertinoSwitch>(toggle).value, isFalse);

    await tester.tap(find.text('Chats').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    await submit(tester);
    await tester.pumpAndSettle();
    expect(gateway.asked, isEmpty);
    expect(gateway.sentTasks.single.$1, _task);
    expect(find.textContaining('Sent without'), findsNothing);
    await close(tester, gateway);
  });

  test('the switch is kept until signing out', () async {
    final folder = await Directory.systemTemp.createTemp('task-check');
    addTearDown(() => folder.delete(recursive: true));
    Future<Earlier> earlier() async {
      final kept = Earlier(() async => folder.path)..open('a');
      await kept.mayTalkAbout('');
      return kept;
    }

    // Polish and Translate were switched before the check was there.
    final own = sha256.convert(utf8.encode('a')).toString().substring(0, 32);
    await Directory('${folder.path}/$own').create();
    await File('${folder.path}/$own/rewrites').writeAsString('["translate"]');
    final kept = await earlier();
    expect(kept.shows(AiAction.translate), isTrue);
    expect(kept.shows(AiAction.polish), isFalse);
    expect(kept.checksTasks, isTrue);

    kept.checksTasks = false;
    await kept.mayTalkAbout('');
    expect((await earlier()).checksTasks, isFalse);
    // Switched before the saved one is read.
    final early = Earlier(() async => folder.path)
      ..open('a')
      ..checksTasks = true;
    await early.mayTalkAbout('');
    expect(early.checksTasks, isTrue);
    expect((await earlier()).checksTasks, isTrue);
    early.checksTasks = false;
    await early.clear();
    expect(early.checksTasks, isTrue);
    expect((await earlier()).checksTasks, isTrue);
  });

  test('the check crosses to the native side', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('build.agora.astation/mobile.v1');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final calls = <List<Object?>>[];
    Object? answer;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add([call.method, call.arguments]);
      if (answer case final String code) throw PlatformException(code: code);
      return answer;
    });
    const gateway = NativeGateway();
    Future<TaskCheck> check() =>
        gateway.checkTask('c', _task, language: 'en-US');
    answer = {
      'verdict': 'result',
      'question': 'A report, or a fix?',
      'texts': [_report],
    };
    final found = await check();
    expect(calls.single, [
      'checkTask',
      {'context': 'c', 'task': _task, 'language': 'en-US'},
    ]);
    expect(found.verdict, TaskVerdict.result);
    expect(found.question, 'A report, or a fix?');
    expect(found.texts, [_report]);
    answer = {'verdict': 'pass'};
    expect((await check()).verdict, TaskVerdict.pass);
    expect((await check()).texts, isEmpty);

    Matcher fails(String code) => throwsA(
      isA<GatewayFailure>().having((failure) => failure.code, 'code', code),
    );
    answer = {'verdict': 'twice'};
    await expectLater(check(), fails('invalid_response'));
    answer = null;
    await expectLater(check(), fails('invalid_response'));
    answer = 'ai_daily_limit';
    await expectLater(check(), fails('ai_daily_limit'));
  });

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
      final gateway = await open(
        tester,
        prepare: (gateway) => gateway.tasks = [
          PreviewGateway.task('done', MessageStatus.completed, prompt: 'Tidy'),
        ],
      );
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await tester.pumpAndSettle();
      final visible = Offset.zero & Size(size.width, size.height - keyboard);
      void shows(Finder part) {
        final rect = tester.getRect(part);
        expect(visible.expandToInclude(rect), visible, reason: '$part $rect');
      }

      await submit(tester);
      shows(find.text('Checking…'));
      shows(composer);
      gateway.answer.complete(_result);
      gateway.answer = Completer();
      await tester.pumpAndSettle();
      for (final part in [
        find.text('What should come back?'),
        find.text('Edit My Text'),
        find.text('Send Anyway'),
      ]) {
        await tester.ensureVisible(part);
        await tester.pumpAndSettle();
        shows(part);
      }
      shows(send);
      shows(composer);
      await tester.tap(anyway);
      await tester.pumpAndSettle();
      expect(gateway.sentTasks.single.$1, _task);

      await submit(tester);
      await answer(tester, gateway, const TaskCheck(TaskVerdict.chat));
      await tester.ensureVisible(find.text('Send in Chat'));
      await tester.pumpAndSettle();
      shows(find.text('Send in Chat'));
      expect(tester.takeException(), isNull);
      // The card closed the keyboard.
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send in Chat'));
      await tester.pumpAndSettle();
      expect(gateway.prompts, [_task]);
      await close(tester, gateway);
    });
  }

  testWidgets('a screen reader has the card’s buttons', (tester) async {
    final semantics = tester.ensureSemantics();
    final gateway = await open(tester);
    await submit(tester);
    expect(
      tester.getSemantics(find.text('Checking…')),
      isSemantics(label: 'Checking…', isLiveRegion: true),
    );
    await answer(tester, gateway, _result);
    expect(
      tester.getSemantics(find.text('What should come back?')),
      isSemantics(isHeader: true, isLiveRegion: true),
    );
    expect(
      tester.getSemantics(find.text(_report)),
      isSemantics(
        label: _report,
        hint: 'Puts it in the box',
        isButton: true,
        hasTapAction: true,
      ),
    );
    await close(tester, gateway);
    semantics.dispose();
  });
}
