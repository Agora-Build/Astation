import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'agent_auth.dart';
import 'canvas.dart';
import 'canvas_blocks.dart';
import 'canvas_painting.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';

/// What the panel of a discussion shows.
enum TalkPage {
  /// Whether the Station has a voice.
  checking,

  /// The owner is asked once per repo.
  ask,
  refused,
  talk,
}

/// "Real-time discussion": the owner talks with the voice AI about the open
/// chat, one at a time. The phone's native side carries it; this has its panel.
class Discussion extends ChangeNotifier {
  Discussion(this._controller);
  final WorkspaceController _controller;
  AstationGateway get _gateway => _controller.gateway;

  /// Null while there is no panel.
  TalkPage? page;

  /// What the panel calls the agent: Claude.
  String agent = '';

  /// Of [TalkPage.talk], null until it has begun.
  TalkState? state;

  /// Why it can't start.
  String refusal = '';

  /// From "Allow and start", or the tap, to the end. It has listeners of its
  /// own because words come often.
  final running = ValueNotifier(false);

  bool isAbout(AgentTarget target) => running.value && _target == target;

  /// The panel is on the screen. Swept down, the discussion goes on.
  bool shown = false;

  /// Why it ended while the panel was away.
  String? get endedUnseen => shown || running.value
      ? null
      : switch (page) {
          TalkPage.refused => refusal,
          TalkPage.talk => state?.why,
          _ => null,
        };

  /// Whose chat it is about.
  AgentTarget? get target => _target;
  AgentTarget? _target;
  String _chat = '';
  String? _repo;
  // Bumped whenever the panel closes, so that late answers are dropped. Also
  // the discussion's number.
  int _run = 0;
  StreamSubscription<TalkState>? _changes;
  bool _disposed = false;

  /// The sound wave was tapped.
  Future<void> open(AgentTarget target) async {
    final agent = _controller.agent(target);
    if (running.value || agent == null || !_controller.canOperate(target)) {
      return;
    }
    final run = ++_run;
    _target = target;
    this.agent = providerName(agent.provider);
    _chat = agent.name;
    page = TalkPage.checking;
    notifyListeners();
    String? repo;
    try {
      repo = await _gateway.talkRepo(target.host, agent.name);
    } catch (_) {}
    if (run != _run) return;
    _repo = repo;
    final allowed = await _controller.earlier.mayTalkAbout(_place);
    if (run != _run) return;
    if (allowed) return _start();
    try {
      final offered = await _gateway.offersTalk(_controller.snapshot!.context);
      if (run != _run) return;
      if (!offered) return _refuse('Voice isn’t set up on your Station yet.');
      page = TalkPage.ask;
      notifyListeners();
    } on GatewayFailure catch (failure) {
      if (run == _run) _refuse(failure.message);
    }
  }

  /// What the owner allows: the repo, or only this chat when the repo isn't
  /// known.
  String get _place => _repo ?? _target!.session;

  void allow() {
    if (page != TalkPage.ask) return;
    _controller.earlier.allowTalkAbout(_place);
    unawaited(_start());
  }

  Future<void> _start() async {
    if (!_controller.foreground) {
      return _refuse('The discussion couldn’t start. Try again.');
    }
    final run = _run, target = _target!;
    final canvas = _Canvas(_controller, target);
    page = TalkPage.talk;
    running.value = true;
    _controller.readAloud.stop();
    _keepAwake(true);
    notifyListeners();
    try {
      if (!await _gateway.speech.mayListen()) {
        if (run != _run) return;
        return _refuse(
          'Allow microphone access in Settings to start a discussion.',
        );
      }
      if (run != _run) return;
      // What was kept is on the canvas before anything is drawn there.
      await _controller.earlier.read(target);
      if (run != _run) return;
      _changes ??= _gateway.talk.listen(_changed, onError: (_) {});
      await _gateway.startTalk(
        _controller.snapshot!.context,
        run,
        target,
        (
          agent: agent,
          chat: _chat,
          repo: _repo ?? _chat,
          host: _controller.hostName(target.host),
        ),
        canvas: canvas,
        language: WorkspaceController.language,
      );
    } on GatewayFailure catch (failure) {
      if (run == _run) _refuse(failure.message);
    } catch (_) {
      if (run == _run) _refuse('This phone couldn’t listen. Try again.');
    }
  }

