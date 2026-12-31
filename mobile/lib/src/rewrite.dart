import 'package:flutter/foundation.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';

/// The languages to translate into, by tag, in their own words. The Mac's
/// twin is `TranslationLanguage`.
const translationLanguages = {
  'en': 'English',
  'zh-Hans': '简体中文',
  'zh-Hant': '繁體中文',
  'ja': '日本語',
  'ko': '한국어',
  'es': 'Español',
  'fr': 'Français',
  'de': 'Deutsch',
  'pt': 'Português',
  'it': 'Italiano',
  'ru': 'Русский',
  'vi': 'Tiếng Việt',
  'id': 'Bahasa Indonesia',
  'hi': 'हिन्दी',
  'ar': 'العربية',
};

/// One's own words, then the latest five texts that took their place. What
/// one changes by hand in between is one of them. The Mac's twin is
/// `TextSteps`.
class TextSteps {
  TextSteps(String own) : _all = [own];
  static const most = 5;
  final List<String> _all;
  int _at = 0;

  /// Where [text] stands, the nearest first. Null when it was changed by hand.
  /// The keyboard's own undo leads to other steps too.
  int? _place(String text) {
    int? place;
    for (var at = 0; at < _all.length; at++) {
      if (_all[at] == text &&
          (place == null || (at - _at).abs() < (place - _at).abs())) {
        place = at;
      }
    }
    return place;
  }

  bool canGoBack(String text) => _place(text) != 0;
  bool canGoForward(String text) => switch (_place(text)) {
    final at? => at < _all.length - 1,
    null => false,
  };

  void keep(String text) {
    if (_place(text) case final at?) {
      _at = at;
      return;
    }
    _all
      ..removeRange(_at + 1, _all.length)
      ..add(text);
    if (_all.length > most + 1) _all.removeAt(1);
    _at = _all.length - 1;
  }

  String back(String text) {
    keep(text);
    return _all[--_at];
  }

  String forward(String text) {
    keep(text);
    return _all[++_at];
  }
}

class _Asked {
  _Asked(this.action, this.text);
  final AiAction action;
  final String text;
}

/// Polish and Translate: the Station's AI rewrites what stands in a chat's
/// box, and one can go back. Nothing is sent by itself.
class Rewriter extends ChangeNotifier {
  Rewriter(this._controller);
  final WorkspaceController _controller;
  final _steps = <AgentTarget, TextSteps>{};
  final _asked = <AgentTarget, _Asked>{};
  bool _disposed = false;

  /// The tag of the language to translate into, once the owner chose one.
  String? get language {
    final tag = _controller.earlier.translateTo;
    return translationLanguages.containsKey(tag) ? tag : null;
  }

  set language(String? tag) {
    _controller.earlier.translateTo = tag;
    notifyListeners();
  }

  /// As switched on in the chat's details.
  bool get polishes => _controller.earlier.shows(AiAction.polish);
  bool get translates => _controller.earlier.shows(AiAction.translate);

  /// Not for a command, nor while words are being spoken into the box.
  bool offers(AgentTarget target) {
    final text = _controller.draft(target).trimLeft();
    return (polishes || translates) &&
        text.isNotEmpty &&
        !text.startsWith('/') &&
        !isShellCommand(text) &&
        _controller.voice.listeningIn != target;
  }

  /// What the AI does with the words in the box now.
  AiAction? working(AgentTarget target) => switch (_asked[target]) {
    final asked? when asked.text == _controller.draft(target) => asked.action,
    _ => null,
  };

  bool canGoBack(AgentTarget target) =>
      working(target) == null &&
      _steps[target]?.canGoBack(_controller.draft(target)) == true;
  bool canGoForward(AgentTarget target) =>
      working(target) == null &&
      _steps[target]?.canGoForward(_controller.draft(target)) == true;

  void goBack(AgentTarget target) {
    if (canGoBack(target)) {
      _fill(target, _steps[target]!.back(_controller.draft(target)));
    }
  }

  void goForward(AgentTarget target) {
    if (canGoForward(target)) {
      _fill(target, _steps[target]!.forward(_controller.draft(target)));
    }
  }

  void _fill(AgentTarget target, String text) {
    _controller.fillBox(target, text);
    notifyListeners();
  }

  /// The words in the box as a clear message. Answers why they stayed.
  Future<String?> polish(AgentTarget target) =>
      _rewrite(target, AiAction.polish, WorkspaceController.language);

  Future<String?> translate(AgentTarget target) async => switch (language) {
    final language? => await _rewrite(target, AiAction.translate, language),
    null => null,
  };

  Future<String?> _rewrite(
    AgentTarget target,
    AiAction action,
    String language,
  ) async {
    if (!offers(target) || working(target) != null) return null;
    final text = _controller.draft(target);
    final asked = _Asked(action, text);
    _asked[target] = asked;
    notifyListeners();
    final (text: answer, :problem) = await _controller.rewrite(
      action,
      text.trim(),
      language,
    );
    // The owner went on writing or speaking, sent it, or signed out.
    if (_disposed || !identical(_asked[target], asked)) return null;
    final wanted = working(target) != null && offers(target);
    _asked.remove(target);
    if (!wanted || answer == null) {
      notifyListeners();
      return wanted ? problem : null;
    }
    final next = answer.trim();
    if (next == text.trim()) {
      notifyListeners();
      return action == AiAction.polish
          ? 'There was nothing to polish.'
          : 'This is in ${translationLanguages[language]} already.';
    }
    (_steps[target] ??= TextSteps(text))
      ..keep(text)
      ..keep(next);
    _fill(target, next);
    return null;
  }

  /// The message was sent, or the box was emptied.
  void forget(AgentTarget target) {
    _steps.remove(target);
    _asked.remove(target);
  }

  void clear() {
    _steps.clear();
    _asked.clear();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
