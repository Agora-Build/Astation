import 'dart:async';

import 'package:flutter/foundation.dart';

import 'canvas.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'shared_canvas.dart';

/// What the page of a session shows.
enum SessionPage {
  /// The Portal is asked whether the account has one open.
  looking,
  there,
  refused,

  /// [OpenSession.link] and the name are filled in.
  join,
  session,
}

enum SessionStage { faces, canvas, screen }

/// The session this phone is in: people who talk, see a screen and draw. It is
/// the user's own without an agent, or somebody else's. One at a time. The Mac
/// has the same.
class OpenSession extends ChangeNotifier {
  OpenSession(this._controller);
  final WorkspaceController _controller;
  AstationGateway get _gateway => _controller.gateway;

  /// Null while there is none.
  SessionPage? page;
  SessionStage stage = SessionStage.faces;

  /// Of [SessionPage.there].
  FoundSession? found;

  /// Of [SessionPage.refused].
  String refusal = '';

  /// Of [SessionPage.session], null until it has begun.
  SessionState? state;

  // The form.
  String link = '', name = '';
  bool hasMicrophone = true;

  /// Why the form's couldn't go in.
  String? problem;

  /// Why something wasn't done. It goes by itself.
  String? notice;
  Timer? _forgetting;

  /// From its start to its end. It has listeners of its own because those who
  /// speak change often.
  final running = ValueNotifier(false);

  /// The small bar stands for it. One that ended by itself waits there with
  /// its reason.
  final small = ValueNotifier(false);

  /// Its page is on the screen.
  bool get shown => _shown;
  bool _shown = false;

  bool get isOn => state?.phase == SessionPhase.on;

  /// Null while nobody can draw.
  ChatCanvas? get canvas => _canvas;
  ChatCanvas? _canvas;
  late final shared = SharedCanvas(
    () => _gateway.canvasWire(),
    now: _controller.now,
  );

  /// How high a new canvas is on this phone.
  double paper = 0;

  /// Puts what a finger draws or the keyboard types on the canvas. The canvas
  /// has it while it shows.
  VoidCallback? finishDrawing;

  // Bumped whenever the page closes, so that late answers are dropped. Also the
  // session's number.
  int _run = 0;
  bool _isGuest = false, _hadScreen = false;

  /// The session whose canvas is read right now.
  int? _reading;
  StreamSubscription<SessionState>? _changes;
  bool _disposed = false;

  // In.

  /// "New Session". One that runs stays.
  Future<void> start() async {
    if (running.value) return;
    await _ask((run) async {
      final found = await _gateway.findSession();
      if (run != _run) return;
      if (found == null) return _startNew(run);
      if (found.voiceAI) {
        return _refuse(
          'You already have a session or a discussion with other people. End '
          'it there, or try again in 5 minutes.',
        );
      }
      this.found = found;
      page = SessionPage.there;
      notifyListeners();
    });
  }

  /// The one that is open, on this phone too.
  Future<void> goIn() async {
    final session = found!.session;
    await _ask((run) => _begin(run, SessionDoor.open(session)));
  }

  Future<void> endAndStartNew() async {
    final session = found!.session;
    await _ask((run) async {
      await _gateway.endFoundSession(session);
      if (run == _run) await _startNew(run);
    });
  }

  Future<void> _startNew(int run) => _begin(run, const SessionDoor.start());

  /// Goes on with [work], unless the page is closed meanwhile.
  Future<void> _ask(Future<void> Function(int run) work) async {
    final run = ++_run;
    if (_controller.talk.running.value) return _refuse(_discussionFirst);
    page = SessionPage.looking;
    notifyListeners();
    try {
      await work(run);
    } on GatewayFailure catch (failure) {
      if (run == _run) _refuse(failure.message);
    }
  }

  static const _discussionFirst = 'End your real-time discussion first.';

  void _refuse(String why) {
    page = SessionPage.refused;
    refusal = why;
    notifyListeners();
  }

  static const longestName = 40;

  /// "Join Session…", or a [link] to one was opened. It doesn't join yet.
  Future<void> join([String? link]) async {
    if (running.value) {
      if (link != null) {
        _say(
          'You’re in a session already. Leave it first, then open the link '
          'again.',
        );
      }
      return;
    }
    final run = ++_run;
    this.link = link ?? this.link;
    problem = null;
    page = SessionPage.join;
    notifyListeners();
    if (name.isNotEmpty) return;
    String? last;
    try {
      last = await _gateway.sessionName();
    } on GatewayFailure catch (_) {}
    if (run != _run || name.isNotEmpty) return;
    name = last ?? _controller.snapshot?.account?.name ?? '';
    notifyListeners();
  }

