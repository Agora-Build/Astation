import 'dart:ui' as ui;

import 'package:astation_mobile/src/app.dart';
import 'package:astation_mobile/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/preview_gateway.dart';

void main() {
  // Renders with the bundled Plex fonts, since the test font has other
  // metrics, and checks where the letters' ink sits.
  testWidgets('switch labels and the composer hint sit centered', (
    tester,
  ) async {
    await tester.runAsync(() async {
      for (final family in ['PlexSans', 'PlexSerif']) {
        final loader = FontLoader(family)
          ..addFont(rootBundle.load('assets/fonts/$family.ttf'));
        await loader.load();
      }
    });
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gateway = PreviewGateway(signedIn: true)
      ..taskRoutes = const [TaskRoute(id: 'p', revision: 1, label: 'P')]
      ..tasks = const [AgentTask(id: 'q', state: 'queued', prompt: 'x')];
    await tester.pumpWidget(AstationApp(gateway: gateway));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Astation mobile').last);
    await tester.tap(find.text('Astation mobile').last);
    await tester.pumpAndSettle();

    final image = await tester.runAsync(
      () => captureImage(tester.element(find.byType(MaterialApp))),
    );
    final bytes = (await tester.runAsync(
      () => image!.toByteData(format: ui.ImageByteFormat.rawRgba),
    ))!;
    final width = image!.width;
    double lum(int x, int y) {
      final i = (y * width + x) * 4;
      return (.2126 * bytes.getUint8(i) +
              .7152 * bytes.getUint8(i + 1) +
              .0722 * bytes.getUint8(i + 2)) /
          255;
    }

    // Rows with dark ink inside [rect], in physical pixels.
    (double, double)? ink(Rect rect, {double below = .6}) {
      int? top, bottom;
      for (var y = (rect.top * 3).round(); y < (rect.bottom * 3).round(); y++) {
        for (
          var x = (rect.left * 3).round();
          x < (rect.right * 3).round();
          x++
        ) {
          if (lum(x, y) < below) {
            top ??= y;
            bottom = y;
            break;
          }
        }
      }
      return top == null ? null : (top / 3, (bottom! + 1) / 3);
    }

    // Within 1.5 px: a letter's ink from cap top to baseline is centered.
    void expectCentered(String name, Rect box, Rect probe) {
      final span = ink(probe);
      expect(span, isNotNull, reason: '$name has no ink');
      final mid = (span!.$1 + span.$2) / 2;
      expect((mid - box.center.dy).abs(), lessThan(1.5), reason: name);
    }

    final pill = tester.getRect(find.byKey(const ValueKey('composer-mode')));
    final chatLabel = tester.getRect(find.text('Chat'));
    expectCentered(
      'switch Chat',
      pill,
      Rect.fromLTRB(
        chatLabel.left,
        pill.top + 4,
        chatLabel.right,
        pill.bottom - 4,
      ),
    );
    final tasksLabel = tester.getRect(find.text('Tasks'));
    expectCentered(
      'switch Tasks',
      pill,
      Rect.fromLTRB(
        tasksLabel.left,
        pill.top + 4,
        tasksLabel.right,
        pill.bottom - 4,
      ),
    );
    final send = tester.getRect(find.byKey(const ValueKey('send-message')));
    final field = tester.getRect(
      find.byKey(const ValueKey('message-composer')),
    );
    // "M" only: no descender, so its ink runs cap top to baseline.
    expectCentered(
      'composer hint',
      Rect.fromLTRB(field.left, send.top, field.right, send.bottom),
      Rect.fromLTRB(field.left, send.top - 6, field.left + 13, send.bottom + 6),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await gateway.dispose();
  });
}
