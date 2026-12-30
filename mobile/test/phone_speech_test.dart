import 'dart:async';
import 'dart:io';

import 'package:astation_mobile/src/phone_speech.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory folder;
  late HttpServer server;
  late void Function(HttpRequest request) answer;
  final asked = <String?>[], awake = <bool>[];
  final model = List.generate(200000, (index) => index % 251);

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('speech');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    asked.clear();
    awake.clear();
    server.listen((request) {
      asked.add(request.headers.value('range'));
      answer(request);
    });
  });
  tearDown(() async {
    await server.close(force: true);
    await folder.delete(recursive: true);
  });

  PhoneSpeech speech() => PhoneSpeech(
    folder: () async => folder.path,
    keepAwake: (_, on) async => awake.add(on),
    files: [
      (
        name: 'model',
        url: 'http://127.0.0.1:${server.port}/model',
        size: model.length,
        sha256: '${sha256.convert(model)}',
      ),
    ],
  );

  void send(HttpRequest request, List<int> bytes, {int status = 200}) {
    request.response
      ..statusCode = status
      ..add(bytes)
      ..close();
  }

  test('the model has its name once it is whole and right', () async {
    answer = (request) => send(request, model);
    expect(await speech().hasModel(), isFalse);
    expect(await speech().getModel().last, model.length);
    expect(await speech().hasModel(), isTrue);
    expect(awake, [true, false]);
  });

  test('a stopped download goes on where it was', () async {
    answer = (request) => send(request, model.sublist(0, 150000));
    await expectLater(speech().getModel().drain<void>(), throwsA(anything));
    expect(await speech().hasModel(), isFalse);
    answer = (request) => send(request, model.sublist(150000), status: 206);
    await speech().getModel().drain<void>();
    expect(asked, [null, 'bytes=150000-']);
    expect(await File('${folder.path}/model').readAsBytes(), model);
  });

  test('anything else than the model is thrown away', () async {
    answer = (request) => send(request, [...model]..[7] = 0);
    await expectLater(
      speech().getModel().drain<void>(),
      throwsA(isA<FormatException>()),
    );
    expect(await folder.list().isEmpty, isTrue);
  });

  test('cancelling ends a request nobody answers', () async {
    final reached = Completer<void>();
    answer = (_) => reached.complete();
    final download = speech().getModel().listen((_) {});
    await reached.future;
    await download.cancel().timeout(const Duration(seconds: 5));
    expect(awake, [true, false]);
  });
}
