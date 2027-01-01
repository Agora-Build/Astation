import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/chat_place.dart';
import 'package:astation_mobile/src/controller.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

ChatMessage said(int n) => ChatMessage(
  id: 'said-$n',
  role: n % 7 == 0 ? MessageRole.user : MessageRole.assistant,
  markdown: 'Message $n${'\n\nmore words here' * (n % 4)}',
  createdAt: DateTime.utc(2026, 12, 13),
);

List<ChatMessage> said60() => [for (var n = 0; n < 60; n++) said(n)];

void main() {
  final chat = find.byKey(const ValueKey(ChatTab.chat));
  final button = find.byType(NewMessagesButton);

  Future<PreviewGateway> open(
    WidgetTester tester, [
    void Function(PreviewGateway)? setUp,
  ]) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gateway = PreviewGateway(signedIn: true)
      ..onlySent = true
      ..sent[PreviewGateway.codex] = said60();
    setUp?.call(gateway);
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    return gateway;
  }

  Finder message(int n) => find.textContaining(RegExp('^Message $n(\\D|\$)'));

  /// Up until message [n] is in the middle.
  Future<void> up(WidgetTester tester, int n) async {
    for (
      var i = 0;
      i < 90 &&
          (message(n).evaluate().isEmpty ||
              tester.getTopLeft(message(n)).dy < 250);
      i++
    ) {
      await tester.drag(chat, const Offset(0, 160));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<void> now(
    WidgetTester tester,
    PreviewGateway gateway,
    List<ChatMessage> Function(List<ChatMessage> before) change,
  ) async {
    gateway.sent[PreviewGateway.codex] = change(
      gateway.sent[PreviewGateway.codex]!,
    );
    gateway.emit();
    await tester.pump();
    await tester.pumpAndSettle();
  }

  Future<void> end(WidgetTester tester, PreviewGateway gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  testWidgets('a new message leaves the page where it is, and one tap goes to '
      'it', (tester) async {
    final gateway = await open(tester);
    await now(tester, gateway, (all) => [...all, said(60)]);
    expect(message(60).hitTestable(), findsOneWidget);
    expect(button, findsNothing, reason: 'one is at the newest message');

    await up(tester, 40);
    expect(button, findsNothing, reason: 'nothing is new');
    final place = tester.getTopLeft(message(40));
    await now(tester, gateway, (all) => [...all, said(61)]);
    expect(tester.getTopLeft(message(40)), place);
    expect(find.text('1 new message'), findsOneWidget);

    // A step without words isn't a message to read.
    await now(
      tester,
      gateway,
      (all) => [
        ...all,
        ChatMessage(
          id: 'step',
          role: MessageRole.assistant,
          markdown: '',
          createdAt: DateTime.utc(2026, 12, 13),
          tools: const [ToolActivity(title: 'Bash', detail: 'ls')],
        ),
      ],
    );
    expect(find.text('1 new message'), findsOneWidget);
    await now(tester, gateway, (all) => [...all, said(62), said(63)]);
    expect(find.text('3 new messages'), findsOneWidget);
    expect(tester.getTopLeft(message(40)), place);

    // Two taps do the same as one.
    final spot = tester.getCenter(button);
    await tester.tapAt(spot);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(spot);
    await tester.pumpAndSettle();
    expect(message(63).hitTestable(), findsOneWidget);
    expect(button, findsNothing);
    await now(tester, gateway, (all) => [...all, said(64)]);
    expect(message(64).hitTestable(), findsOneWidget, reason: 'it follows');
    expect(button, findsNothing);
    await end(tester, gateway);
  });

  testWidgets('scrolling down to the newest message does it too', (
    tester,
  ) async {
    final gateway = await open(tester);
    await up(tester, 52);
    await now(tester, gateway, (all) => [...all, said(60)]);
    expect(button, findsOneWidget);
    for (var i = 0; i < 20; i++) {
      await tester.drag(chat, const Offset(0, -300));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(message(60).hitTestable(), findsOneWidget);
    expect(button, findsNothing);
    await end(tester, gateway);
  });

  testWidgets('the oldest messages stay while one reads them', (tester) async {
    final gateway = await open(tester);
    await up(tester, 1);
    final place = tester.getTopLeft(message(1));
    // The phone keeps 500: with each new one the oldest goes.
    for (var n = 60; n < 66; n++) {
      await now(tester, gateway, (all) => [...all.skip(1), said(n)]);
    }
    expect(tester.getTopLeft(message(1)), place);
    expect(find.text('6 new messages'), findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(message(65).hitTestable(), findsOneWidget);
    await end(tester, gateway);
  });

  for (final (name, left, news) in [
    ('that join on', 12, '1 new message'),
    ('that don’t join on', 0, 'New messages'),
  ]) {
    testWidgets('only the newest messages after a reconnect, $name', (
      tester,
    ) async {
      final gateway = await open(tester);
      await up(tester, 20);
      final place = tester.getTopLeft(message(20));
      await now(
        tester,
        gateway,
        (all) => [...all.skip(all.length - left), said(60)],
      );
      expect(tester.getTopLeft(message(20)), place);
      expect(find.text(news), findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(message(60).hitTestable(), findsOneWidget);
      expect(button, findsNothing);
      await end(tester, gateway);
    });
  }

  testWidgets('nothing goes while the chat loads anew', (tester) async {
    final gateway = await open(tester);
    await up(tester, 53);
    final place = tester.getTopLeft(message(53));
    for (final some in [1, 2]) {
      gateway.codexLoading = true;
      await now(tester, gateway, (_) => said60().skip(50).take(some).toList());
      expect(tester.getTopLeft(message(53)), place);
      expect(button, findsNothing);
    }
    gateway.codexLoading = false;
    await now(tester, gateway, (_) => [...said60().skip(50), said(60)]);
    expect(tester.getTopLeft(message(53)), place);
    expect(find.text('1 new message'), findsOneWidget);
    await end(tester, gateway);
  });

  test('a new card counts also in a chat with only cards', () {
    final place = ChatPlace()
      ..follow(const [], ['first'])
      ..stands(0)
      ..stands(900);
    expect(place.news, null);
    place.follow(const [], ['first', 'second']);
    expect(place.news, '1 new message');
  });

  testWidgets('a chat opens again at its newest message', (tester) async {
    final gateway = await open(tester, (g) => g.canSendTask = true);
    await up(tester, 40);
    await now(tester, gateway, (all) => [...all, said(60)]);
    expect(button, findsOneWidget);
    await tester.tap(find.byKey(const ValueKey(('mode', 'Tasks'))));
    await tester.pumpAndSettle();
    expect(button, findsNothing);
    await tester.tap(find.byKey(const ValueKey(('mode', 'Chat'))));
    await tester.pumpAndSettle();
    expect(message(60).hitTestable(), findsOneWidget);
    expect(button, findsNothing);
    await end(tester, gateway);
  });

  testWidgets('one’s own message comes into sight', (tester) async {
    final gateway = await open(tester);
    await up(tester, 40);
    await now(tester, gateway, (all) => [...all, said(60)]);
    await tester.enterText(
      find.byKey(const ValueKey('message-composer')),
      'Go on',
    );
    await tester.pumpAndSettle();
    expect(button, findsOneWidget, reason: 'typing moves nothing');
    await tester.tap(find.byKey(const ValueKey('send-message')));
    await tester.pumpAndSettle();
    expect(message(60).hitTestable(), findsOneWidget);
    expect(button, findsNothing);
    await end(tester, gateway);
  });
}
