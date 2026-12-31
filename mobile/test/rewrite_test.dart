import 'dart:async';
import 'dart:io';

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/earlier.dart';
import 'package:astation_mobile/src/gateway.dart';
import 'package:astation_mobile/src/rewrite.dart';
import 'package:flutter/cupertino.dart' show CupertinoSwitch;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

class _Station extends PreviewGateway {
  _Station() : super(signedIn: true);
  final asked = <AiAsk>[];
  var answer = Completer<String>();

  @override
  Future<String> askAi(String context, AiAsk ask) {
    asked.add(ask);
    return answer.future;
  }
}

void main() {
  final composer = find.byKey(const ValueKey('message-composer'));
  final back = find.byTooltip('Go back one step');
  final forward = find.byTooltip('Go forward one step');
  final polish = find.text('Polish');

  String written(WidgetTester tester) =>
      tester.widget<TextField>(composer).controller!.text;
  bool enabled(WidgetTester tester, Finder button) =>
      tester
          .widget<IconButton>(
            find.ancestor(of: button, matching: find.byType(IconButton)).first,
          )
          .onPressed !=
      null;

  Future<void> flip(WidgetTester tester, String name) async {
    await tester.tap(find.byTooltip('Chat details'));
    await tester.pumpAndSettle();
    final row = find.widgetWithText(ListTile, name).last;
    await tester.ensureVisible(row);
    await tester.tap(
      find.descendant(of: row, matching: find.byType(CupertinoSwitch)),
    );
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
  }

  Future<_Station> open(WidgetTester tester, {bool translate = true}) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gateway = _Station();
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();
    if (translate) await flip(tester, 'Translate');
    return gateway;
  }

  Future<void> close(WidgetTester tester, _Station gateway) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(composer, text);
    await tester.pump();
  }

  Future<void> answer(
    WidgetTester tester,
    _Station gateway,
    String text,
  ) async {
    gateway.answer.complete(text);
    gateway.answer = Completer();
    await tester.pumpAndSettle();
  }

  // While it listens a clock ticks, so nothing settles.
  Future<void> pump(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  test('one goes back five steps, and the first is one’s own words', () {
    final steps = TextSteps('own');
    expect(steps.canGoBack('own'), isFalse);
    expect(steps.canGoForward('own'), isFalse);
    for (var i = 1; i <= 7; i++) {
      steps.keep('$i');
    }
    var text = '7';
    final seen = [for (; steps.canGoBack(text);) text = steps.back(text)];
    expect(seen, ['6', '5', '4', '3', 'own']);
    expect(steps.canGoForward(text), isTrue);
    text = steps.forward(text);
    expect(text, '3');

    // What is changed by hand is a step too, and nothing is ahead of it.
    expect(steps.canGoForward('3, changed'), isFalse);
    expect(steps.back('3, changed'), '3');
    expect(steps.forward('3'), '3, changed');
    expect(steps.canGoForward('3, changed'), isFalse);

    // The keyboard's own undo went back already.
    expect(steps.canGoForward('3'), isTrue);
    expect(steps.back('3'), 'own');
    // Several undos in a row, too.
    steps
      ..keep('3')
      ..keep('4');
    expect(steps.canGoBack('own'), isFalse);
    expect(steps.forward('own'), '3');
    expect(steps.forward('3'), '4');
  });

  testWidgets('only what is switched on stands above the box', (tester) async {
    final gateway = await open(tester, translate: false);
    await type(tester, 'Um, look at the log.');
    expect(polish, findsOneWidget);
    expect(find.text('Translate'), findsNothing);
    expect(back, findsOneWidget);

    await flip(tester, 'Polish');
    expect(polish, findsNothing);
    expect(back, findsNothing);
    expect(forward, findsNothing);
    expect(written(tester), 'Um, look at the log.');

    await flip(tester, 'Translate');
    expect(polish, findsNothing);
    expect(find.text('Translate'), findsOneWidget);
    expect(back, findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('Translate asks for the language once and goes back', (
    tester,
  ) async {
    final gateway = await open(tester);
    expect(polish, findsNothing);
    await type(tester, '/compact');
    expect(polish, findsNothing, reason: 'a command stays as it is');
    await type(tester, '!ls');
    expect(polish, findsNothing);
    await type(tester, '嗯，看一下 log。');
    expect(polish, findsOneWidget);
    expect(enabled(tester, back), isFalse);
    expect(enabled(tester, forward), isFalse);

    await tester.tap(find.text('Translate'));
    await tester.pumpAndSettle();
    expect(find.text('Hold the button later to change it.'), findsOneWidget);
    expect(gateway.asked, isEmpty);
    await tester.tap(find.text('English'));
    await pump(tester);
    expect(find.text('Translating…'), findsOneWidget);
    expect(gateway.asked.single.toJson(), {
      'action': 'translate',
      'message': '嗯，看一下 log。',
      'language': 'en',
    });
    await answer(tester, gateway, ' Um, look at the log. ');
    expect(written(tester), 'Um, look at the log.');
    expect(find.text('To English'), findsOneWidget);

    await tester.tap(polish);
    await tester.pump();
    expect(find.text('Polishing…'), findsOneWidget);
    expect(enabled(tester, back), isFalse);
    expect(gateway.asked.last.toJson(), {
      'action': 'polish',
      'message': 'Um, look at the log.',
      'language': 'en-US',
    });
    await answer(tester, gateway, 'Look at the log.');
    expect(written(tester), 'Look at the log.');

    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(written(tester), 'Um, look at the log.');
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(written(tester), '嗯，看一下 log。');
    expect(enabled(tester, back), isFalse);
    await tester.tap(forward);
    await tester.pumpAndSettle();
    expect(written(tester), 'Um, look at the log.');
    expect(gateway.asked, hasLength(2));

    // Held, it asks for another language, and translates into it.
    await tester.longPress(find.text('To English'));
    await tester.pumpAndSettle();
    expect(find.text('For all chats on this phone.'), findsOneWidget);
    expect(find.byIcon(Icons.check), findsOneWidget);
    await tester.tap(find.text('日本語'));
    await pump(tester);
    expect(gateway.asked.last.toJson()['language'], 'ja');
    await answer(tester, gateway, 'ログを見てください。');
    expect(find.text('To 日本語'), findsOneWidget);
    await close(tester, gateway);
  });

  testWidgets('the steps are over with the message', (tester) async {
    final gateway = await open(tester);
    await type(tester, 'Um, check the log.');
    await tester.tap(polish);
    await tester.pump();
    await answer(tester, gateway, 'Check the log.');
    expect(enabled(tester, back), isTrue);
    await tester.tap(find.byKey(const ValueKey('send-message')));
    await tester.pumpAndSettle();
    expect(polish, findsNothing);
    await type(tester, 'Check the log.');
    expect(enabled(tester, back), isFalse);

    await tester.tap(polish);
    await tester.pump();
    await answer(tester, gateway, 'Check it.');
    await type(tester, '');
    await type(tester, 'Check it.');
    expect(enabled(tester, back), isFalse);
    await close(tester, gateway);
  });

  testWidgets('what was changed meanwhile stays, and it says why not', (
    tester,
  ) async {
    final gateway = await open(tester);
    await type(tester, 'Um, check the log.');
    await tester.tap(polish);
    await tester.pump();
    await type(tester, 'Um, check the log today.');
    final late = gateway.answer;
    gateway.answer = Completer();
    await tester.tap(polish);
    await tester.pump();
    late.complete('Check the log.');
    await pump(tester);
    expect(written(tester), 'Um, check the log today.');
    expect(find.text('Polishing…'), findsOneWidget);
    gateway.answer.completeError(const GatewayFailure('ai_not_set_up', ''));
    await pump(tester);
    expect(find.text('AI isn’t set up on your Station yet.'), findsOneWidget);
    expect(written(tester), 'Um, check the log today.');
    expect(enabled(tester, back), isFalse);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    gateway.answer = Completer();
    await tester.tap(polish);
    await tester.pump();
    gateway.answer.complete('Um, check the log today.');
    await pump(tester);
    expect(find.text('There was nothing to polish.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // One that comes when everything is closed.
    gateway.answer = Completer();
    await tester.tap(polish);
    await tester.pump();
    await close(tester, gateway);
    gateway.answer.complete('Check the log today.');
    await tester.idle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('words spoken meanwhile stay', (tester) async {
    final gateway = await open(tester);
    await type(tester, 'Um, check the log.');
    await tester.tap(polish);
    await tester.pump();
    await tester.tap(find.byTooltip('Voice input'));
    await pump(tester);
    expect(polish, findsNothing);
    gateway.answer.complete('Check the log.');
    await pump(tester);
    expect(written(tester), 'Um, check the log.');
    final recording = gateway.speech.recording!..say('Then tell me.');
    await pump(tester);
    await tester.tap(find.byTooltip('Done'));
    recording.end();
    await tester.pumpAndSettle();
    expect(written(tester), 'Um, check the log. Then tell me.');
    expect(polish, findsOneWidget);
    await close(tester, gateway);
  });

  test('the language and the switches are kept until signing out', () async {
    final folder = await Directory.systemTemp.createTemp('languages');
    addTearDown(() => folder.delete(recursive: true));
    Future<Earlier> earlier(String owner) async {
      final kept = Earlier(() async => folder.path)..open(owner);
      await kept.mayTalkAbout('');
      return kept;
    }

    final kept = await earlier('a');
    expect(kept.translateTo, isNull);
    List<bool> shown(Earlier kept) => [
      kept.shows(AiAction.polish),
      kept.shows(AiAction.translate),
    ];
    expect(shown(kept), [true, false]);
    kept
      ..translateTo = 'ja'
      ..show(AiAction.polish, false);
    await kept.mayTalkAbout('');
    expect((await earlier('a')).translateTo, 'ja');
    expect(shown(await earlier('a')), [false, false]);
    kept.show(AiAction.translate, true);
    await kept.mayTalkAbout('');
    expect(shown(await earlier('a')), [false, true]);
    // Switched before the saved ones are read.
    final early = Earlier(() async => folder.path)
      ..open('a')
      ..show(AiAction.translate, false);
    await early.mayTalkAbout('');
    expect(shown(early), [false, false]);
    expect(shown(await earlier('a')), [false, false]);
    await kept.clear();
    expect(kept.translateTo, isNull);
    expect(shown(kept), [true, false]);
    expect((await earlier('a')).translateTo, isNull);
    expect(shown(await earlier('a')), [true, false]);
  });

  for (final (size, scale) in [
    (const Size(320, 568), 1.0),
    (const Size(360, 740), 2.0),
    (const Size(667, 375), 1.0),
  ]) {
    testWidgets(
      'it fits ${size.width.round()}×${size.height.round()}, text ×$scale',
      (tester) async {
        final gateway = await open(tester);
        tester.view.physicalSize = size;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        await type(tester, 'Um, check the log.');
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('Translate'));
        await tester.pumpAndSettle();
        await tester.longPress(find.text('Translate'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Bahasa Indonesia'));
        await tester.tap(find.text('Bahasa Indonesia'));
        await pump(tester);
        await answer(tester, gateway, 'Periksa log.');
        expect(tester.getRect(forward).right, lessThanOrEqualTo(size.width));
        await tester.tap(back);
        await tester.pumpAndSettle();
        expect(written(tester), 'Um, check the log.');
        await close(tester, gateway);
      },
    );
  }
}
