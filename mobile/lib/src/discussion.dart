import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'agent_auth.dart';
import 'canvas.dart';
import 'canvas_blocks.dart';
import 'canvas_painting.dart';
import 'controller.dart';
import 'earlier_talks.dart';
import 'gateway.dart';
import 'models.dart';
import 'shared_canvas.dart';

/// What the panel of a discussion shows.
enum TalkPage {
  /// Whether the Station has a voice.
  checking,

  /// The owner is asked once per repo.
  ask,
  refused,
  talk,
}

/// "Real-time discussion": the owner talks with the voice AI about one agent's
/// chat, one at a time. The phone's native side carries it; this has its panel
/// and says when a small bar stands in its place.
class Discussion extends ChangeNotifier {
  Discussion(this._controller);
  final WorkspaceController _controller;
  AstationGateway get _gateway => _controller.gateway;

  /// Null while there is no panel.
  TalkPage? page;

  /// The chat it is about, null until its repo was asked for.
  TalkAbout? about;

  /// What the panel calls the agent: Claude.
  String get agent => about?.agent ?? '';

  /// Of [TalkPage.talk], null until it has begun.
  TalkState? state;

  /// Why it can't start.
  String refusal = '';

  /// From "Allow and start", or the tap, to the end. It has listeners of its
  /// own because words come often.
  final running = ValueNotifier(false);

  bool isAbout(AgentTarget target) => running.value && _target == target;

  /// The panel is on the screen.
  bool get shown => _shown;
  bool _shown = false;

  /// Nothing shows of it but the sound wave, which brings it back.
  bool get hidden => _hidden;
  bool _hidden = false;

  /// The small bar stands for it. One that ended by itself waits there with
  /// its reason.
  final small = ValueNotifier(false);

  /// Whose chat it is about.
  AgentTarget? get target => _target;
  AgentTarget? _target;

  /// What the owner allows at the start.
  String _place = '';

  /// The chat's canvas, while everybody draws on it.
  late final shared = SharedCanvas(
    () => _gateway.canvasWire(),
    now: _controller.now,
  );

  /// How high a new canvas is on this phone.
  double paper = 0;

  /// The chats it can go to, the newest first.
  List<AgentSummary> get others => [
    for (final agent in _openable)
      if (agent.target != _target) agent,
  ];
  Iterable<AgentSummary> get _openable =>
      _controller.recentAgents.where((agent) => agent.canOpenChat);

  /// Those the phone's native side knows.
  Set<TalkAgent> _told = {};

  /// The chats it went to.
  final _abouts = <AgentTarget, TalkAbout>{};

  /// The rounds of earlier discussions the owner loaded into this one.
  LoadedRounds? loaded;

  /// Those the chat has and that aren't loaded.
  bool get canLoad => loaded == null && _earlier.isNotEmpty;
  Iterable<KeptTalk> get _earlier => _target == null
      ? const []
      : _controller.earlier
            .talks(_target!)
            .where((talk) => talk.startedAt != state?.startedAt);

  /// The chats it was about, which each keep it, and the lines they have.
  final _chats = <AgentTarget>{};
  String _kept = '';
  Timer? _keeping;

  /// The chat that opens under the panel, until the discussion is about it.
  bool isOpening(AgentTarget target) => _opening == target;
  AgentTarget? _opening;
  // Only the newest opening counts.
  int _opens = 0;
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
    _leave();
    final run = ++_run;
    _target = target;
    if (_controller.session.running.value) {
      return _refuse('End your session first.');
    }
    // One that is over may still have its small bar.
    _controller.session.dismiss();
    page = TalkPage.checking;
    notifyListeners();
    final (about, place) = await _read(agent);
    if (run != _run) return;
    this.about = about;
    _place = place;
    final allowed = await _controller.earlier.mayTalkAbout(place);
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

  /// Its chat, and what the owner allows: the repo, or only this chat when the
  /// repo isn't known.
  Future<(TalkAbout, String)> _read(AgentSummary agent) async {
    final host = agent.target.host;
    String? repo;
    try {
      repo = await _gateway.talkRepo(host, agent.name);
    } catch (_) {}
    return (
      (
        agent: providerName(agent.provider),
        chat: agent.name,
        repo: repo ?? agent.name,
        host: _controller.hostName(host),
      ),
      repo ?? agent.target.session,
    );
  }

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
      await _spread(target);
      if (run != _run) return;
      _changes ??= _gateway.talk.listen(_changed, onError: (_) {});
      _told = _agents;
      _controller.addListener(_tellAgents);
      await _gateway.startTalk(
        _controller.snapshot!.context,
        run,
        target,
        about!,
        agents: [..._told],
        asks: _Asks(_controller),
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
    // One that needs the owner isn't hidden, nor one that shows their screen.
    if (next.sharesScreen ||
        next.waiting.difference(state?.waiting ?? const {}).isNotEmpty) {
      _hidden = false;
    }
    state = next;
    if (next.phase == TalkPhase.over) {
      _stopped();
      // The owner ended it. Any other end stays, with its reason.
      if (next.why.isEmpty) return _leave();
    } else if (next.target case final target?) {
      if (target != _target) {
        _target = target;
        about = _abouts[target] ?? about;
      }
      if (_opening == target) _opening = null;
      // Small, the owner can be anywhere.
      if (_opening == null && _shown) _back();
    }
    if (next.canvas case final place?
        when running.value && place.keeper == place.uid) {
      shared.draw(place, _controller.earlier.canvas(_target!));
    } else {
      shared.end();
    }
    if (running.value) {
      _chats.add(_target!);
      _keeping ??= Timer(const Duration(seconds: 10), _keep);
    }
    notifyListeners();
  }

