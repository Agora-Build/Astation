import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

class _Gateway extends PreviewGateway {
  _Gateway() : super(signedIn: true);
  final asked = <AiAsk>[];
  final shared = <String>[];
  var answer = Completer<String>();

  @override
  Future<String> askAi(String context, AiAsk ask) {
    asked.add(ask);
    return answer.future;
  }

  @override
  Future<void> share(String text) async => shared.add(text);
}

void main() {
  final composer = find.byKey(const ValueKey('message-composer'));
  String written(WidgetTester tester) =>
      tester.widget<TextField>(composer).controller!.text;

  Future<_Gateway> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = _Gateway();
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    return gateway;
  }

  Future<void> close(WidgetTester tester, _Gateway gateway) async {
    // A note stays for a few seconds.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  Future<void> tap(WidgetTester tester) async {
    await tester.tap(find.text('Reply with AI').last);
    await tester.pump();
  }

  testWidgets('Reply with AI writes into the empty message box, unsent', (
    tester,
  ) async {
    final gateway = await open(tester);
    final message = tester
        .widgetList<MessageView>(find.byType(MessageView))
        .lastWhere((view) => view.onReplyWithAi != null)
        .message;
    await tap(tester);
    final said = gateway
        .state()
        .conversations
        .expand((chat) => chat.messages)
        .takeWhile((earlier) => earlier.id != message.id);
    expect(gateway.asked.single.toJson(), {
      'action': 'reply',
      'message': message.markdown,
      'language': 'en-US',
      'before': [
        for (final earlier in said)
          {
            'from': earlier.role == MessageRole.user ? 'person' : 'agent',
            'text': earlier.markdown,
          },
      ],
    });
    expect(find.text('Writing a reply…'), findsOneWidget);
    gateway.answer.complete('Yes, please open it.');
    await tester.pumpAndSettle();
    expect(written(tester), 'Yes, please open it.');
    expect(find.text('Writing a reply…'), findsNothing);
    expect(gateway.commandCount, 0);

    // The box isn't empty any more, so nothing is asked.
    await tap(tester);
    expect(
      find.text('Empty the message box to use Reply with AI.'),
      findsOneWidget,
    );
    expect(gateway.asked, hasLength(1));
    expect(written(tester), 'Yes, please open it.');
    await close(tester, gateway);
  });

  testWidgets('what the owner writes meanwhile stays', (tester) async {
    final gateway = await open(tester);
    await tap(tester);
    await tester.enterText(composer, 'My own words');
    gateway.answer.complete('Yes, please open it.');
    await tester.pump();
    await tester.pump();
    expect(written(tester), 'My own words');
    expect(
      find.text('You started writing, so the AI’s reply wasn’t used.'),
      findsOneWidget,
    );
    await close(tester, gateway);
  });

  testWidgets('a reason shows when there is no reply, and it can be retried', (
    tester,
  ) async {
    final gateway = await open(tester);
    for (final (code, text) in [
      ('ai_not_set_up', 'AI isn’t set up on your Station yet.'),
      ('unavailable', 'The AI didn’t answer. Try again.'),
    ]) {
      gateway.answer = Completer();
      await tap(tester);
      gateway.answer.completeError(GatewayFailure(code, ''));
      await tester.pump();
      await tester.pump();
      expect(find.text(text), findsOneWidget);
      expect(written(tester), isEmpty);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    }
    await close(tester, gateway);
  });

  testWidgets(
    'Explain with AI opens the explanation, in the phone\'s language',
    (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('zh', 'CN');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final gateway = await open(tester);
      await tester.enterText(composer, 'My own words');
      await tester.tap(find.text('Explain with AI').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Reading the message…'), findsOneWidget);
      expect(gateway.asked.single.action, AiAction.explain);
      expect(gateway.asked.single.language, 'zh-CN');
      gateway.answer.complete('The page is ready.');
      await tester.pumpAndSettle();
      expect(find.text('The page is ready.'), findsOneWidget);
      expect(find.text('Reading the message…'), findsNothing);
      expect(written(tester), 'My own words');
      await close(tester, gateway);
    },
  );

  testWidgets(
    'further questions carry the explanation and what was asked before',
    (tester) async {
      final gateway = await open(tester);
      final box = find.byKey(const ValueKey('explain-question'));
      Future<void> answer(String text) async {
        gateway.answer.complete(text);
        await tester.pumpAndSettle();
        gateway.answer = Completer();
      }

      Future<void> ask(String question) async {
        await tester.enterText(box, question);
        await tester.pump();
        await tester.tap(find.byTooltip('Ask'));
        await tester.pump();
      }

      await tester.tap(find.text('Explain with AI').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.text('Only you see this. The agent doesn’t.'),
        findsOneWidget,
      );
      expect(gateway.asked.last.asked, isEmpty);
      expect(gateway.asked.last.question, isNull);
      expect(gateway.asked.last.before, isNotEmpty);
      await answer('The page is ready.');
      expect(find.text('Write my reply'), findsNothing);

      await ask('Do I have to do anything?');
      expect(tester.widget<TextField>(box).controller!.text, isEmpty);
      const explained = (
        question: 'Explain this message.',
        answer: 'The page is ready.',
      );
      expect(gateway.asked.last.asked, [explained]);
      expect(gateway.asked.last.question, 'Do I have to do anything?');
      await answer('No, nothing.');
      expect(find.text('Explain this message.'), findsNothing);

      // One that got no answer goes back in the box, and out of the next ask.
      await ask('这个会自动运行吗？');
      gateway.answer.completeError(const GatewayFailure('unavailable', ''));
      await tester.pumpAndSettle();
      gateway.answer = Completer();
      expect(find.text('The AI didn’t answer. Try again.'), findsOneWidget);
      expect(tester.widget<TextField>(box).controller!.text, '这个会自动运行吗？');
      await ask('这个会自动运行吗？');
      expect(find.text('The AI didn’t answer. Try again.'), findsNothing);
      const first = (
        question: 'Do I have to do anything?',
        answer: 'No, nothing.',
      );
      expect(gateway.asked.last.asked, [explained, first]);
      await answer('会。');

      await tester.tap(find.text('Write my reply'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(box, findsNothing);
      expect(gateway.asked.last.action, AiAction.reply);
      expect(gateway.asked.last.asked, [
        first,
        (question: '这个会自动运行吗？', answer: '会。'),
      ]);
      await answer('Good, thank you.');
      expect(written(tester), 'Good, thank you.');
      expect(gateway.commandCount, 0);
      await close(tester, gateway);
    },
  );

  testWidgets('Write my reply keeps what is in the message box', (
    tester,
  ) async {
    final gateway = await open(tester);
    await tester.enterText(composer, 'My own words');
    await tester.tap(find.text('Explain with AI').last);
    await tester.pump();
    gateway.answer.complete('The page is ready.');
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('explain-question')),
      'And now?',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Ask'));
    await tester.pumpAndSettle();
    final asks = gateway.asked.length;
    await tester.tap(find.text('Write my reply'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.text('Empty the message box to use Reply with AI.'),
      findsOneWidget,
    );
    expect(gateway.asked, hasLength(asks));
    expect(written(tester), 'My own words');
    await close(tester, gateway);
  });

  testWidgets('the keyboard leaves the question box in sight', (tester) async {
    final gateway = await open(tester);
    tester.view.physicalSize = const Size(390, 800);
    await tester.tap(find.text('Explain with AI').last);
    await tester.pump();
    gateway.answer.complete('The page is ready. ' * 80);
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 330);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    final box = tester.getRect(find.byKey(const ValueKey('explain-question')));
    expect(box.bottom, lessThan(800 - 330));
    expect(find.text('Explain with AI').hitTestable(), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('only the few messages before go along, as far as they fit', (
    tester,
  ) async {
    final gateway = await open(tester);
    final controller = WorkspaceController(gateway);
    await controller.start();
    final chat = gateway.state().conversations.first;
    ChatMessage message(int id, MessageRole role, String text) => ChatMessage(
      id: '$id',
      role: role,
      markdown: text,
      createdAt: DateTime(2026),
    );
    gateway.older = [
      for (var id = 0; id < 7; id++)
        message(
          id,
          id.isEven ? MessageRole.user : MessageRole.assistant,
          '$id',
        ),
      message(7, MessageRole.assistant, ' '),
      message(8, MessageRole.system, 'A note'),
    ];
    gateway.answer.complete('Yes.');
    await controller.refresh();
    final last = message(9, MessageRole.assistant, 'Shall I?');
    gateway.older.add(last);
    await controller.refresh();
    await controller.explain(chat.target, last);
    expect(gateway.asked.last.before, [
      for (var id = 2; id < 7; id++) (agent: id.isOdd, text: '$id'),
    ]);

    gateway.older[4] = message(4, MessageRole.user, '长' * 30000);
    await controller.refresh();
    await controller.explain(chat.target, last);
    expect(gateway.asked.last.before, [
      (agent: true, text: '5'),
      (agent: false, text: '6'),
    ]);
    controller.dispose();
    await close(tester, gateway);
  });

  testWidgets('Copy copies the reply; holding any message offers all of it', (
    tester,
  ) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final gateway = await open(tester);
    final views = tester.widgetList<MessageView>(find.byType(MessageView));
    final reply = views.lastWhere((view) => view.onReplyWithAi != null).message;
    await tester.tap(find.byTooltip('Copy').last);
    await tester.pump();
    expect(copied, [reply.markdown]);
    expect(find.byTooltip('Copied'), findsOneWidget);
    await tester.tap(find.byTooltip('Share').last);
    expect(gateway.shared, [reply.markdown]);
    await tester.pump(const Duration(seconds: 2));
    expect(find.byTooltip('Copied'), findsNothing);

    final first = views.first.message;
    final words = find
        .descendant(
          of: find.byWidget(views.first),
          matching: find.byType(RichText),
        )
        .first;
    await tester.longPressAt(tester.getTopLeft(words) + const Offset(12, 8));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy message'));
    await tester.pumpAndSettle();
    expect(copied.last, first.markdown);
    expect(find.text('Copy message'), findsNothing);
    await close(tester, gateway);
  });
}
