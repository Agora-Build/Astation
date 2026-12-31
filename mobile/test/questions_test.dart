import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/questions.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

const _claude = PreviewGateway.claude;

const mergeQuestion = AskedQuestion(
  text: 'Should I merge both pull requests?',
  options: [
    (
      label: 'Merge and deploy dev',
      description: 'Squash-merge both and remove the branches.',
    ),
    (label: 'Not yet', description: 'Leave both open.'),
  ],
);
const testsQuestion = AskedQuestion(
  header: 'Tests',
  text: 'Which tests should I run before that?',
  several: true,
  options: [
    (label: 'Android', description: 'About 4 minutes.'),
    (label: 'iPhone', description: 'Needs a free Mac.'),
    (label: 'Station', description: ''),
  ],
);
const _one = Ask.questions([mergeQuestion]);
const _two = Ask.questions([mergeQuestion, testsQuestion]);
const planText =
    '## Move the sign-in code\n\n'
    '1. Take the token check out of `src/auth.ts` into a file of its own.\n'
    '2. Use it on the sign-in page and in the settings.\n'
    '3. Add a test for an expired token, and one for no network.\n'
    '4. Remove the old copy in `src/legacy`.\n'
    '5. Run all tests and open a pull request.\n';

ApprovalRequest card(
  Ask ask, {
  ChatRequestStatus? receipt,
  bool canAnswer = true,
  String review = 'review-1',
}) => ApprovalRequest(
  id: 'asked-1',
  target: _claude,
  summary: ask.plan == null ? 'AskUserQuestion' : 'ExitPlanMode',
  command: 'one line of it',
  reviewId: review,
  canAnswer: canAnswer,
  receipt: receipt,
  state: ApprovalState.pending,
  ask: ask,
);

ChatMessage _said(AskRecord record, {List<ToolActivity> tools = const []}) =>
    ChatMessage(
      id: 'asks',
      role: MessageRole.assistant,
      markdown: '',
      createdAt: DateTime(2026, 12, 30, 12),
      tools: tools,
      asks: [record],
    );