  /// Keeps what was said so far, so that a crash loses little.
  void _keep({bool isOver = false}) {
    _keeping?.cancel();
    _keeping = null;
    final state = this.state;
    if (state == null) return;
    final talk = KeptTalk.of(state, agent, _controller.now());
    if (talk == null) return;
    final lines = jsonEncode(talk.toJson()['lines']);
    if (lines == _kept && !isOver) return;
    _kept = lines;
    _controller.earlier.keepTalk(_chats, talk);
  }

  /// The newest rounds of the chat's earlier discussions, then older ones.
  void load() {
    if (state?.phase != TalkPhase.on) return;
    if (loaded case final loaded?) {
      if (loaded.isAll) return;
      loaded.more();
    } else {
      loaded = LoadedRounds(_earlier);
    }
    _tell(
      _gateway.rememberTalk([for (final round in loaded!.rounds) round.said]),
    );
    notifyListeners();
  }

  /// The canvas of [target] as it was kept, or an empty one as high as here.
  Future<void> _spread(AgentTarget target) async {
    await _controller.earlier.read(target);
    final canvas = _controller.earlier.canvas(target);
    if (canvas.isBlank) canvas.height = paper;
  }

  /// "Claude on Genie".
  String aboutOf(AgentSummary agent) =>
      '${providerName(agent.provider)} on '
      '${_controller.hostName(agent.target.host)}';

  Set<TalkAgent> get _agents => {
    for (final agent in _openable)
      (target: agent.target, chat: agent.name, about: aboutOf(agent)),
  };

  void _tellAgents() {
    final agents = _agents;
    if (setEquals(agents, _told)) return;
    _told = agents;
    _tell(_gateway.tellTalkAgents([...agents]));
    notifyListeners();
  }

  /// The owner chose another chat.
  void switchTo(AgentTarget target) => _tell(_gateway.switchTalk(target));

  /// Whether the voice AI may read the chat it asks for.
  void allowChat(bool allowed) => _tell(_gateway.allowTalkChat(allowed));

  /// Shows the chat of [target] under the panel.
  Future<TalkAbout?> _show(AgentTarget target, bool allowed) async {
    final open = ++_opens, agent = _controller.agent(target);
    TalkAbout? about;
    try {
      about = agent == null || !running.value
          ? throw const _NotOpened()
          : await _opened(
              agent,
              allowed,
              open,
            ).timeout(const Duration(seconds: 20));
      return about;
      // ignore: avoid_catches_without_on_clauses
    } catch (_) {
      final chat = agent?.name ?? 'The chat';
      throw GatewayFailure(
        'not_opened',
        _controller.foreground
            ? '$chat couldn’t be opened. Try again.'
            : 'Open Astation to switch to $chat.',
      );
    } finally {
      if (about == null && open == _opens) {
        final opened = _opening != null;
        _opens++;
        _opening = null;
        if (opened) _back();
      }
    }
  }

  Future<TalkAbout?> _opened(AgentSummary agent, bool allowed, int open) async {
    final target = agent.target, earlier = _controller.earlier, run = _run;
    void check() {
      if (open != _opens) throw const _NotOpened();
    }

    final (about, place) = await _read(agent);
    // The owner's yes also counts when another switch came after it.
    if (allowed && run == _run) earlier.allowTalkAbout(place);
    check();
    if (!allowed && !await earlier.mayTalkAbout(place)) return null;
    check();
    _opening = target;
    await _controller.showTalked(target);
    check();
    await _spread(target);
    check();
    await _loaded(target, open);
    check();
    _abouts[target] = about;
    // Where back goes to.
    _controller.tab = WorkspaceTab.chats;
    return about;
  }

  /// The chat has been read.
  Future<void> _loaded(AgentTarget target, int open) async {
    final done = Completer<void>();
    void look() {
      if (done.isCompleted) return;
      final chat = _controller.conversation(target);
      if (open != _opens ||
          _controller.agent(target)?.canOpenChat != true ||
          chat?.canRetryChat == true) {
        done.completeError(const _NotOpened());
      } else if (chat != null && !chat.loading) {
        done.complete();
      }
    }

    _controller.addListener(look);
    look();
    try {
      await done.future;
    } finally {
      _controller.removeListener(look);
    }
  }

