import 'dart:async';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

class _Gateway extends PreviewGateway {
  _Gateway() : super(signedIn: true);
  final asked = <(AiAction, String, String)>[];
  var answer = Completer<String>();

  @override
  Future<String> askAi(
    String context,
    AiAction action,
    String message, {
    required String language,
  }) {
    asked.add((action, message, language));
    return answer.future;
  }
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
    expect(gateway.asked, [(AiAction.reply, message.markdown, 'en-US')]);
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
      final (action, _, language) = gateway.asked.single;
      expect((action, language), (AiAction.explain, 'zh-CN'));
      gateway.answer.complete('The page is ready.');
      await tester.pumpAndSettle();
      expect(find.text('The page is ready.'), findsOneWidget);
      expect(find.text('Reading the message…'), findsNothing);
      expect(written(tester), 'My own words');
      await close(tester, gateway);
    },
  );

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
    await tester.tap(find.text('Copy').last);
    await tester.pump();
    expect(copied, [reply.markdown]);
    expect(find.text('Copied'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Copied'), findsNothing);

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
