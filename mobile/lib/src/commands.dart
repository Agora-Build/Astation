import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'agent_auth.dart';
import 'controller.dart';
import 'models.dart';

/// A host's switch, "Run Commands", as the host last said it.
@immutable
class CommandSwitch {
  const CommandSwitch({
    this.on,
    this.ready = false,
    this.manages = false,
    this.changing = false,
    this.note,
  });

  /// Kept while the phone connects again. Null: the host runs no commands for
  /// this phone.
  final bool? on;

  /// The host said it on this connection.
  final bool ready;

  /// This phone may turn it.
  final bool manages;
  final bool changing;

  /// Why it didn't change.
  final String? note;

  factory CommandSwitch.fromJson(Map<Object?, Object?> json) => CommandSwitch(
    on: json['on'] as bool?,
    ready: json['ready'] == true,
    manages: json['manages'] == true,
    changing: json['changing'] == true,
    note: json['note'] as String?,
  );

  @override
  bool operator ==(Object other) =>
      other is CommandSwitch &&
      other.on == on &&
      other.ready == ready &&
      other.manages == manages &&
      other.changing == changing &&
      other.note == note;
  @override
  int get hashCode => Object.hash(on, ready, manages, changing, note);
}

/// What the owner reads before Face ID or the fingerprint. [text] is what is
/// signed; without one the question is whether to turn commands on. [length]
/// stands under a text that doesn't fit.
typedef CommandQuestion = ({
  String host,
  String id,
  String? text,
  String? length,
  bool confirming,
});

/// What came of a question that a chat asked. [why] it didn't go is null when
/// the owner said no.
typedef CommandAnswer = ({String id, bool sent, String? why});

@immutable
class CommandRun {
  const CommandRun({
    required this.id,
    required this.text,
    required this.state,
    this.device = '',
    this.running = false,
    this.failed = false,
    this.stopping = false,
    this.read = true,
    this.output,
  });
  final String id, device, text;

  /// "Done · 0:05", in words.
  final String state;
  final bool running, failed, stopping;

  /// All there is of its output so far is on this phone.
  final bool read;

  /// Null when there is no more of it than was told before.
  final CommandOutput? output;

  factory CommandRun.fromJson(Map<Object?, Object?> json) => CommandRun(
    id: json['id']! as String,
    device: json['device']! as String,
    text: json['text']! as String,
    state: json['state']! as String,
    running: json['running'] == true,
    failed: json['failed'] == true,
    stopping: json['stopping'] == true,
    read: json['read'] == true,
    output: switch (json['output']) {
      final Map<Object?, Object?> output => CommandOutput(
        output['head']! as String,
        gap: output['gap'] as String?,
        tail: output['tail']! as String,
      ),
      _ => null,
    },
  );
}

/// What a run wrote. [gap] stands in the place of a part that was left out.
class CommandOutput {
  CommandOutput(this.head, {this.gap, this.tail = ''});
  final String head, tail;
  final String? gap;

  /// In pieces, so that only those on the screen are laid out: a long output
  /// is no more work than a short one.
  late final List<({String text, bool isGap})> pieces = [
    for (final text in split(gap == null ? head + tail : head))
      (text: columns(text), isGap: false),
    if (gap case final gap?) ...[
      (text: gap, isGap: true),
      for (final text in split(tail)) (text: columns(text), isGap: false),
    ],
  ];

  /// Flutter draws a tab as one space, so here it goes to the next column of 8.
  static String columns(String text) => !text.contains('\t')
      ? text
      : text
            .split('\n')
            .map((line) {
              final parts = line.split('\t');
              final shown = StringBuffer(parts.first);
              for (final part in parts.skip(1)) {
                shown.write(' ' * (8 - shown.length % 8) + part);
              }
              return '$shown';
            })
            .join('\n');

  static const _lines = 40, _letters = 4000;

  /// Whole lines, without the break at the end of a piece. Only a line that is
  /// longer than a piece is cut.
  static List<String> split(String text) {
    final pieces = <String>[];
    var start = 0;
    while (start < text.length) {
      var end = start, next = start;
      for (var line = 0; line < _lines && next < text.length; line++) {
        final found = text.indexOf('\n', next);
        final stop = found < 0 ? text.length : found;
        if (stop - start > _letters) {
          if (line > 0) break;
          end = next = start + _letters;
          // Not between the two halves of a character.
          if (text.codeUnitAt(end) & 0xFC00 == 0xDC00) end = --next;
          break;
        }
        end = stop;
        next = found < 0 ? stop : found + 1;
      }
      pieces.add(text.substring(start, end));
      start = next;
    }
    return pieces;
  }
}