  void _changed(TalkState next) {
    if (next.id != _run || page != TalkPage.talk) return;
    state = next;
    if (next.phase == TalkPhase.over) {
      _stopped();
      // The owner ended it. Any other end stays, with its reason.
      if (next.why.isEmpty) return _leave();
    }
    notifyListeners();
  }

  void _refuse(String why) {
    _stopped();
    page = TalkPage.refused;
    refusal = why;
    notifyListeners();
  }

  void mute() => _tell(_gateway.muteTalk(state?.muted != true));
  void sendCard() => _tell(_gateway.sendTalkCard());
  void editCard([String? text]) => _tell(_gateway.editTalkCard(text));
  void dropCard() => _tell(_gateway.dropTalkCard());
  void leaveOutCanvas() => _tell(_gateway.leaveOutTalkCanvas());

  /// The owner opened the canvas of [target]'s chat, or draws on it.
  void usesCanvas(AgentTarget target) {
    if (isAbout(target)) _tell(_gateway.useTalkCanvas());
  }

  /// Ends it and closes its panel.
  void close() {
    if (page == null) return;
    if (running.value) _tell(_gateway.endTalk());
    _leave();
  }

  /// The panel was swept down.
  void hide() {
    shown = false;
    if (!running.value) _leave();
  }

  void _leave() {
    if (page == null) return;
    _run++;
    _stopped();
    page = null;
    state = null;
    notifyListeners();
  }

  void _stopped() {
    if (!running.value) return;
    running.value = false;
    _keepAwake(false);
  }

  void _keepAwake(bool on) => _tell(_gateway.keepAwake(this, on));
  void _tell(Future<void> message) => unawaited(message.catchError((_) {}));

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    close();
    _disposed = true;
    unawaited(_changes?.cancel());
    running.dispose();
    super.dispose();
  }
}

class _Canvas implements TalkCanvas {
  _Canvas(this._controller, this._target);
  final WorkspaceController _controller;
  final AgentTarget _target;
  ChatCanvas get _canvas => _controller.earlier.canvas(_target);

  @override
  Future<String> see() async {
    final canvas = _canvas, seen = canvas.seenByVoice();
    return jsonEncode({...seen, 'picture': ?await _picture(canvas)});
  }

  /// Only of what the list doesn't say: the owner's pen. The voice AI waits, so
  /// it goes without one that takes long.
  static Future<String?> _picture(ChatCanvas canvas) async {
    if (!canvas.things.any(
      (thing) => thing.kind == ThingKind.line && thing.by == Author.owner,
    )) {
      return null;
    }
    try {
      for (final wide in const [800.0, 400.0]) {
        final picture = base64Encode(
          await canvas.picture(wide).timeout(const Duration(milliseconds: 400)),
        );
        if (picture.length <= 160000) return picture;
      }
      // A phone that shows another app may not paint.
      // ignore: avoid_catches_without_on_clauses
    } catch (_) {}
    return null;
  }

  @override
  void draw(String changes) =>
      _canvas.drawForVoice(jsonDecode(changes) as List<Object?>);

  @override
  ({int drawn, int out}) finish() => _canvas.endForVoice();

  @override
  Future<List<String>> files() async {
    final canvas = _canvas;
    final Uint8List picture;
    try {
      picture = await canvas.picture().timeout(const Duration(seconds: 5));
      // ignore: avoid_catches_without_on_clauses
    } catch (_) {
      throw const GatewayFailure('canvas', 'Open Astation to send the canvas.');
    }
    final files = await _controller.makeFiles({
      canvasPicture: picture,
      canvasList: canvas.file,
    });
    canvas
      ..sentAs(files)
      ..went();
    return [for (final file in files) file.id];
  }
}
