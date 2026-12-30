import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:record/record.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'voice_input.dart';

typedef ModelFile = ({String name, String url, int size, String sha256});

/// Writes down speech on this phone: Silero finds where a sentence ends, and
/// SenseVoice takes Chinese and English in one.
class PhoneSpeech implements Speech {
  PhoneSpeech({
    required this._folder,
    required this._keepAwake,
    @visibleForTesting this._files = _model,
  });

  /// Where the model is kept, out of the phone's backups.
  final Future<String> Function() _folder;

  /// The phone would lock in the middle of a longer talk or download, and
  /// that ends it.
  final Future<void> Function(Object use, bool on) _keepAwake;

  static const _from = 'https://huggingface.co/csukuangfj';
  final List<ModelFile> _files;
  static const List<ModelFile> _model = [
    (
      name: 'silero-vad.onnx',
      url:
          '$_from/vad/resolve/fba88cd2e921609e7675c3aaf51e0b9b295da4bc/silero_vad.onnx',
      size: 1807522,
      sha256:
          'a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28',
    ),
    (
      name: 'tokens.txt',
      url: '$_senseVoice/tokens.txt',
      size: 315894,
      sha256:
          'f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc',
    ),
    (
      name: 'sense-voice.onnx',
      url: '$_senseVoice/model.int8.onnx',
      size: 239233841,
      sha256:
          'c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51',
    ),
  ];
  static const _senseVoice =
      '$_from/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/2365baeacb507f821a0c8120fcee3d484dba7a07';

  @override
  int get modelBytes => _files.fold(0, (sum, file) => sum + file.size);

  @override
  Future<bool> hasModel() async {
    final folder = await _folder();
    // A file gets its name once it is whole.
    for (final file in _files) {
      if (!await File('$folder/${file.name}').exists()) return false;
    }
    return true;
  }

  @override
  Stream<int> getModel() {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    final bytes = StreamController<int>();
    bytes.onListen = () {
      final download = _getModel(client)
          .listen(bytes.add, onError: bytes.addError, onDone: bytes.close);
      bytes.onCancel = () {
        // Also ends a request nobody answers, which cancelling waits for.
        client.close(force: true);
        return download.cancel().catchError((_) {});
      };
    };
    return bytes.stream;
  }

  Stream<int> _getModel(HttpClient client) async* {
    final folder = await _folder();
    await _keepAwake(client, true);
    try {
      var done = 0;
      for (final file in _files) {
        if (!await File('$folder/${file.name}').exists()) {
          yield* _getFile(client, folder, file).map((bytes) => done + bytes);
        }
        yield done += file.size;
      }
    } finally {
      client.close(force: true);
      await _keepAwake(client, false);
    }
  }

  /// Goes on where an earlier download stopped.
  static Stream<int> _getFile(
    HttpClient client,
    String folder,
    ModelFile file,
  ) async* {
    final part = File('$folder/${file.name}.part');
    var have = await part.exists() ? await part.length() : 0;
    if (have < file.size) {
      final request = await client.getUrl(Uri.parse(file.url));
      if (have > 0) request.headers.set('range', 'bytes=$have-');
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode == 200) have = 0;
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw HttpException('${response.statusCode}');
      }
      final out = await part.open(
        mode: have == 0 ? FileMode.write : FileMode.append,
      );
      try {
        await for (final bytes in response.timeout(
          const Duration(seconds: 30),
        )) {
          await out.writeFrom(bytes);
          have += bytes.length;
          if (have > file.size) break;
          yield have;
        }
      } finally {
        await out.close();
      }
      if (have < file.size) throw const HttpException('cut short');
    }
    final path = part.path;
    if (have != file.size ||
        await Isolate.run(
              () async => '${await sha256.bind(File(path).openRead()).first}',
            ) !=
            file.sha256) {
      await part.delete();
      throw const FormatException('not the model');
    }
    await part.rename('$folder/${file.name}');
  }

  @override
  Future<bool> mayListen() async {
    final microphone = AudioRecorder();
    try {
      return await microphone.hasPermission();
    } finally {
      await microphone.dispose();
    }
  }

  @override
  Future<Recording?> listen() async {
    final folder = await _folder();
    final microphone = AudioRecorder();
    try {
      if (await microphone.hasPermission()) {
        return _PhoneRecording(
          folder,
          microphone,
          await microphone.startStream(
            const RecordConfig(
              encoder: AudioEncoder.pcm16bits,
              sampleRate: _rate,
              numChannels: 1,
            ),
          ),
          _keepAwake,
        );
      }
    } catch (_) {
      await microphone.dispose();
      rethrow;
    }
    await microphone.dispose();
    return null;
  }
}

const _rate = 16000;