  String? get token => tokenIn(link);

  /// The secret part of [link], which may be that part alone.
  static String? tokenIn(String link) {
    final text = link.trim();
    final token = text.contains('/stoa/j/')
        ? text.split('/stoa/j/')[1].split(RegExp('[/?#]')).first
        : text;
    return RegExp(r'^[A-Za-z0-9_-]{8,200}$').hasMatch(token) ? token : null;
  }

  String get shortName =>
      String.fromCharCodes(name.trim().runes.take(longestName));

  /// The form has all it needs.
  bool get isWhole => token != null && shortName.isNotEmpty;

  void fill({String? link, String? name, bool? hasMicrophone}) {
    this.link = link ?? this.link;
    this.name = name ?? this.name;
    this.hasMicrophone = hasMicrophone ?? this.hasMicrophone;
    notifyListeners();
  }

  /// The form's button.
  Future<void> joinIt() async {
    if (!isWhole || running.value) return;
    problem = _controller.talk.running.value ? _discussionFirst : null;
    if (problem != null) return notifyListeners();
    await _begin(
      ++_run,
      SessionDoor.join(token!, shortName),
      muted: !hasMicrophone,
      isGuest: true,
    );
  }

  Future<void> _begin(
    int run,
    SessionDoor door, {
    bool muted = false,
    bool isGuest = false,
  }) async {
    void fail(String why) {
      if (run != _run) return;
      _stopped();
      if (!isGuest) return _refuse(why);
      problem = why;
      page = SessionPage.join;
      notifyListeners();
    }

    if (!_controller.foreground) {
      return fail('The session couldn’t start. Try again.');
    }
    // One that is over may still have its small bar.
    _controller.talk.close();
    _controller.readAloud.stop();
    _controller.voice.done();
    _canvas = null;
    _isGuest = isGuest;
    _hadScreen = false;
    state = null;
    stage = SessionStage.faces;
    page = SessionPage.session;
    running.value = true;
    _keepAwake(true);
    notifyListeners();
    try {
      final quiet = muted || !await _mayListen();
      if (run != _run) return;
      _changes ??= _gateway.session.listen(_changed, onError: (_) {});
      await _gateway.startSession(run, door, muted: quiet);
    } catch (failure) {
      fail(
        failure is GatewayFailure
            ? failure.message
            : 'The session couldn’t start. Try again.',
      );
    }
  }

  /// Without the microphone the user still hears the others.
  Future<bool> _mayListen() async {
    final run = _run;
    final may = await _gateway.speech.mayListen();
    if (!may && run == _run) {
      _say('Allow microphone access in Settings to talk.');
    }
    return may;
  }

  void _say(String words) {
    notice = words;
    notifyListeners();
    _forgetting?.cancel();
    _forgetting = Timer(const Duration(seconds: 8), () {
      notice = null;
      notifyListeners();
    });
  }

  // While it runs.

  void _changed(SessionState next) {
    if (next.id != _run || !running.value) return;
    state = next;
    if (next.phase == SessionPhase.over) return _ended(next);
    final hasScreen = next.screen != null || next.sharesScreen;
    if (hasScreen != _hadScreen) {
      _hadScreen = hasScreen;
      if (hasScreen) {
        _go(SessionStage.screen);
      } else if (stage == SessionStage.screen) {
        _go(SessionStage.faces);
      }
    }
    unawaited(_draw());
    notifyListeners();
  }

  /// Everybody draws from the start, unless the owner of a discussion draws
  /// alone.
  Future<void> _draw() async {
    final place = state?.canvas, run = _run;
    if (place == null) {
      if (_canvas == null) return;
      if (stage == SessionStage.canvas) _go(SessionStage.faces);
      shared.end();
      _canvas = null;
      return;
    }
    if (_canvas == null) {
      if (_reading == run) return;
      _reading = run;
      try {
        final canvas = await _spread();
        if (run != _run || !isOn) return;
        canvas.join(place.uid, isOwner: place.owners.contains(place.uid));
        _canvas = canvas;
      } finally {
        if (_reading == run) _reading = null;
      }
      await _draw();
      return notifyListeners();
    }
    shared.draw(place, _canvas!, canBeTaken: state!.hasVoiceAI);
  }

  /// As it was before this phone lost the connection, or an empty one.
  Future<ChatCanvas> _spread() async {
    if (_isGuest) return ChatCanvas(now: _controller.now);
    final chat = _chat;
    await _controller.earlier.read(chat);
    final canvas = _controller.earlier.canvas(chat);
    if (canvas.isBlank) canvas.height = paper;
    return canvas;
  }

