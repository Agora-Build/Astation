import 'package:flutter/foundation.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';

/// About the [text] in the box of [target]'s Tasks tab. With neither [found]
/// nor [note] the AI is still reading it.
class _Check {
  const _Check(this.target, this.text, {this.found, this.note});
  final AgentTarget target;
  final String text;
  final TaskCheck? found;
  final String? note;

  bool get isReading => found == null && note == null;
}

/// Before a task goes from an agent's box, the Station's AI reads it and may
/// ask for what is missing. The owner can always send it as it is.
class TaskChecker extends ChangeNotifier {
  TaskChecker(this._controller) {
    _controller.addListener(follow);
  }
  final WorkspaceController _controller;
  _Check? _check;

  /// The AI's own text that the owner chose last. It isn't checked again.
  String? _ready;
  bool _disposed = false;

  _Check? _of(AgentTarget target) => _check?.target == target ? _check : null;
  bool reads(AgentTarget target) => _of(target)?.isReading == true;

  /// What the AI asks about the task in the box.
  TaskCheck? found(AgentTarget target) => _of(target)?.found;

  /// Why the last task went without the check.
  String? note(AgentTarget target) => _of(target)?.note;

  /// Sends what is in the box as a task, unless the AI asks about it first.
  Future<void> send(AgentTarget target) async {
    final task = _controller.taskText(target);
    if (task == null || reads(target)) return;
    if (!_controller.earlier.checksTasks || task == _ready) {
      return sendAnyway(target);
    }
    final check = _Check(target, _controller.draft(target));
    _show(check);
    final (check: found, :note) = await _controller.checkTask(task);
    // The controller sends nothing beside another request.
    while (identical(_check, check) && _controller.busy) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (!identical(_check, check)) return;
    if (found == null || found.verdict == TaskVerdict.pass) {
      return sendAnyway(target, note: note);
    }
    _show(_Check(target, check.text, found: found));
  }

  /// Sends it as it is.
  Future<void> sendAnyway(AgentTarget target, {String? note}) async {
    _show(null);
    final id = await _controller.sendTask(target);
    if (id == null || note == null) return;
    _show(_Check(target, '', note: note));
    follow();
  }

  /// Puts one of the AI's texts in the box.
  void take(AgentTarget target, String text) {
    _ready = text.trim();
    _show(null);
    _controller.fillBox(target, text);
  }

  void close() => _show(null);

  void hideNote() {
    if (_check?.note != null) _show(null);
  }

  /// It is over once the owner leaves the Tasks tab or changes the text. What
  /// the AI asked stays while they only look at another app.
  void follow() {
    final check = _check;
    if (check == null) return;
    final target = check.target;
    if (_controller.selected != target ||
        _controller.chatTab(target) != ChatTab.tasks ||
        _controller.draft(target) != check.text ||
        check.isReading && !_controller.foreground) {
      _show(null);
    }
  }

  void clear() {
    _ready = null;
    _show(null);
  }

  void _show(_Check? check) {
    if (_disposed || identical(_check, check)) return;
    _check = check;
    notifyListeners();
  }

  @override
  void dispose() {
    _controller.removeListener(follow);
    _check = null;
    _disposed = true;
    super.dispose();
  }
}