/// The CMD tab on the screen.
@immutable
class CommandPage {
  const CommandPage({
    required this.host,
    required this.session,
    this.draft = '',
    this.typed = 0,
    this.sending = false,
    this.canRun = false,
    this.hint,
    this.runs = const [],
  });
  final String host, session, draft;

  /// The number of the typing that [draft] has.
  final int typed;

  /// A command is on its way to the host.
  final bool sending;
  final bool canRun;

  /// The line under the box.
  final String? hint;
  final List<CommandRun> runs;

  factory CommandPage.fromJson(Map<Object?, Object?> json) => CommandPage(
    host: json['host']! as String,
    session: json['session']! as String,
    draft: json['draft']! as String,
    typed: json['typed']! as int,
    sending: json['sending'] == true,
    canRun: json['canRun'] == true,
    hint: json['hint'] as String?,
    runs: [
      for (final run in json['runs']! as List<Object?>)
        CommandRun.fromJson(run! as Map<Object?, Object?>),
    ],
  );
}

@immutable
class CommandsState {
  const CommandsState({
    this.hosts = const {},
    this.question,
    this.answer,
    this.page,
  });
  final Map<String, CommandSwitch> hosts;
  final CommandQuestion? question;
  final CommandAnswer? answer;
  final CommandPage? page;

  factory CommandsState.fromJson(Map<Object?, Object?> json) => CommandsState(
    hosts: {
      for (final MapEntry(:key, :value)
          in (json['hosts']! as Map<Object?, Object?>).entries)
        key! as String: CommandSwitch.fromJson(value! as Map<Object?, Object?>),
    },
    question: switch (json['question']) {
      final Map<Object?, Object?> question => (
        host: question['host']! as String,
        id: question['id']! as String,
        text: question['text'] as String?,
        length: question['length'] as String?,
        confirming: question['confirming'] == true,
      ),
      _ => null,
    },
    answer: switch (json['answer']) {
      final Map<Object?, Object?> answer => (
        id: answer['id']! as String,
        sent: answer['sent'] == true,
        why: answer['why'] as String?,
      ),
      _ => null,
    },
    page: switch (json['page']) {
      final Map<Object?, Object?> page => CommandPage.fromJson(page),
      _ => null,
    },
  );
}

/// The phone's native side of the commands: it builds, signs and sends, and
/// has what the host says.
abstract interface class CommandLink {
  /// All of it, whenever something changes.
  Stream<CommandsState> get changes;

  /// [host]: its name.
  Future<void> show(AgentTarget target, String host);
  Future<void> hide(AgentTarget target);
  Future<void> type(AgentTarget target, String text, int number);

  /// Whether to run what is typed, or without [session] whether to turn
  /// commands on. The question comes with [changes] before this answers.
  Future<void> ask(String host, [String? session]);

  /// Whether to run a chat's `!` command. Why it can't go, or null: then the
  /// question came with [changes], or the command waits in the chat until its
  /// owner takes over the agent. [host] and [agent]: their names. [again]:
  /// the message that is tried once more.
  Future<String?> askInChat(
    AgentTarget target,
    String text, {
    required String host,
    required String agent,
    required bool files,
    String? again,
  });

  /// Asks for Face ID or the fingerprint. [host] and [chat]: their names.
  Future<void> confirm(
    CommandQuestion question, {
    required String host,
    required String chat,
  });
  Future<void> cancel(String host);
  Future<void> turnOff(String host);
  Future<void> stop(AgentTarget target, String run);

  /// The run's card is on the screen, so its output is fetched.
  Future<void> appeared(AgentTarget target, String run);

  /// The message box with a run in front of [before], and what goes as a file
  /// because it is too long for a message.
  Future<({String text, String? file, String name})?> message(
    AgentTarget target,
    String run,
    String before,
  );

  /// The command and its output, as in a terminal.
  Future<String?> text(AgentTarget target, String run);
}

class NativeCommandLink implements CommandLink {
  const NativeCommandLink();
  static const _methods = MethodChannel('build.agora.astation/mobile.v1');
  static const _events = EventChannel('build.agora.astation/commands.v1');

