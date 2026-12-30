import 'dart:async';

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

/// What the button above the box does with the words spoken last.
enum SpokenOffer { polish, polishing, showOriginal }

/// Voice input: what the owner says lands in the box of one chat, sentence by
/// sentence, after what is in it. Nothing is sent by itself.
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

  // The chat of the words spoken last, and what was in its box before.
  AgentTarget? _target;
  String _before = '';
  String _words = '';
  String? _original, _polished;
  bool _polishing = false;

  Recording? _recording;
  // Bumped at every start and cancel, so that late words are dropped.
  int _run = 0;
  Timer? _quiet;

  Future<bool> hasModel() => _speech.hasModel();
  Stream<int> getModel() => _speech.getModel();
  int get modelBytes => _speech.modelBytes;

  Future<void> start(
    AgentTarget target, {
    required ValueChanged<String> onProblem,
  }) async {
    // The owner may have left the app while the speech model came.
    if (listeningIn != null || !_controller.foreground) return;
    final run = ++_run;
    _controller.readAloud.stop();
    listeningIn = _target = target;
    _before = _controller.draft(target);
    _words = '';
    _original = _polished = null;
    _polishing = false;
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
        _controller.saveDraft(target, _joined(_before, _words));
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
  void done() {
    if (listeningIn == null || finishing) return;
    finishing = true;
    unawaited(_recording?.stop());
    notifyListeners();
  }

  /// Drops the words.
  void cancel() {
    final target = listeningIn;
    if (target == null) return;
    _run++;
    unawaited(_recording?.cancel());
    _controller.saveDraft(target, _before);
    _target = null;
    _over();
  }

  void _over() {
    _quiet?.cancel();
    listeningIn = null;
    finishing = false;
    _recording = null;
    level = null;
    notifyListeners();
  }

  /// A microphone that was left on goes off by itself.
  void _waitForWords() {
    _quiet?.cancel();
    _quiet = Timer(const Duration(minutes: 1), done);
  }

  /// What the button above [target]'s box does now, null without one. Once
  /// the box is empty, or the words in front were changed, it is gone.
  SpokenOffer? offer(AgentTarget target) {
    if (target != _target || listeningIn != null) return null;
    final draft = _controller.draft(target);
    if (draft.trim().isEmpty ||
        !draft.startsWith(_before) ||
        draft.length == _before.length) {
      _target = null;
      return null;
    }
    if (_polishing) return SpokenOffer.polishing;
    return draft == _polished ? SpokenOffer.showOriginal : SpokenOffer.polish;
  }

  void showOriginal(AgentTarget target) {
    if (offer(target) != SpokenOffer.showOriginal) return;
    _controller.saveDraft(target, _original!);
    notifyListeners();
  }

  /// Lets the Station's AI take out "um" and repeats. It gets the words, and
  /// nothing that was in the box before them. Answers why it didn't.
  Future<String?> polish(AgentTarget target) async {
    if (offer(target) != SpokenOffer.polish) return null;
    final run = _run, original = _controller.draft(target);
    if (original != _original) {
      _polishing = true;
      notifyListeners();
      final (:text, :problem) = await _controller.polish(
        original.substring(_before.length).trim(),
      );
      // The owner spoke again meanwhile, or signed out.
      if (run != _run) return null;
      _polishing = false;
      // The owner went on writing, or sent it.
      if (target != _target || _controller.draft(target) != original) {
        notifyListeners();
        return null;
      }
      if (text == null) {
        notifyListeners();
        return problem;
      }
      _original = original;
      _polished = _joined(_before, text.trim());
    }
    _controller.saveDraft(target, _polished!);
    notifyListeners();
    return null;
  }

  static final _something = RegExp(r'[\p{L}\p{N}]', unicode: true);
  static final _latinEnd = RegExp(r'[!-~]$');

  /// Chinese has no space between sentences.
  static String _joined(String before, String next) =>
      '$before${_latinEnd.hasMatch(before) ? ' ' : ''}$next';

  @override
  void dispose() {
    _run++;
    _quiet?.cancel();
    unawaited(_recording?.cancel());
    super.dispose();
  }
}