  /// Shows the chat it is about, when another one was opened in vain or the
  /// owner left it.
  void _back() {
    final target = _target;
    if (target == null ||
        _controller.selected == target ||
        !_controller.hasChat(target)) {
      return;
    }
    _tell(
      _controller.showTalked(target).catchError((_) {
        if (_controller.selected == target) _controller.closeConversation();
      }),
    );
  }

  void _refuse(String why) {
    _stopped();
    page = TalkPage.refused;
    refusal = why;
    notifyListeners();
  }

  /// The microphone is open.
  bool get isLive => state?.phase == TalkPhase.on && state?.muted != true;

  void mute() => _tell(_gateway.muteTalk(state?.muted != true));
  void sendCard() => _tell(_gateway.sendTalkCard());
  void editCard([String? text]) => _tell(_gateway.editTalkCard(text));
  void dropCard() => _tell(_gateway.dropTalkCard());
  void leaveOutCanvas() => _tell(_gateway.leaveOutTalkCanvas());

  /// The owner opened the canvas of [target]'s chat, or draws on it.
  void usesCanvas(AgentTarget target) {
    if (isAbout(target)) _tell(_gateway.useTalkCanvas());
  }

  void addPeople() => _tell(_gateway.addTalkPeople());
  void turnLinkOff() => _tell(_gateway.turnTalkLinkOff());
  void takeOut(TalkGuest guest) => _tell(_gateway.takeOutOfTalk(guest.id));

  /// The voice AI hears this guest, null for the owner.
  void letHear(int? guest) => _tell(_gateway.hearInTalk(guest));
  void notNow(int guest) => _tell(_gateway.refuseTalkWish(guest));
  void bringVoiceAIBack() => _tell(_gateway.bringVoiceAIBack());
  void shareScreen() => _tell(_gateway.shareTalkScreen());
  void stopScreen() => _tell(_gateway.stopTalkScreen());
  void drawTogether() => _tell(_gateway.drawTogether());
  void drawAlone() => _tell(_gateway.drawAlone());
  void shareLink(String link) => _tell(_gateway.share(link));

  /// Ends it and closes its panel.
  void close() {
    if (page == null) return;
    if (running.value) _tell(_gateway.endTalk());
    _leave();
  }

  /// Its panel opens, over the chat it is about.
  void show() {
    _shown = true;
    _hidden = false;
    _back();
    notifyListeners();
  }

  /// "Make it small", or another chat opens. There is nothing to keep before
  /// it runs.
  void shrink() {
    if (!_shown) return;
    _shown = false;
    running.value ? notifyListeners() : _leave();
  }

  /// The small bar's dash, or the panel was pulled down. While the others see
  /// the screen, the bar stays and says so.
  void hide() {
    _hidden = running.value && state?.sharesScreen != true;
    _shown = false;
    running.value ? notifyListeners() : _leave();
  }

  void _leave() {
    if (page == null) return;
    _run++;
    _stopped();
    page = null;
    state = null;
    _shown = false;
    loaded = null;
    _abouts.clear();
    notifyListeners();
  }

  void _stopped() {
    if (!running.value) return;
    running.value = false;
    _hidden = false;
    shared.end();
    _keep(isOver: true);
    _chats.clear();
    _kept = '';
    _controller.removeListener(_tellAgents);
    _opens++;
    _opening = null;
    _keepAwake(false);
  }

  void _keepAwake(bool on) => _tell(_gateway.keepAwake(this, on));
  void _tell(Future<void> message) => unawaited(message.catchError((_) {}));

  @override
  void notifyListeners() {
    if (_disposed) return;
    small.value =
        !_shown &&
        !_hidden &&
        (page == TalkPage.talk || page == TalkPage.refused);
    super.notifyListeners();
  }

  @override
  void dispose() {
    close();
    _disposed = true;
    unawaited(_changes?.cancel());
    running.dispose();
    small.dispose();
    shared.dispose();
    super.dispose();
  }
}

class _NotOpened implements Exception {
  const _NotOpened();
}

class _Asks implements TalkAsks {
  const _Asks(this._controller);
  final WorkspaceController _controller;

  @override
  TalkCanvas canvas(AgentTarget target) => _Canvas(_controller, target);
  @override
  Future<TalkAbout?> open(AgentTarget target, {required bool allowed}) =>
      _controller.talk._show(target, allowed);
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

  /// Only of what the list doesn't say: a person's pen. The voice AI waits, so
  /// it goes without one that takes long.
  static Future<String?> _picture(ChatCanvas canvas) async {
    if (!canvas.things.any(
      (thing) => thing.kind == ThingKind.line && !thing.by.isAI,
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
