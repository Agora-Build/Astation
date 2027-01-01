import 'dart:async';
import 'dart:ui' show TextRange;

import 'package:flutter/foundation.dart';

import 'controller.dart';
import 'models.dart';

/// What voice input needs from the phone.
abstract interface class Speech {
  /// The size of the speech model, which is downloaded once.
  int get modelBytes;
  Future<bool> hasModel();

  /// The bytes that are there so far. Cancelling keeps them for the next
  /// time.
  Stream<int> getModel();

  /// Asks the owner for the microphone if they weren't asked yet.
  Future<bool> mayListen();

  /// Turns the microphone on. Null when the owner doesn't allow it.
  Future<Recording?> listen();
}

abstract interface class Recording {
  /// Ends when the last one is written down after [stop], or when something
  /// else took the microphone.
  Stream<String> get sentences;

  /// How loud it is, 0 to 1.
  ValueListenable<double> get level;
  Future<void> stop();

  /// Drops what isn't written down yet.
  Future<void> cancel();
}

/// Voice input: what the owner says lands in the box of one chat, sentence by
/// sentence, where the cursor is. Nothing is sent by itself.
class VoiceInput extends ChangeNotifier {
  VoiceInput(this._controller);
  final WorkspaceController _controller;
  Speech get _speech => _controller.gateway.speech;

  /// The microphone is on for it, or the last words are being written down.
  AgentTarget? listeningIn;
  DateTime since = DateTime(0);
  ValueListenable<double>? level;

  /// The owner is done, and the last words are still to come.
  bool finishing = false;

  /// The owner holds the button or the box down until they are done.
  bool held = false;

  // The words go between what stood before and after the cursor.
  String _box = '', _before = '', _after = '';
  String _words = '';

  /// The box as voice input left it, and its cursor, right after the words.
  (String, int)? written;

  Recording? _recording;
  // Bumped at every start and cancel, so that late words are dropped.
  int _run = 0;
  Timer? _quiet;

  Future<bool> hasModel() => _speech.hasModel();
  Stream<int> getModel() => _speech.getModel();
  int get modelBytes => _speech.modelBytes;

  Future<void> start(
    AgentTarget target, {
    required TextRange cursor,
    required ValueChanged<String> onProblem,
  }) async {
    // The owner may have left the app while the speech model came.
    if (listeningIn != null ||
        !_controller.foreground ||
        _controller.talk.running.value) {
      return;
    }
    final run = ++_run;
    _controller.readAloud.stop();
    listeningIn = target;
    _box = _controller.draft(target);
    final known = cursor.isValid && cursor.end <= _box.length;
    _before = known ? _box.substring(0, cursor.start) : _box;
    // What is selected makes way for the words.
    _after = known ? _box.substring(cursor.end) : '';
    _words = '';
    since = DateTime.now();
    notifyListeners();
    void problem(String text) {
      _over();
      onProblem(text);
    }

    final Recording? recording;
    try {
      recording = await _speech.listen();
    } catch (_) {
      if (run == _run) problem('This phone couldn’t listen. Try again.');
      return;
    }
    if (run != _run) return unawaited(recording?.cancel());
    if (recording == null) {
      return problem('Allow microphone access in Settings to use voice input.');
    }
    _recording = recording;
    level = recording.level;
    since = DateTime.now();
    _waitForWords();
    notifyListeners();
    if (finishing) unawaited(recording.stop());
    recording.sentences.listen(
      (sentence) {
        if (run != _run || !_something.hasMatch(sentence)) return;
        _words = _joined(_words, sentence.trim());
        _waitForWords();
        final upToCursor = _joined(_before, _fitting);
        _write(target, _joined(upToCursor, _after), upToCursor.length);
        notifyListeners();
      },
      onError: (_) {
        if (run == _run) problem('This phone couldn’t listen. Try again.');
      },
      onDone: () {
        if (run == _run && listeningIn != null) _over();
      },
    );
  }

  /// Keeps the words.
  void done() => _done(Duration.zero);

  /// The finger is up. One lets go while the last word still sounds.
  /// Before it listens, as while the speech model comes, it goes on as after a
  /// tap.
  void letGo() {
    if (held) _done(const Duration(milliseconds: 300));
    held = false;
  }

  void _done(Duration still) {
    if (listeningIn == null || finishing) return;
    finishing = true;
    final run = _run;
    void stop() {
      if (run == _run) unawaited(_recording?.stop());
    }

    still == Duration.zero ? stop() : Timer(still, stop);
    notifyListeners();
  }

  /// Drops the words.
  void cancel() {
    final target = listeningIn;
    if (target == null) return;
    _run++;
    unawaited(_recording?.cancel());
    _write(target, _box, _box.length - _after.length);
    _over();
  }

  void _over() {
    _quiet?.cancel();
    listeningIn = null;
    finishing = held = false;
    _recording = null;
    level = null;
    notifyListeners();
  }

  /// A microphone that was left on goes off by itself.
  void _waitForWords() {
    _quiet?.cancel();
    _quiet = Timer(const Duration(minutes: 1), done);
  }

  void _write(AgentTarget target, String text, int cursor) {
    written = (text, cursor);
    _controller.saveDraft(target, text);
  }

  static final _something = RegExp(r'[\p{L}\p{N}]', unicode: true);
  static final _latinEnd = RegExp(r'[!-~](?<![(\[{/@#])$');
  static final _sentenceEnd = RegExp(r'(^|[.!?:。！？：\n])[^\S\n]*$');
  static final _closing = RegExp(r'^[.,;:!?)\]}，。；：！？、）】」』]');
  static final _lineGoesOn = RegExp(r'^[^\S\n]*\S');

  /// The words without their last full stop when they stand inside a sentence.
  String get _fitting {
    final inside =
        _lineGoesOn.hasMatch(_after) &&
        (_closing.hasMatch(_after.trimLeft()) ||
            !_sentenceEnd.hasMatch(_before));
    return inside ? _words.replaceFirst(RegExp(r'[.。]$'), '') : _words;
  }

  /// Chinese has no space between sentences.
  static String _joined(String before, String next) {
    final space =
        next.trimLeft().length == next.length &&
        next.isNotEmpty &&
        !_closing.hasMatch(next) &&
        _latinEnd.hasMatch(before);
    return '$before${space ? ' ' : ''}$next';
  }

  @override
  void dispose() {
    _run++;
    _quiet?.cancel();
    unawaited(_recording?.cancel());
    super.dispose();
  }
}