  Future<T?> _call<T>(
    String method,
    String host, [
    Map<String, Object?> more = const {},
  ]) => _methods.invokeMethod<T>(method, {'host': host, ...more});

  Future<T?> _of<T>(
    String method,
    AgentTarget target, [
    Map<String, Object?> more = const {},
  ]) => _call(method, target.host, {'session': target.session, ...more});

  @override
  Stream<CommandsState> get changes => _events.receiveBroadcastStream().map(
    (event) => CommandsState.fromJson(event as Map<Object?, Object?>),
  );
  @override
  Future<void> show(AgentTarget target, String host) =>
      _of('showCommands', target, {'name': host});
  @override
  Future<void> hide(AgentTarget target) => _of('hideCommands', target);
  @override
  Future<void> type(AgentTarget target, String text, int number) =>
      _of('typeCommand', target, {'text': text, 'number': number});
  @override
  Future<void> ask(String host, [String? session]) =>
      _call('askCommand', host, {'session': ?session});
  @override
  Future<String?> askInChat(
    AgentTarget target,
    String text, {
    required String host,
    required String agent,
    required bool files,
    String? again,
  }) => _of('askInChat', target, {
    'target': target.toJson(),
    'text': text,
    'name': host,
    'agent': agent,
    'files': files,
    'again': ?again,
  });
  @override
  Future<void> confirm(
    CommandQuestion question, {
    required String host,
    required String chat,
  }) => _call('confirmCommand', question.host, {
    'question': question.id,
    'name': host,
    'chat': chat,
  });
  @override
  Future<void> cancel(String host) => _call('cancelCommand', host);
  @override
  Future<void> turnOff(String host) => _call('turnCommandsOff', host);
  @override
  Future<void> stop(AgentTarget target, String run) =>
      _of('stopCommand', target, {'run': run});
  @override
  Future<void> appeared(AgentTarget target, String run) =>
      _of('commandAppeared', target, {'run': run});
  @override
  Future<({String text, String? file, String name})?> message(
    AgentTarget target,
    String run,
    String before,
  ) async {
    final message = await _of<Map<Object?, Object?>>('commandMessage', target, {
      'run': run,
      'before': before,
    });
    return message == null
        ? null
        : (
            text: message['text']! as String,
            file: message['file'] as String?,
            name: message['name']! as String,
          );
  }

  @override
  Future<String?> text(AgentTarget target, String run) =>
      _of('commandText', target, {'run': run});
}

/// Shell commands on the hosts: each host's switch, and the CMD tab that is
/// open. All of it is the native side's, and none of it is saved.
class Commands extends ChangeNotifier {
  Commands(this._controller) {
    _changes = _link.changes.listen(_changed, onError: (_) {});
  }
  final WorkspaceController _controller;
  CommandLink get _link => _controller.gateway.commands;
  late final StreamSubscription<CommandsState> _changes;

  /// By host. It has listeners of its own, because output comes often.
  final switches = ValueNotifier<Map<String, CommandSwitch>>(const {});
  CommandSwitch of(String host) =>
      switches.value[host] ?? const CommandSwitch();
  bool offered(AgentTarget target) => of(target.host).on == true;

  /// What begins with `!` in [target]'s message box runs in its agent.
  bool runsInChat(AgentTarget target) =>
      offered(target) && of(target.host).ready;

  CommandQuestion? question;
  CommandAnswer? _answer;
  bool _isAskingInChat = false;

  /// Null until the open tab is there.
  CommandPage? page;

  /// Of the open tab's runs.
  CommandOutput? output(String run) => _outputs[run];
  final _outputs = <String, CommandOutput>{};

  /// What stands in the box, null while newer typing is on its way.
  String? get draft => page?.typed == _typed ? page?.draft : null;
  int _typed = 0;

  AgentTarget? _target;
  Object? _shownBy;

  /// [target]'s tab is on the screen, until [by] hides it.
  void show(AgentTarget target, {required Object by}) {
    if (_target != target) page = null;
    _target = target;
    _shownBy = by;
    _typed = 0;
    _outputs.clear();
    _tell(_link.show(target, _controller.hostName(target.host)));
  }

  void hide({required Object by}) {
    final target = _target;
    if (_shownBy != by || target == null) return;
    _target = _shownBy = null;
    _tell(_link.hide(target));
  }

  void type(String text) {
    if (_target case final target?) {
      _tell(_link.type(target, text, ++_typed));
    }
  }