  /// Where the user's own canvas is kept.
  AgentTarget get _chat => AgentTarget(
    account: _controller.snapshot?.account?.id ?? '',
    host: 'session',
    trustGeneration: 0,
    session: state!.session,
    processGeneration: '',
  );

  void _go(SessionStage stage) {
    finishDrawing?.call();
    this.stage = stage;
  }

  /// A button shows its stage, and pressed again the faces.
  void toggle(SessionStage stage) {
    _go(this.stage == stage ? SessionStage.faces : stage);
    notifyListeners();
  }

  Future<void> mute() async {
    final muted = state?.muted != true;
    if (muted || await _mayListen()) _act(SessionAct.mute(muted));
  }

  void ask(bool asks) => _act(SessionAct.ask(asks));
  void addPeople() => _act(SessionAct.addPeople);
  void turnLinkOff() => _act(SessionAct.turnLinkOff);
  void takeOut(SessionPerson person) => _act(SessionAct.takeOut(person.id));
  void shareScreen() => _act(SessionAct.shareScreen);
  void stopScreen() => _act(SessionAct.stopScreen);
  void shareLink(String link) => _tell(_gateway.share(link));

  // Out.

  /// What is asked before it ends, null when nothing is lost. The user's other
  /// device may be in it too, and go on.
  ({String title, String text, bool canLeave})? get question {
    final people = state?.people ?? const <SessionPerson>[];
    final drawn = _canvas?.isEmpty == false || _canvas?.held != null;
    if (!running.value || _isGuest || people.isEmpty && !drawn) return null;
    return (
      title: people.isEmpty
          ? 'End the session?'
          : 'End the session for everybody?',
      text: drawn
          ? 'The canvas goes away with it. You can save it as a picture first.'
          : '',
      canLeave: people.any((person) => person.isOwner),
    );
  }

  /// Ends it, or as a guest leaves it, and closes its page.
  void end() => _out(SessionAct.end);

  /// Only this phone. The others go on.
  void leave() => _out(SessionAct.leave);

  void _out(SessionAct act) {
    if (running.value) {
      _act(act);
      _forgetCanvas(isLost: false);
    }
    _leave();
  }

  /// Before the account goes. A guest's has nothing to do with it, and with
  /// another device of the user's in it, it goes on there.
  void accountLeaves() {
    if (_isGuest && page == SessionPage.session || page == SessionPage.join) {
      return;
    }
    final goesOn = state?.people.any((person) => person.isOwner) ?? false;
    goesOn ? leave() : end();
  }

  void _ended(SessionState last) {
    finishDrawing?.call();
    _forgetCanvas(isLost: last.isLost);
    // The user's own end needs no words.
    if (last.why.isEmpty) return _leave();
    _stopped();
    stage = SessionStage.faces;
    if (last.isGuest && last.session.isEmpty && _shown) {
      problem = last.why;
      page = SessionPage.join;
    }
    notifyListeners();
  }

  /// What is drawn can still be saved as a picture. One that lost its
  /// connection may go on, and this phone comes back with its canvas.
  void _forgetCanvas({required bool isLost}) {
    shared.end();
    final canvas = _canvas;
    if (canvas == null) return;
    _canvas = canvas.copy();
    if (!_isGuest && !isLost) _controller.earlier.ended(_chat);
  }

  void _leave() {
    if (page == null) return;
    _run++;
    _stopped();
    page = null;
    state = null;
    found = null;
    _canvas = null;
    stage = SessionStage.faces;
    notice = null;
    _forgetting?.cancel();
    _shown = false;
    notifyListeners();
  }

  void _stopped() {
    if (!running.value) return;
    running.value = false;
    _keepAwake(false);
  }

  // The page.

  void show() {
    if (_shown) return;
    _shown = true;
    notifyListeners();
  }

  /// "Make it small", or the page was closed. Before it runs there is nothing
  /// to keep.
  void shrink() {
    if (!_shown) return;
    finishDrawing?.call();
    _shown = false;
    running.value ? notifyListeners() : _leave();
  }

  /// Closes what stands there after one that is over.
  void dismiss() {
    if (!running.value) _leave();
  }

  void _act(SessionAct act) => _tell(_gateway.inSession(_run, act));
  void _keepAwake(bool on) => _tell(_gateway.keepAwake(this, on));
  void _tell(Future<void> message) => unawaited(message.catchError((_) {}));

  @override
  void notifyListeners() {
    if (_disposed) return;
    small.value = !_shown && page == SessionPage.session;
    super.notifyListeners();
  }

  @override
  void dispose() {
    end();
    _disposed = true;
    _forgetting?.cancel();
    unawaited(_changes?.cancel());
    running.dispose();
    small.dispose();
    shared.dispose();
    super.dispose();
  }
}