class _PhoneRecording implements Recording {
  _PhoneRecording(
    String folder,
    this._microphone,
    Stream<Uint8List> sound,
    this._keepAwake,
  ) {
    unawaited(_keepAwake(this, true));
    _answers.listen(_answered);
    unawaited(
      Isolate.spawn(
        _writeDown,
        (folder, _answers.sendPort),
        onError: _answers.sendPort,
        onExit: _answers.sendPort,
      ),
    );
    _sound = sound.listen(_heard, onDone: _allHeard.complete);
    // A call, or another app, took the microphone.
    _states = _microphone.onStateChanged().listen((state) {
      if (state != RecordState.record) unawaited(stop());
    });
  }

  final AudioRecorder _microphone;
  final Future<void> Function(Object use, bool on) _keepAwake;
  late final StreamSubscription<Uint8List> _sound;
  late final StreamSubscription<RecordState> _states;
  final _allHeard = Completer<void>();
  final _answers = ReceivePort();
  final _sentences = StreamController<String>();
  // What to write down, once there is something that does.
  SendPort? _writer;
  final _early = <Object?>[];
  bool _stopped = false;

  @override
  final ValueNotifier<double> level = ValueNotifier(0);

  @override
  Stream<String> get sentences => _sentences.stream;

  void _heard(Uint8List sound) {
    _write(sound);
    final samples = _samples(sound);
    if (samples.isEmpty) return;
    final power = samples.fold(0.0, (sum, s) => sum + s * s) / samples.length;
    level.value = math.min(1, math.sqrt(power) * 6);
  }

  void _write(Object? piece) {
    final writer = _writer;
    writer == null ? _early.add(piece) : writer.send(piece);
  }

  void _answered(Object? answer) {
    switch (answer) {
      case SendPort():
        _writer = answer;
        _early.forEach(answer.send);
        _early.clear();
      case String():
        if (!_sentences.isClosed) _sentences.add(answer);
      // Its end, or an error.
      default:
        if (answer != null && !_sentences.isClosed) {
          _sentences.addError(StateError('no words'));
        }
        _answers.close();
        unawaited(stop());
        unawaited(_sentences.close());
    }
  }

  @override
  Future<void> stop() => _end(null);

  @override
  Future<void> cancel() {
    unawaited(_sentences.close());
    return _end(false);
  }

  Future<void> _end(Object? last) async {
    if (_stopped) return;
    _stopped = true;
    unawaited(_keepAwake(this, false));
    try {
      await _microphone.stop();
      await _allHeard.future.timeout(const Duration(seconds: 1));
    } catch (_) {
      /* What came until now is written down. */
    }
    _write(last);
    await _states.cancel();
    await _sound.cancel();
    await _microphone.dispose();
  }
}

Float32List _samples(Uint8List sound) {
  final bytes = ByteData.sublistView(sound);
  return Float32List.fromList([
    for (var at = 0; at + 1 < bytes.lengthInBytes; at += 2)
      bytes.getInt16(at, Endian.little) / 32768,
  ]);
}

/// Takes pieces of sound, then null to write down the rest or false to drop
/// it, and answers with sentences. Works away from the screen's isolate: a
/// sentence takes a moment.
void _writeDown((String, SendPort) start) {
  final (folder, answers) = start;
  final sound = ReceivePort();
  answers.send(sound.sendPort);
  sherpa.initBindings();
  final writer = sherpa.OfflineRecognizer(
    sherpa.OfflineRecognizerConfig(
      model: sherpa.OfflineModelConfig(
        senseVoice: sherpa.OfflineSenseVoiceModelConfig(
          model: '$folder/sense-voice.onnx',
          language: 'auto',
          useInverseTextNormalization: true,
        ),
        tokens: '$folder/tokens.txt',
        numThreads: 2,
        debug: false,
      ),
    ),
  );
  final sentences = sherpa.VoiceActivityDetector(
    config: sherpa.VadModelConfig(
      sileroVad: sherpa.SileroVadModelConfig(
        model: '$folder/silero-vad.onnx',
        maxSpeechDuration: 15,
      ),
      sampleRate: _rate,
      debug: false,
    ),
    bufferSizeInSeconds: 60,
  );
  void write() {
    while (!sentences.isEmpty()) {
      final stream = writer.createStream()
        ..acceptWaveform(samples: sentences.front().samples, sampleRate: _rate);
      sentences.pop();
      writer.decode(stream);
      answers.send(writer.getResult(stream).text);
      stream.free();
    }
  }

  sound.listen((piece) {
    if (piece is Uint8List) {
      sentences.acceptWaveform(_samples(piece));
      write();
      return;
    }
    if (piece == null) {
      sentences.flush();
      write();
    }
    sentences.free();
    writer.free();
    sound.close();
  });
}