  /// Whether to run what is in the box, or without [target] whether to turn
  /// commands on. Null: no question came, and the page says why.
  Future<CommandQuestion?> ask(String host, [AgentTarget? target]) async {
    await _told(_link.ask(host, target?.session));
    return question?.host == host ? question : null;
  }

  void confirm(CommandQuestion asked, {AgentTarget? target}) => _tell(
    _link.confirm(
      asked,
      host: _controller.hostName(asked.host),
      chat: _controller.agent(target)?.name ?? '',
    ),
  );

  /// Runs a `!` command in [target]'s agent, once the owner says yes in
  /// [confirm]. [files]: some are in the box with it.
  Future<({bool sent, String? why})> runInChat(
    AgentTarget target,
    String text, {
    required Future<void> Function(CommandQuestion asked) confirm,
    bool files = false,
    String? again,
  }) async {
    const failed = (sent: false, why: 'This didn’t work. Try again.');
    if (_isAskingInChat) return (sent: false, why: null);
    _isAskingInChat = true;
    try {
      final why = await _link.askInChat(
        target,
        text,
        host: _controller.hostName(target.host),
        agent: providerName(_controller.agent(target)?.provider ?? ''),
        files: files,
        again: again,
      );
      if (why != null) return (sent: false, why: why);
      final asked = question;
      // Another device controls the agent, so the command waits in the chat
      // until its owner takes over.
      if (asked == null) return (sent: true, why: null);
      await confirm(asked);
      return switch (_answer) {
        (:final id, :final sent, :final why) when id == asked.id => (
          sent: sent,
          why: why,
        ),
        _ => failed,
      };
    } on Exception catch (_) {
      return failed;
    } finally {
      _isAskingInChat = false;
    }
  }

  void cancel(CommandQuestion asked) {
    if (question?.id == asked.id) _tell(_link.cancel(asked.host));
  }

  void turnOff(String host) => _tell(_link.turnOff(host));

  void stop(String run) => _ofRun(run, _link.stop);
  void appeared(String run) => _ofRun(run, _link.appeared);
  void _ofRun(String run, Future<void> Function(AgentTarget, String) call) {
    if (_target case final target?) _tell(call(target, run));
  }

  Future<String?> text(AgentTarget target, String run) =>
      _link.text(target, run).catchError((_) => null);

  /// Opens the chat with a run in front of what is in its box. A long output
  /// goes as a file. If that can't be added, the box stays as it is and the
  /// chat says why.
  void sendToAgent(AgentTarget target, String run) =>
      _tell(_sendToAgent(target, run));
  Future<void> _sendToAgent(AgentTarget target, String run) async {
    final message = await _link.message(target, run, _controller.draft(target));
    if (message == null) return;
    final (:text, :file, :name) = message;
    if (file == null ||
        await _controller.addMadeFile(target, name, () => utf8.encode(file)) !=
            null) {
      _controller.fillBox(target, text);
    }
    _controller.openChatTab(target, ChatTab.chat);
  }

  /// Another device's name, where this phone has one.
  String? deviceName(String id) {
    final state = _controller.snapshot;
    if (state == null || id == state.deviceId) return null;
    for (final device in state.trustedDevices) {
      if (device.device == id && device.name.isNotEmpty) return device.name;
    }
    return null;
  }

  void _changed(CommandsState next) {
    final before = switches.value;
    question = next.question;
    _answer = next.answer;
    final page = next.page;
    if (page == null) {
      this.page = null;
      _outputs.clear();
    } else if (page.host == _target?.host && page.session == _target?.session) {
      this.page = page;
      for (final run in page.runs) {
        if (run.output case final output?) _outputs[run.id] = output;
      }
      final known = {for (final run in page.runs) run.id};
      _outputs.removeWhere((id, _) => !known.contains(id));
    }
    if (!mapEquals(before, next.hosts)) switches.value = next.hosts;
    for (final MapEntry(key: host, :value) in before.entries) {
      if (value.on == true && of(host).on != true) {
        _controller.leaveCommands(host);
      }
    }
    notifyListeners();
  }

  void _tell(Future<void> message) => unawaited(_told(message));
  Future<void> _told(Future<void> message) => message.catchError((_) {});

  @override
  void dispose() {
    unawaited(_changes.cancel());
    switches.dispose();
    super.dispose();
  }
}