void main() {
  group('an answer', () {
    AskAnswer said(List<int> options, [String words = '']) =>
        (options: options, words: words);
    bool one(AskAnswer answer) => _one.takes([answer]);
    bool several(AskAnswer answer) =>
        const Ask.questions([testsQuestion]).takes([answer]);

    test('to a question has one option or own words', () {
      expect(one(said([1])), isTrue);
      expect(one(said([], 'Only the first one')), isTrue);
      expect(one(said([])), isFalse);
      expect(one(said([0, 1])), isFalse);
      expect(one(said([0], 'And this')), isFalse);
      expect(one(said([2])), isFalse);
      expect(one(said([-1])), isFalse);
    });

    test('to one that takes several has some, with or without words', () {
      expect(several(said([0, 2])), isTrue);
      expect(several(said([0, 1, 2], 'And the relay')), isTrue);
      expect(several(said([], 'None of them')), isTrue);
      expect(several(said([])), isFalse);
      expect(several(said([2, 0])), isFalse);
      expect(several(said([1, 1])), isFalse);
      expect(several(said([0, 3])), isFalse);
    });

    test('has no more words than a host takes', () {
      expect(one(said([], 'é' * 1024)), isTrue);
      expect(one(said([], '${'é' * 1024}.')), isFalse);
      expect(one(said([], 'one\ntwo')), isTrue);
      expect(one(said([], 'one\ttwo')), isTrue);
      expect(one(said([], 'one\rtwo')), isFalse);
      expect(sendable(' one\r\ntwo\tthree\u0007\n'), 'one\ntwo\tthree');
    });

    test('belongs to all questions, and to no plan', () {
      expect(
        _two.takes([
          said([0]),
        ]),
        isFalse,
      );
      expect(
        _two.takes([
          said([0]),
          said([1]),
        ]),
        isTrue,
      );
      expect(const Ask.plan(planText).takes([]), isFalse);
    });
  });

  group('the native side', () {
    test('tells an open card', () {
      final json = {
        'id': 'a',
        'target': _claude.toJson(),
        'reviewId': 'r',
        'summary': 'AskUserQuestion',
        'command': 'Which?',
        'canAnswer': true,
        'state': 'pending',
        'rules': <Object?>[],
        'questions': [
          {
            'header': 'Tests',
            'text': 'Which?',
            'several': true,
            'options': [
              {'label': 'Android', 'description': ''},
            ],
          },
        ],
      };
      expect(
        ApprovalRequest.fromJson(json).ask,
        const Ask.questions([
          AskedQuestion(
            header: 'Tests',
            text: 'Which?',
            several: true,
            options: [(label: 'Android', description: '')],
          ),
        ]),
      );
      json
        ..remove('questions')
        ..['plan'] = planText;
      expect(ApprovalRequest.fromJson(json).ask, const Ask.plan(planText));
      json.remove('plan');
      expect(ApprovalRequest.fromJson(json).ask, isNull);
    });

    test('tells what became of one', () {
      AskRecord read(String state, [Map<String, Object?> more = const {}]) =>
          AskRecord.fromJson({
            'id': 'a',
            'state': state,
            'plan': planText,
            ...more,
          });
      expect(read('denied', {'note': 'Smaller'}).note, 'Smaller');
      expect(read('answered_terminal').state, AskState.terminal);
      final answered = read('answered', {
        'answers': [
          {
            'options': [0, 2],
          },
          {'options': <int>[], 'text': 'Later'},
        ],
      });
      expect(answered.answers.first.options, [0, 2]);
      expect(answered.answers.last.words, 'Later');
      expect(() => read('unheard_of'), throwsFormatException);
    });
  });

  test('a card names itself by its question or how its plan begins', () {
    expect(askTitle(_two), mergeQuestion.text);
    expect(askTitle(const Ask.plan(planText)), 'Move the sign-in code');
    expect(askTitle(const Ask.plan('---\n\n**Yes**')), isNotEmpty);
    expect(askLabel(_one, 'claude'), 'Claude asks');
    expect(askLabel(_two, 'claude'), 'Claude asks two things');
    expect(askLabel(const Ask.plan('x'), 'claude'), 'Claude has a plan');
    expect(
      latestLine([_said(_record(_one, AskState.answered))]),
      mergeQuestion.text,
    );
  });

  Future<PreviewGateway> open(
    WidgetTester tester,
    Ask ask, {
    PreviewGateway? phone,
    bool chat = true,
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final gateway = phone ?? PreviewGateway(signedIn: true);
    gateway.askCard = card(ask);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    if (chat) {
      await tester.tap(find.text('Open Chat'));
      await tester.pumpAndSettle();
    }
    return gateway;
  }

  Future<void> close(WidgetTester tester, PreviewGateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Finder choice(String label) => find.ancestor(
    of: find.descendant(
      of: find.byType(QuestionCard),
      matching: find.text(label),
    ),
    matching: find.byType(InkWell),
  );
  Finder button(String label) => find.ancestor(
    of: find.descendant(
      of: find.byType(QuestionCard),
      matching: find.text(label),
    ),
    matching: find.bySubtype<ButtonStyleButton>(),
  );
  bool enabled(WidgetTester tester, String label) =>
      tester.widget<ButtonStyleButton>(button(label)).enabled;
  Set<IconData> marks(WidgetTester tester, String label) => {
    for (final icon in tester.widgetList<Icon>(
      find.descendant(of: choice(label), matching: find.byType(Icon)),
    ))
      icon.icon!,
  };
  final words = find.descendant(
    of: find.byType(QuestionCard),
    matching: find.byType(TextField),
  );
  const other = 'Something else…';
  final round = {Icons.circle};
  final square = {Icons.check_rounded};

  testWidgets('a question is answered with one of its choices', (tester) async {
    final gateway = await open(tester, _one);
    expect(find.text('Claude asks'), findsOneWidget);
    expect(find.text('Allow once'), findsNothing);
    expect(find.text('You can choose several.'), findsNothing);
    expect(enabled(tester, 'Send'), isFalse);

    await tap(tester, choice('Not yet'));
    expect(marks(tester, 'Not yet'), round);
    await tap(tester, choice('Merge and deploy dev'));
    expect(marks(tester, 'Merge and deploy dev'), round);
    expect(marks(tester, 'Not yet'), isEmpty);
    await tap(tester, button('Send'));

    expect(gateway.lastDecision, 'answer');
    expect(gateway.lastAnswers!.single.options, [0]);
    expect(gateway.lastAnswers!.single.words, isEmpty);
    expect(gateway.lastMessage, isNull);
    await close(tester, gateway);
  });

  testWidgets('or with own words, which take the place of a choice', (
    tester,
  ) async {
    final gateway = await open(tester, _one);
    await tap(tester, choice('Not yet'));
    await tap(tester, choice(other));
    expect(marks(tester, other), round);
    expect(marks(tester, 'Not yet'), isEmpty);
    expect(enabled(tester, 'Send'), isFalse);
    expect(tester.testTextInput.isVisible, isTrue);
    expect(
      tester.widget<TextField>(words).textInputAction,
      anyOf(isNull, TextInputAction.newline),
    );

    await tester.enterText(words, '  \n ');
    await tester.pump();
    expect(enabled(tester, 'Send'), isFalse);
    await tester.enterText(words, 'Only the first one.\nThe other waits.\n');
    await tester.pump();
    await tap(tester, choice('Not yet'));
    expect(words, findsNothing);
    await tap(tester, choice(other));
    expect(
      tester.widget<TextField>(words).controller!.text,
      'Only the first one.\nThe other waits.\n',
    );
    await tap(tester, button('Send'));
    expect(gateway.lastAnswers!.single.options, isEmpty);
    expect(
      gateway.lastAnswers!.single.words,
      'Only the first one.\nThe other waits.',
    );
    await close(tester, gateway);
  });

  testWidgets('the box for them stays above the keyboard', (tester) async {
    final gateway = await open(tester, _two);
    await tap(tester, choice(other).first);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pumpAndSettle();
    expect(words.hitTestable(), findsOneWidget);
    await tester.enterText(words, 'One\nTwo\nThree\nFour');
    await tester.pumpAndSettle();
    expect(words.hitTestable(), findsOneWidget);
    expect(tester.getRect(words).bottom, lessThan(844 - 320));
    await close(tester, gateway);
  });

  testWidgets('words that are too long are not sent', (tester) async {
    final gateway = await open(tester, _one);
    await tap(tester, choice(other));
    await tester.enterText(words, 'é' * 1024);
    await tester.pumpAndSettle();
    expect(find.text('2048 / 2048'), findsOneWidget);
    expect(enabled(tester, 'Send'), isTrue);
    await tester.enterText(words, 'é' * 1025);
    await tester.pumpAndSettle();
    expect(
      find.text('This text is too long. It can have up to 2 KB.'),
      findsOneWidget,
    );
    expect(enabled(tester, 'Send'), isFalse);
    await close(tester, gateway);
  });

  testWidgets('several questions go with one Send, once each has an answer', (
    tester,
  ) async {
    final gateway = await open(tester, _two);
    expect(find.text('Claude asks two things'), findsOneWidget);
    expect(find.text('Tests'), findsOneWidget);
    expect(find.text('You can choose several.'), findsOneWidget);
    expect(button('Send'), findsOneWidget);

    await tap(tester, choice('Merge and deploy dev'));
    expect(enabled(tester, 'Send'), isFalse);
    await tap(tester, choice('Station'));
    expect(enabled(tester, 'Send'), isTrue);
    expect(marks(tester, 'Station'), square);
    await tap(tester, choice('Station'));
    expect(enabled(tester, 'Send'), isFalse);
    await tap(tester, choice('Station'));
    await tap(tester, choice('Android'));
    await tap(tester, choice(other).last);
    await tester.enterText(words, 'And the relay');
    await tester.pumpAndSettle();
    await tap(tester, button('Send'));
    expect(gateway.lastAnswers!.first.options, [0]);
    expect(gateway.lastAnswers!.last.options, [0, 2]);
    expect(gateway.lastAnswers!.last.words, 'And the relay');
    await close(tester, gateway);
  });

  testWidgets('Don’t Answer denies it without a word', (tester) async {
    final gateway = await open(tester, _one);
    await tap(tester, choice('Not yet'));
    await tap(tester, button('Don’t Answer'));
    expect(gateway.lastDecision, 'deny');
    expect((gateway.lastMessage, gateway.lastAnswers), (null, null));
    await close(tester, gateway);
  });

  testWidgets(
    'what is chosen stays when the chat, the host or the card comes back',
    (tester) async {
      final gateway = await open(tester, _two);
      await tap(tester, choice('Not yet'));
      await tap(tester, choice('iPhone'));
      await tap(tester, choice(other).last);
      await tester.enterText(words, 'Half a thought');
      await tester.pumpAndSettle();

      void stays() {
        expect(marks(tester, 'Not yet'), round);
        expect(marks(tester, 'iPhone'), square);
        expect(
          tester.widget<TextField>(words).controller!.text,
          'Half a thought',
        );
      }

      await tester.tap(find.byTooltip('Back to chats'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Astation mobile').last);
      await tester.pumpAndSettle();
      expect(find.byType(QuestionCard), findsNothing);
      await tester.tap(find.byTooltip('Back to chats'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Open Chat'));
      await tester.tap(find.text('Open Chat'));
      await tester.pumpAndSettle();
      stays();
      expect(tester.testTextInput.isVisible, isFalse);

      // A new connection reviews it anew, after a moment without its cards.
      gateway
        ..askCard = null
        ..answered.addAll(['approval-test', 'approval-docs'])
        ..emit();
      await tester.pumpAndSettle();
      gateway
        ..askCard = card(_two, review: 'review-2')
        ..emit();
      await tester.pumpAndSettle();
      stays();

      // Another question under the same name starts empty.
      gateway
        ..askCard = card(
          const Ask.questions([testsQuestion, mergeQuestion]),
          review: 'review-3',
        )
        ..emit();
      await tester.pumpAndSettle();
      expect(marks(tester, 'iPhone'), isEmpty);
      expect(words, findsNothing);
      await close(tester, gateway);
    },
  );

  testWidgets('it waits for the receipt, and a refusal gives it back', (
    tester,
  ) async {
    final gateway = await open(tester, _one);
    var answer = Completer<CommandResult>();
    gateway.onAnswer = () => answer.future;
    await tap(tester, choice('Not yet'));
    await tester.tap(button('Send'));
    await tester.pump();
    expect(enabled(tester, 'Send'), isFalse);
    expect(enabled(tester, 'Don’t Answer'), isFalse);
    expect(tester.widget<InkWell>(choice('Not yet')).onTap, isNull);

    // Without a receipt yet.
    gateway
      ..askCard = card(
        _one,
        review: 'review-2',
        canAnswer: false,
        receipt: const ChatRequestStatus('q', 'pending', null),
      )
      ..emit();
    answer.complete(const CommandResult(requestId: 'q', status: 'pending'));
    await tester.pumpAndSettle();
    expect(find.text('Waiting for receipt'), findsOneWidget);
    expect(enabled(tester, 'Send'), isFalse);
    expect(marks(tester, 'Not yet'), round);

    gateway
      ..askCard = card(
        _one,
        review: 'review-3',
        receipt: const ChatRequestStatus('q', 'rejected', 'invalid_request'),
      )
      ..emit();
    await tester.pumpAndSettle();
    expect(
      find.text('Claude couldn’t take this answer. Try again.'),
      findsOneWidget,
    );
    expect(find.textContaining('invalid_request'), findsNothing);
    expect(find.text('Claude asks'), findsOneWidget);
    expect(marks(tester, 'Not yet'), round);

    answer = Completer()
      ..complete(const CommandResult(requestId: 'r', status: 'completed'));
    await tap(tester, button('Send'));
    expect(gateway.commandCount, 2);
    expect(gateway.lastAnswers!.single.options, [1]);
    await close(tester, gateway);
  });

  test('the words are about the agent that asks', () {
    expect(askLabel(_two, 'codex'), 'Codex asks two things');
    expect(askLabel(_one, null), 'The agent asks');
    expect(
      askRefusal(null, 'codex'),
      'Codex couldn’t take this answer. Try again.',
    );
    expect(
      askRefusal('stale_target', null),
      'The agent no longer waits for this answer.',
    );
  });

  testWidgets('a refusal has its own words', (tester) async {
    for (final (detail, line) in const [
      (
        'own words need the prompt permission',
        'This device can’t send your own words. Choose one of the answers.',
      ),
      ('stale_target', 'Claude no longer waits for this answer.'),
      ('a question has no answer', 'Answer every question first.'),
      ('the text is empty', 'Answer every question first.'),
      (
        'an answer is stuck in the terminal; finish it there',
        'An answer is stuck in the terminal. Finish it there, or choose Don’t Answer.',
      ),
      (null, 'Claude couldn’t take this answer. Try again.'),
    ]) {
      final gateway = PreviewGateway(signedIn: true);
      await open(tester, _one, phone: gateway);
      gateway
        ..askCard = card(
          _one,
          review: 'review-2',
          receipt: ChatRequestStatus('q', 'rejected', detail),
        )
        ..emit();
      await tester.pumpAndSettle();
      expect(find.text(line), findsOneWidget);
      await tap(tester, button('Don’t Answer'));
      expect(gateway.lastDecision, 'deny');
      await close(tester, gateway);
    }
  });

  testWidgets('it goes when somebody was first, there or on another device', (
    tester,
  ) async {
    for (final (record, line) in [
      (_record(_two, AskState.terminal), 'Answered in the terminal'),
      (
        _record(
          _two,
          AskState.answered,
          answers: const [
            (options: [0], words: ''),
            (options: [2], words: ''),
          ],
        ),
        'You answered',
      ),
    ]) {
      final gateway = await open(tester, _two);
      await tap(tester, choice('Not yet'));
      gateway
        ..askCard = null
        ..answered.addAll(['approval-test', 'approval-docs'])
        ..sent[_claude] = [_said(record)]
        ..emit();
      await tester.pumpAndSettle();
      expect(find.byType(QuestionCard), findsNothing);
      expect(find.text(line), findsOneWidget);
      expect(find.text(mergeQuestion.text), findsOneWidget);
      await close(tester, gateway);
    }
  });

  testWidgets('without the right to write it offers no own words', (
    tester,
  ) async {
    final gateway = await open(
      tester,
      _one,
      phone: PreviewGateway(signedIn: true)..writes = false,
    );
    expect(find.text(other), findsNothing);
    await tap(tester, choice('Not yet'));
    await tap(tester, button('Send'));
    expect(gateway.lastAnswers!.single.options, [1]);
    await close(tester, gateway);
  });

  testWidgets('a plan shows how it begins, and all of it on request', (
    tester,
  ) async {
    final gateway = await open(tester, Ask.plan(planText * 4));
    expect(find.text('Claude has a plan'), findsOneWidget);
    expect(button('Go Ahead').hitTestable(), findsOneWidget);
    expect(find.text(other), findsNothing);
    expect(find.textContaining('##'), findsNothing);
    final height = tester.getSize(find.byType(QuestionCard)).height;
    await tap(tester, button('Show all'));
    expect(
      tester.getSize(find.byType(QuestionCard)).height,
      greaterThan(height + 200),
    );
    await tap(tester, button('Show less'));
    expect(tester.getSize(find.byType(QuestionCard)).height, height);
    await tap(tester, button('Go Ahead'));
    expect(gateway.lastDecision, 'allowOnce');
    expect((gateway.lastMessage, gateway.lastAnswers), (null, null));
    await close(tester, gateway);
  });

  testWidgets('a short plan has nothing to unfold and loads no picture', (
    tester,
  ) async {
    final gateway = await open(
      tester,
      const Ask.plan('Say yes. ![a map](https://example.com/map.png)'),
    );
    expect(button('Show all'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(QuestionCard),
        matching: find.byType(Image),
      ),
      findsNothing,
    );
    expect(
      find.textContaining('[Image: a map]', findRichText: true),
      findsWidgets,
    );
    await close(tester, gateway);
  });

  testWidgets('Change It… sends what should be different', (tester) async {
    final gateway = await open(tester, const Ask.plan(planText));
    await tap(tester, button('Change It…'));
    expect(button('Go Ahead'), findsNothing);
    expect(find.text('What should Claude change?'), findsOneWidget);
    expect(enabled(tester, 'Send'), isFalse);
    await tester.enterText(words, 'Leave src/legacy as it is.');
    await tester.pumpAndSettle();
    await tap(tester, button('Cancel'));
    expect(words, findsNothing);
    await tap(tester, button('Change It…'));
    await tap(tester, button('Send'));
    expect(gateway.lastDecision, 'deny');
    expect(gateway.lastMessage, 'Leave src/legacy as it is.');
    await close(tester, gateway);
  });

  testWidgets('a wish may be as long as own words', (tester) async {
    final gateway = await open(tester, const Ask.plan(planText));
    await tap(tester, button('Change It…'));
    await tester.enterText(words, 'x' * 2049);
    await tester.pumpAndSettle();
    expect(enabled(tester, 'Send'), isFalse);
    await tester.enterText(words, '${'x\t' * 1023}xx');
    await tester.pumpAndSettle();
    await tap(tester, button('Send'));
    expect(gateway.lastMessage, '${'x\t' * 1023}xx');
    await close(tester, gateway);
  });

  testWidgets('a list shows the question and one button to its chat', (
    tester,
  ) async {
    for (final (ask, title, label) in [
      (_two, mergeQuestion.text, 'Claude asks two things'),
      (const Ask.plan(planText), 'Move the sign-in code', 'Claude has a plan'),
    ]) {
      final gateway = await open(tester, ask, chat: false);
      expect(find.text(title), findsOneWidget);
      expect(find.text(label), findsOneWidget);
      expect(find.text('Merge and deploy dev'), findsNothing);
      expect(find.textContaining('AskUserQuestion'), findsNothing);
      expect(find.text('Review request'), findsNothing);
      await tester.tap(find.text('Open Chat'));
      await tester.pumpAndSettle();
      expect(find.byType(ConversationPane), findsOneWidget);
      expect(find.byType(QuestionCard), findsOneWidget);
      await close(tester, gateway);
    }
  });

  testWidgets('a tall card opens at its top, also from another tab', (
    tester,
  ) async {
    final gateway = await open(
      tester,
      const Ask.questions([
        mergeQuestion,
        testsQuestion,
        testsQuestion,
        mergeQuestion,
      ]),
      size: const Size(390, 640),
    );
    final head = find.text('Claude asks four things');
    expect(tester.getRect(head).top, inInclusiveRange(40, 200));
    await close(tester, gateway);
  });

  group('in the chat', () {
    Future<void> shows(
      WidgetTester tester,
      AskRecord record,
      List<String> lines, {
      DeviceAccess access = DeviceAccess.control,
    }) async {
      final gateway = PreviewGateway(signedIn: true)
        ..access = access
        ..answered.addAll(['approval-test', 'approval-docs'])
        ..sent[_claude] = [_said(record)];
      await tester.pumpWidget(AstationApp(gateway: gateway));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Relay reliability').last);
      await tester.tap(find.text('Relay reliability').last);
      await tester.pumpAndSettle();
      expect([
        for (final text in tester.widgetList<Text>(
          find.descendant(
            of: find.byType(AskView),
            matching: find.byType(Text),
          ),
        ))
          text.data!.replaceAll(RegExp('[\u2068\u2069]'), ''),
      ], lines);
      await close(tester, gateway);
    }

    testWidgets('an answer reads the same on every device', (tester) async {
      await shows(
        tester,
        _record(
          _two,
          AskState.answered,
          answers: const [
            (options: <int>[], words: 'Only the first'),
            (options: [0, 2], words: 'And the relay'),
          ],
        ),
        [
          'You answered',
          mergeQuestion.text,
          'Only the first',
          testsQuestion.text,
          'Android, Station, And the relay',
        ],
      );
      await shows(tester, _record(_one, AskState.denied), [
        'You didn’t answer',
        mergeQuestion.text,
        'No answer',
      ]);
      await shows(tester, _record(_two, AskState.denied, note: 'Later'), [
        'You answered',
        mergeQuestion.text,
        'Later',
        testsQuestion.text,
        'Later',
      ]);
    });

    testWidgets('also one given in the terminal', (tester) async {
      await shows(
        tester,
        _record(
          _two,
          AskState.terminal,
          answers: const [
            (options: [1], words: 'tomorrow'),
            (options: <int>[], words: ''),
          ],
        ),
        [
          'Answered in the terminal',
          mergeQuestion.text,
          '${mergeQuestion.options[1].label}, tomorrow',
          testsQuestion.text,
          'No answer',
        ],
      );
      await shows(tester, _record(_one, AskState.terminal), [
        'Answered in the terminal',
        mergeQuestion.text,
      ]);
    });

    testWidgets('and what a plan came to', (tester) async {
      const plan = Ask.plan(planText);
      await shows(tester, _record(plan, AskState.allowed), [
        'You answered',
        'Move the sign-in code',
        'Go ahead',
      ]);
      await shows(tester, _record(plan, AskState.denied, note: 'Smaller'), [
        'You answered',
        'Move the sign-in code',
        'Change it: Smaller',
      ]);
      await shows(tester, _record(plan, AskState.expired), [
        'Expired',
        'Move the sign-in code',
      ]);
    });

    testWidgets('one that waits is there only for a phone that can’t answer', (
      tester,
    ) async {
      final waits = _record(_one, AskState.pending);
      await shows(tester, waits, []);
      await shows(tester, waits, [
        'Claude asks',
        mergeQuestion.text,
      ], access: DeviceAccess.view);
    });
  });

  testWidgets('large text, long words and a narrow phone fit', (tester) async {
    final gateway = await open(
      tester,
      Ask.questions([
        AskedQuestion(
          header: 'W' * 64,
          text: '${'Donaudampfschifffahrt' * 6}\n\nשלום, מה עכשיו?',
          several: true,
          options: [
            (label: 'x' * 256, description: 'y' * 400),
            (label: 'מיזוג', description: 'שני הענפים, ואז main'),
          ],
        ),
      ]),
      phone: PreviewGateway(signedIn: true)
        ..sent[_claude] = [
          ChatMessage(
            id: 'mine',
            role: MessageRole.user,
            markdown: 'Go on',
            createdAt: DateTime(2026, 12, 30, 12),
          ),
        ],
    );
    tester.view.physicalSize = const Size(320, 640);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    await tester.pumpAndSettle();
    await tap(tester, choice('מיזוג'));
    await tap(tester, choice(other));
    await tester.enterText(words, 'W' * 300);
    await tester.pumpAndSettle();
    expect(enabled(tester, 'Send'), isTrue);
    await close(tester, gateway);
  });

  testWidgets('a screen reader hears each choice and whether it is chosen', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final gateway = await open(tester, _two);
    await tap(tester, choice('Not yet'));
    await tap(tester, choice('Android'));
    expect(
      tester.getSemantics(choice('Not yet')),
      isSemantics(
        label: 'Not yet\nLeave both open.',
        hasCheckedState: true,
        isChecked: true,
        isInMutuallyExclusiveGroup: true,
        hasTapAction: true,
        hasEnabledState: true,
        isEnabled: true,
      ),
    );
    expect(
      tester.getSemantics(choice('iPhone')),
      isSemantics(
        label: 'iPhone\nNeeds a free Mac.',
        hasCheckedState: true,
        isChecked: false,
        isInMutuallyExclusiveGroup: false,
      ),
    );
    semantics.dispose();
    await close(tester, gateway);
  });

  testWidgets('a long plan is laid out in reasonable time', (tester) async {
    final gateway = await open(
      tester,
      Ask.plan((planText * 200).substring(0, 32768)),
    );
    expect(button('Show all'), findsOneWidget);
    await close(tester, gateway);
  });

  test('a decision fits the card it is for', () async {
    final gateway = PreviewGateway(signedIn: true)..askCard = card(_one);
    final controller = WorkspaceController(gateway);
    await controller.start();
    final request = controller.snapshot!.approvals.single;
    const answer = [
      (options: [0], words: ''),
    ];
    expect(await controller.answer(request, 'allowOnce'), isNull);
    expect(await controller.answer(request, 'answer'), isNull);
    expect(
      await controller.answer(
        request,
        'answer',
        answers: const [
          (options: [5], words: ''),
        ],
      ),
      isNull,
    );
    expect(await controller.answer(request, 'deny', answers: answer), isNull);
    expect(gateway.commandCount, 0);
    expect(
      (await controller.answer(request, 'answer', answers: answer))?.status,
      'completed',
    );
    gateway
      ..askCard = card(const Ask.plan(planText), review: 'review-2')
      ..emit();
    await pumpEventQueue();
    final plan = controller.snapshot!.approvals.single;
    expect(await controller.answer(plan, 'answer', answers: answer), isNull);
    expect((await controller.answer(plan, 'allowOnce'))?.status, 'completed');
    controller.dispose();
    await gateway.dispose();
  });

  testWidgets('an answer crosses to the native side by its numbers', (
    tester,
  ) async {
    const channel = MethodChannel('build.agora.astation/mobile.v1');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.arguments);
      return {'requestId': 'r', 'status': 'completed'};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final gateway = NativeGateway();
    await gateway.answerApproval(
      'q',
      card(_two),
      'answer',
      answers: const [
        (options: [1], words: ''),
        (options: [0, 2], words: 'And the relay'),
      ],
    );
    expect((calls.single as Map)['answers'], [
      {
        'options': [1],
      },
      {
        'options': [0, 2],
        'text': 'And the relay',
      },
    ]);
    expect((calls.single as Map)['decision'], 'answer');
    await gateway.answerApproval('q', card(_one), 'deny');
    expect((calls.last as Map).containsKey('answers'), isFalse);
  });
}

AskRecord _record(
  Ask ask,
  AskState state, {
  List<AskAnswer> answers = const [],
  String? note,
}) => AskRecord(
  id: 'asked-1',
  ask: ask,
  state: state,
  answers: answers,
  note: note,
);
