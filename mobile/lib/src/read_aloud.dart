import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:markdown/markdown.dart' as md;

import 'gateway.dart';
import 'models.dart';

/// A sentence to read, and the language of its voice.
typedef Spoken = ({String text, String language});

/// "Listen": reads one message with the phone's own voices. The phone gets a
/// sentence at a time, so a pause or a new speed goes on from the sentence it
/// was at: Android can't pause inside one.
class ReadAloud extends ChangeNotifier {
  ReadAloud(this._gateway);
  final AstationGateway _gateway;

  static const speeds = [1.0, 1.25, 1.5, 2.0];

  /// The ID of the message being read, also while paused.
  String? message;
  bool paused = false;

  /// Stays for the next message.
  double speed = speeds.first;

  List<Spoken> _sentences = const [];
  int _at = 0;
  // Bumped whenever the reading is broken off, so a sentence's late end is
  // dropped.
  int _run = 0;
  ValueChanged<String>? _onProblem;

  /// Reads [message] from its start, in place of any other one.
  void start(ChatMessage message, {ValueChanged<String>? onProblem}) {
    this.message = message.id;
    _sentences = spoken(message.markdown);
    _at = 0;
    _onProblem = onProblem;
    unawaited(_read());
  }

  void pause() {
    if (message == null || paused) return;
    _run++;
    paused = true;
    _silence();
    notifyListeners();
  }

  void resume() {
    if (message != null && paused) unawaited(_read());
  }

  void nextSpeed() {
    speed = speeds[(speeds.indexOf(speed) + 1) % speeds.length];
    if (message == null || paused) {
      notifyListeners();
    } else {
      unawaited(_read());
    }
  }

  void stop() {
    if (message == null) return;
    _run++;
    message = null;
    paused = false;
    _sentences = const [];
    _silence();
    notifyListeners();
  }

  void _silence() {
    unawaited(_gateway.stopSpeaking().catchError((_) {}));
    _keepAwake(false);
  }

  /// The phone locking itself would end the reading, as leaving the app does.
  void _keepAwake(bool on) =>
      unawaited(_gateway.keepAwake(this, on).catchError((_) {}));

  Future<void> _read() async {
    final run = ++_run;
    paused = false;
    _keepAwake(true);
    notifyListeners();
    while (_at < _sentences.length) {
      final (:text, :language) = _sentences[_at];
      final bool finished;
      try {
        finished = await _gateway.speak(text, language: language, speed: speed);
      } on GatewayFailure catch (failure) {
        if (run != _run) return;
        stop();
        _onProblem?.call(
          failure.code == 'no_voice'
              ? 'This phone has no ${language == _chinese ? 'Chinese' : 'English'} voice to read with.'
              : 'This phone couldn’t read the message aloud. Try again.',
        );
        return;
      }
      if (run != _run) return;
      // Something else needs the sound, such as a call.
      if (!finished) return pause();
      _at++;
    }
    stop();
  }

  static const _english = 'en-US', _chinese = 'zh-CN';

  static final _address = RegExp(r'https?://[^\s<>，。！？；、（）]*[\w/]');
  static final _han = RegExp(r'\p{Script=Han}', unicode: true);
  static final _word = RegExp(r'[A-Za-z][\w./-]*');
  // Up to its end mark, or a piece of one that goes on for too long.
  static final _sentence = RegExp(
    r'''.{1,300}?(?:[。！？；]+["'”’」』）)]*|[.!?…]+["'”’)]*(?=\s)|$)|.{1,300}(?=\s)|.{1,300}''',
    unicode: true,
  );

  /// The sentences of [markdown]: no code, and an address only as "link".
  /// Each paragraph has the voice of the language it is mostly in: a Chinese
  /// voice can read some English, but not the other way round.
  @visibleForTesting
  static List<Spoken> spoken(String markdown) {
    final parts = _Paragraphs.of(markdown);
    var language = parts.nonNulls.map(_languageOf).nonNulls.firstOrNull;
    final sentences = <Spoken>[];
    for (final part in parts) {
      if (part != null) language = _languageOf(part) ?? language;
      final voice = language ?? _english;
      final (code, link) = voice == _chinese
          ? ('跳过代码。', '链接')
          : ('Code skipped.', 'link');
      final text = part?.replaceAll(_address, link) ?? code;
      for (final match in _sentence.allMatches(text)) {
        final sentence = match[0]!.trim();
        if (_Paragraphs.says(sentence)) {
          sentences.add((text: sentence, language: voice));
        }
      }
    }
    return sentences;
  }

  static String? _languageOf(String text) {
    final words = text.replaceAll(_address, '');
    final chinese = _han.allMatches(words).length;
    final latin = _word.allMatches(words).length;
    if (chinese + latin == 0) return null;
    return chinese >= latin ? _chinese : _english;
  }
}

/// The paragraphs, list items and table rows of a message in order, null for
/// code.
class _Paragraphs {
  final _found = <String?>[];

  static List<String?> of(String markdown) =>
      (_Paragraphs().._read(
            md.Document(
              extensionSet: md.ExtensionSet.gitHubFlavored,
              encodeHtml: false,
            ).parse(markdown),
          ))
          ._found;

  static final _something = RegExp(r'[^\s\p{P}]', unicode: true);
  static bool says(String text) => _something.hasMatch(text);

  static const _blocks = {
    'p', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'blockquote', 'pre', 'hr', //
    'ul', 'ol', 'li', 'table', 'thead', 'tbody', 'tr', 'section', 'div',
  };

  void _add(String text) {
    final words = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (says(words)) _found.add(words);
  }

  /// [number]: what stands before a numbered list's item.
  void _read(List<md.Node> nodes, [String number = '']) {
    final line = StringBuffer(number);
    void end() {
      _add('$line');
      line.clear();
    }

    for (final node in nodes) {
      if (node is! md.Element || !_blocks.contains(node.tag)) {
        line.write(_words(node));
        continue;
      }
      final children = node.children ?? const <md.Node>[];
      // A loose list's item has its words in a paragraph of its own.
      if (node.tag == 'p') {
        line.writeAll(children.map(_words));
        end();
        continue;
      }
      end();
      switch (node.tag) {
        case 'pre':
          if (_found.isEmpty || _found.last != null) _found.add(null);
        case 'tr':
          _add(children.map(_words).join(', '));
        case 'ol':
          var next = int.tryParse(node.attributes['start'] ?? '') ?? 1;
          for (final item in children.whereType<md.Element>()) {
            // A point after it would end the sentence.
            _read(item.children ?? const [], '${next++}: ');
          }
        default:
          _read(children);
      }
    }
    end();
  }

  static String _words(md.Node node) => switch (node) {
    md.Element(tag: 'br') => ' ',
    md.Element(:final children?) => children.map(_words).join(),
    _ => node.textContent,
  };
}
