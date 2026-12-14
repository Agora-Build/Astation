import 'package:astation_mobile/src/note.dart';
import 'package:astation_mobile/src/reveal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ValueNotifier<double> added;

  Future<void> pumpPage(WidgetTester tester, {double above = 480}) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    added = ValueNotifier(0);
    addTearDown(added.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RevealNewContent(
            child: ValueListenableBuilder<double>(
              valueListenable: added,
              builder: (context, height, _) => ListView(
                children: [
                  SizedBox(height: above),
                  TextButton(
                    onPressed: () => added.value += 200,
                    child: const Text('Add'),
                  ),
                  TextButton(
                    onPressed: () => Future<void>.delayed(
                      const Duration(seconds: 1),
                      () => added.value += 200,
                    ),
                    child: const Text('Add later'),
                  ),
                  const SizedBox(height: 200),
                  if (height > 0)
                    SizedBox(key: const ValueKey('added'), height: height),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // A reveal waits out a burst of new content before it glides.
  Future<void> settle(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
  }

  double offset(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable)).position.pixels;

  testWidgets('a tap that adds content below the fold scrolls it into view', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.tap(find.text('Add'));
    await settle(tester);
    expect(offset(tester), greaterThan(0));
    expect(
      tester.getRect(find.byKey(const ValueKey('added'))).bottom,
      lessThanOrEqualTo(600),
    );
    expect(tester.getRect(find.text('Add')).top, greaterThanOrEqualTo(0));
  });

  testWidgets('content added without a tap leaves the page where it is', (
    tester,
  ) async {
    await pumpPage(tester);
    added.value = 200;
    await settle(tester);
    expect(offset(tester), 0);
  });

  testWidgets('content added long after the tap leaves the page alone', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.tap(find.text('Add'));
    await settle(tester);
    final after = offset(tester);
    await tester.pump(const Duration(seconds: 5));
    added.value += 400;
    await settle(tester);
    expect(offset(tester), after);
  });

  testWidgets('content never glides from under a finger', (tester) async {
    await pumpPage(tester);
    await tester.tap(find.text('Add later'));
    await tester.pump();
    final finger = await tester.startGesture(const Offset(200, 100));
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    expect(offset(tester), 0);
    await finger.up();
    await tester.pumpAndSettle();
  });

  testWidgets('the tapped spot never scrolls off the top', (tester) async {
    await pumpPage(tester, above: 60);
    added.value = 2000;
    await settle(tester);
    await tester.tap(find.text('Add'));
    await settle(tester);
    expect(offset(tester), greaterThan(0));
    expect(tester.getRect(find.text('Add')).top, greaterThanOrEqualTo(0));
  });

  testWidgets('a note without a title clears the camera', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 62);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SafeArea(
            child: Builder(
              builder: (context) => TextButton(
                onPressed: () => showNote(context, 'Copied'),
                child: const Text('Copy'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Copy'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.getRect(find.byKey(const ValueKey('note'))).top, 70);
    await tester.pump(const Duration(seconds: 3));
  });
}
