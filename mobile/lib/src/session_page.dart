import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide Ink;

import 'canvas.dart';
import 'canvas_blocks.dart';
import 'canvas_painting.dart';
import 'canvas_page.dart';
import 'controller.dart';
import 'gateway.dart' show GatewayFailure;
import 'line_icon.dart';
import 'models.dart';
import 'note.dart';
import 'reveal.dart';
import 'session.dart';
import 'shared_canvas.dart';
import 'talk.dart';
import 'theme.dart';

/// Starts one, if the account has none. The one that runs comes back instead.
Future<void> newSession(BuildContext context, WorkspaceController controller) {
  unawaited(controller.session.start());
  return showSession(context, controller);
}

/// The form for somebody else's, with its [link].
Future<void> joinSession(
  BuildContext context,
  WorkspaceController controller, [
  String? link,
]) {
  unawaited(controller.session.join(link));
  return showSession(context, controller);
}

/// The page of the session, over everything else. It stays there until the
/// session is made small or is over.
Future<void> showSession(
  BuildContext context,
  WorkspaceController controller,
) async {
  final session = controller.session;
  if (session.page == null || session.shown) return;
  // Everybody may draw before the canvas is opened here.
  session.paper = _paperHeight(context);
  session.show();
  await Navigator.push(
    context,
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => _SessionPage(controller),
    ),
  );
  if (session.shown) session.shrink();
}

/// Ends the session, or as a guest leaves it.
RoundButton endButton(
  BuildContext context,
  OpenSession session, {
  bool small = false,
  bool named = false,
}) => RoundButton(
  !session.running.value
      ? 'Close'
      : session.state?.isGuest == true
      ? 'Leave'
      : 'End',
  () => unawaited(_end(context, session)),
  icon: Icons.close_rounded,
  isRed: session.running.value,
  small: small,
  named: named,
);

/// Asks first when something would be lost.
Future<void> _end(BuildContext context, OpenSession session) async {
  session.finishDrawing?.call();
  final question = session.question;
  if (question == null) return session.end();
  final act = await showDialog<VoidCallback>(
    context: context,
    builder: (context) => AlertDialog(
      backgroundColor: AppColors.surface,
      scrollable: true,
      title: Text(
        question.title,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
      ),
      content: question.text.isEmpty
          ? null
          : Text(
              question.text,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 15, color: AppColors.muted),
            ),
      actionsOverflowButtonSpacing: 4,
      actions: [
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: () => Navigator.pop(context, session.end),
            style: FilledButton.styleFrom(backgroundColor: RoundButton.red),
            child: const Text('End Session'),
          ),
        ),
        if (question.canLeave)
          SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              onPressed: () => Navigator.pop(context, session.leave),
              child: const Text('Leave on This Phone Only'),
            ),
          ),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ),
      ],
    ),
  );
  act?.call();
}

// The sizes of what stands around the canvas.
const _headHeight = 56.0, _peopleHeight = 48.0, _toolsHeight = 90.0;
const _leftWidth = 54.0;
double _buttonsHeight(BuildContext context) =>
    62 + _scaler(context).scale(12) * 1.5;
TextScaler _scaler(BuildContext context) =>
    MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.5);

/// The paper's height when a session begins, in its units.
double _paperHeight(BuildContext context) {
  final screen = MediaQuery.sizeOf(context), room = roomOnScreen(context);
  const around = _headHeight + _peopleHeight + _toolsHeight + 4;
  return 1000 *
      (screen.width > screen.height
          ? (room.height - _peopleHeight - 1) /
                (room.width - _leftWidth - SessionCanvas.toolsWidth - 2)
          : (room.height - around - _buttonsHeight(context)) / room.width);
}

class _SessionPage extends StatefulWidget {
  const _SessionPage(this.controller);
  final WorkspaceController controller;
  @override
  State<_SessionPage> createState() => _SessionPageState();
}

class _SessionPageState extends State<_SessionPage> {
  // Notes drop in under it.
  final _title = GlobalKey();
  OpenSession get _session => widget.controller.session;
  // Also what stands there while the page slides away.
  late Widget _page = _content();

  @override
  void initState() {
    super.initState();
    _session.addListener(_changed);
  }

  @override
  void dispose() {
    _session.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (_session.shown) return setState(() => _page = _content());
    if (ModalRoute.of(context)?.isActive != true) return;
    // The questions and cards over it go too.
    Navigator.popUntil(context, (route) => route is! PopupRoute);
    if (ModalRoute.isCurrentOf(context) == true) Navigator.pop(context);
  }

  Widget _content() {
    final session = _session, state = session.state;
    return switch (session.page) {
      SessionPage.looking || null => _note('One moment…'),
      SessionPage.there => _there(session.found!.people),
      SessionPage.refused => _note(session.refusal),
      SessionPage.join => _plain(_JoinForm(session)),
      SessionPage.session => switch (state?.phase) {
        null || SessionPhase.starting => _note('Starting…'),
        SessionPhase.over => _note(
          state!.why,
          buttons: [
            if (state.isGuest && state.isLost)
              FilledButton(
                onPressed: () => unawaited(session.join()),
                child: const Text('Join Again'),
              ),
            if (session.canvas?.isEmpty == false)
              OutlinedButton(
                onPressed: () => unawaited(_save()),
                child: const Text('Save the Canvas as a Picture…'),
              ),
          ],
        ),
        SessionPhase.on => _LiveSession(
          widget.controller,
          state!,
          stage: session.stage,
          canvas: session.canvas,
          title: _title,
          onSave: () => unawaited(_save()),
        ),
      },
    };
  }

  Widget _there(int people) => _note(
    'You already have a session open.',
    text:
        '${switch (people) {
          0 => '',
          1 => '1 person is in it. ',
          _ => '$people people are in it. ',
        }}'
        'You can have one at a time.',
    buttons: [
      FilledButton(
        onPressed: () => unawaited(_session.goIn()),
        child: const Text('Open It'),
      ),
      OutlinedButton(
        onPressed: () => unawaited(_session.endAndStartNew()),
        child: const Text('End It and Start a New One'),
      ),
    ],
  );

  /// Words in the middle, and what can be done.
  Widget _note(
    String title, {
    String? text,
    List<Widget> buttons = const [],
  }) => _plain(
    Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          spacing: 8,
          children: [
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            if (text != null)
              Text(
                text,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 15, color: AppColors.muted),
              ),
            if (buttons.isNotEmpty) ...[const SizedBox(height: 4), ...buttons],
          ],
        ),
      ),
    ),
  );

  /// What can only be closed, which ends one that is starting.
  Widget _plain(Widget page) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (closed, _) => closed ? null : _session.end(),
    child: Column(
      children: [
        _Head(
          key: _title,
          button: RoundButton('Close', _session.end, icon: Icons.close_rounded),
        ),
        const Divider(height: 1),
        Expanded(child: page),
      ],
    ),
  );

  /// The picture is made at once, as somebody may draw on meanwhile.
  Future<void> _save() async {
    _session.finishDrawing?.call();
    final canvas = _session.canvas;
    if (canvas == null) return;
    try {
      final picture = await canvas.picture();
      await widget.controller.gateway.savePicture(canvasPicture, picture);
    } on GatewayFailure catch (failure) {
      if (mounted) {
        showNote(context, failure.message, problem: true, below: _title);
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.surface,
    // What stands on it has to know of the keyboard.
    resizeToAvoidBottomInset: false,
    body: Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(child: _page),
    ),
  );
}

/// The top row.
class _Head extends StatelessWidget {
  const _Head({super.key, this.turn, required this.button});
  final Widget? turn;
  final Widget button;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: _headHeight,
    child: Padding(
      padding: const EdgeInsets.only(left: 16, right: 10),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  'Session',
                  textScaler: _scaler(context),
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
          if (turn case final turn?) ...[turn, const SizedBox(width: 2)],
          button,
        ],
      ),
    ),
  );
}

/// "Join Session…"
class _JoinForm extends StatefulWidget {
  const _JoinForm(this.session);
  final OpenSession session;
  @override
  State<_JoinForm> createState() => _JoinFormState();
}

class _JoinFormState extends State<_JoinForm> {
  OpenSession get _session => widget.session;
  late final _link = TextEditingController(text: _session.link);
  late final _name = TextEditingController(text: _session.name);

  @override
  void didUpdateWidget(_JoinForm old) {
    super.didUpdateWidget(old);
    // Another link was opened, or the last name was read.
    if (_link.text != _session.link) _link.text = _session.link;
    if (_name.text != _session.name) _name.text = _session.name;
  }

  @override
  void dispose() {
    _link.dispose();
    _name.dispose();
    super.dispose();
  }

  void _join() {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(_session.joinIt());
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Join a session',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            const Text(
              'You talk with everybody in it, and with its voice AI if it has '
              'one. The voice AI hears one person at a time. You can ask to '
              'talk to it. You need no account.',
              style: TextStyle(fontSize: 15, color: AppColors.muted),
            ),
            _field(
              'Link',
              _link,
              hint: 'https://agora.build/stoa/j/…',
              type: TextInputType.url,
              onChanged: (link) => _session.fill(link: link),
            ),
            if (_session.token == null && _session.link.isNotEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  'This isn’t the link of a session.',
                  style: TextStyle(fontSize: 13, color: AppColors.muted),
                ),
              ),
            _field(
              'Your name',
              _name,
              type: TextInputType.name,
              onChanged: (name) => _session.fill(name: name),
            ),
            const SizedBox(height: 6),
            MergeSemantics(
              child: InkWell(
                onTap: () =>
                    _session.fill(hasMicrophone: !_session.hasMicrophone),
                child: Row(
                  children: [
                    ExcludeFocus(
                      child: Checkbox(
                        value: _session.hasMicrophone,
                        onChanged: (on) => _session.fill(hasMicrophone: on),
                      ),
                    ),
                    const Expanded(
                      child: Text(
                        'Start with my microphone on',
                        style: TextStyle(fontSize: 15),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            FilledButton(
              onPressed: _session.isWhole ? _join : null,
              child: const Text('Join'),
            ),
            if (_session.problem case final problem?)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Semantics(
                  liveRegion: true,
                  child: Text(problem, style: const TextStyle(fontSize: 15)),
                ),
              ),
          ],
        ),
      ),
    ),
  );

  Widget _field(
    String label,
    TextEditingController text, {
    String? hint,
    required TextInputType type,
    required ValueChanged<String> onChanged,
  }) => Padding(
    padding: const EdgeInsets.only(top: 18),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6,
      children: [
        ExcludeSemantics(
          child: Text(
            label,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
        ),
        Semantics(
          label: label,
          child: TextField(
            controller: text,
            onChanged: onChanged,
            keyboardType: type,
            autocorrect: false,
            textCapitalization: type == TextInputType.name
                ? TextCapitalization.words
                : TextCapitalization.none,
            style: const TextStyle(fontSize: 15),
            decoration: InputDecoration(hintText: hint, isDense: true),
          ),
        ),
      ],
    ),
  );
}

/// The people in a session, and under them their faces, the canvas or a screen.
class _LiveSession extends StatefulWidget {
  const _LiveSession(
    this.controller,
    this.state, {
    required this.stage,
    required this.canvas,
    required this.title,
    required this.onSave,
  });
  final WorkspaceController controller;
  final SessionState state;
  final SessionStage stage;
  final ChatCanvas? canvas;
  final GlobalKey title;
  final VoidCallback onSave;
  @override
  State<_LiveSession> createState() => _LiveSessionState();
}

class _LiveSessionState extends State<_LiveSession> {
  OpenSession get _session => widget.controller.session;
  SessionState get _state => widget.state;
  bool get _draws => widget.stage == SessionStage.canvas;

  /// What comes and goes over and under the paper.
  List<Widget> _notes = const [], _strips = const [];

  @override
  Widget build(BuildContext context) {
    final canvas = widget.canvas;
    if (_draws && canvas != null) {
      return SessionCanvas(
        key: ObjectKey(canvas),
        _session,
        canvas,
        onSave: widget.onSave,
        onBack: _session.shrink,
        page: (context, parts) => _around(context, parts.paper, parts),
      );
    }
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (closed, _) => closed ? null : _session.shrink(),
      child: _around(
        context,
        widget.stage == SessionStage.screen
            ? _Screen(widget.controller, _state)
            : _Faces(_state),
      ),
    );
  }

  Widget _around(BuildContext context, Widget stage, [CanvasParts? parts]) {
    if (parts?.isDrawing != true) {
      _notes = [
        if (_note case final note?) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text(
              note,
              textScaler: _scaler(context),
              style: const TextStyle(fontSize: 13, color: AppColors.muted),
            ),
          ),
          const Divider(height: 1),
        ],
      ];
      final trouble = _session.notice ?? _state.trouble ?? _state.screenTrouble;
      _strips = [
        if (trouble != null) TalkStrip(trouble),
        if (_state.isGuest && _state.hasVoiceAI) _hears,
        if (_state.sharesScreen)
          TalkStrip(
            'The others see your screen',
            action: 'Stop',
            onPressed: _session.stopScreen,
            isLive: true,
          ),
      ];
    }
    final screen = MediaQuery.sizeOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    return screen.width > screen.height
        ? _turned(stage, parts, keyboard)
        : _upright(stage, parts, keyboard);
  }

  Widget _upright(
    Widget stage,
    CanvasParts? parts,
    bool keyboard,
  ) => LayoutBuilder(
    builder: (context, space) {
      // The keyboard may leave room only for the paper and the words.
      final small =
          keyboard &&
          space.maxHeight < 200 + MediaQuery.textScalerOf(context).scale(100);
      final tools = parts?.tools, line = parts?.line;
      final page = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!small) ...[
            _Head(
              key: widget.title,
              turn: parts == null ? null : _turnButton(parts),
              button: _smallButton,
            ),
            const Divider(height: 1),
            _people(),
            const Divider(height: 1),
            ..._notes,
          ],
          Expanded(flex: 5, child: stage),
          // The words are for the eyes of those who don't draw.
          if (_state.hasVoiceAI && parts == null) ...[
            const Divider(height: 1),
            Expanded(flex: 4, child: _Words(_state.words)),
          ],
        ],
      );
      return Column(
        children: [
          Expanded(child: parts == null ? page : parts.covered(page, right: 0)),
          const Divider(height: 1),
          if (tools != null) ...[tools, const Divider(height: 1)],
          ?line,
          if (line == null) ...[
            if (!keyboard) _stripsIn(space),
            SizedBox(
              height: _buttonsHeight(context),
              child: MediaQuery.withClampedTextScaling(
                maxScaleFactor: 1.5,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Row(
                    children: [
                      for (final button in _buttons(named: true))
                        Expanded(child: button),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      );
    },
  );

  /// On its side the phone is wide and low: everything stands beside the paper.
  Widget _turned(Widget stage, CanvasParts? parts, bool keyboard) =>
      LayoutBuilder(
        builder: (context, space) {
          final line = parts?.line;
          final page = Row(
            children: [
              SizedBox(
                width: _leftWidth,
                child: SingleChildScrollView(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: line == null ? space.maxHeight : 0,
                    ),
                    child: Column(
                      key: widget.title,
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Column(
                          children: [
                            _smallButton,
                            if (parts != null && !keyboard) _turnButton(parts),
                          ],
                        ),
                        if (line == null) Column(children: _buttons()),
                      ],
                    ),
                  ),
                ),
              ),
              const VerticalDivider(width: 1),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!keyboard) ...[
                      _people(),
                      const Divider(height: 1),
                      ..._notes,
                    ],
                    Expanded(child: stage),
                    if (line == null && !keyboard) _stripsIn(space),
                  ],
                ),
              ),
              if (parts != null) ...[
                const VerticalDivider(width: 1),
                SizedBox(width: SessionCanvas.toolsWidth, child: parts.tools),
              ] else if (_state.hasVoiceAI) ...[
                const VerticalDivider(width: 1),
                SizedBox(
                  width: math.min(268, space.maxWidth * .4),
                  child: _Words(_state.words),
                ),
              ],
            ],
          );
          return Column(
            children: [
              Expanded(
                child:
                    parts?.covered(page, right: SessionCanvas.toolsWidth) ??
                    page,
              ),
              if (line != null) ...[const Divider(height: 1), line],
            ],
          );
        },
      );

  /// On a small phone with large text they leave the paper some room.
  Widget _stripsIn(BoxConstraints space) => MediaQuery.withClampedTextScaling(
    maxScaleFactor: 1.5,
    child: ConstrainedBox(
      constraints: BoxConstraints(maxHeight: space.maxHeight * .3),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: _strips,
        ),
      ),
    ),
  );

  /// Whom the voice AI hears. A guest can ask the owner for it.
  Widget get _hears {
    final SessionState(:hears, :me, :asks, :wasRefused) = _state;
    final owner = _state.owner ?? 'The owner';
    final heard = _state.people
        .where((person) => person.id == hears)
        .firstOrNull;
    final (text, action, next) = switch (hears) {
      null => ('The voice AI isn’t here right now.', null, false),
      _ when hears == me => (
        'The voice AI hears you. So do the others.',
        'Done',
        false,
      ),
      _ when asks => (
        'You asked to talk to the voice AI. $owner decides.',
        'Cancel',
        false,
      ),
      _ => (
        wasRefused
            ? '$owner said not now.'
            : 'The voice AI hears ${heard?.name ?? 'somebody else'}.',
        'Ask to Talk to It',
        true,
      ),
    };
    return HearsLine(text, action: action, onPressed: () => _session.ask(next));
  }

  Widget get _smallButton =>
      RoundButton('Make it small', _session.shrink, line: LineIcon.small);
  Widget _turnButton(CanvasParts parts) =>
      RoundButton('Turn the canvas', parts.onTurn, line: LineIcon.turn);

  /// Why nothing can be drawn now.
  String? get _note => !_draws
      ? null
      : _session.shared.isRefused
      ? SharedCanvas.refusal
      : _state.canvas != null && _state.canvas?.keeper == null
      ? 'Drawing waits until ${_state.owner ?? 'the owner'} is back.'
      : null;

  /// Who is there. The names go along with a finger when they are many.
  Widget _people() {
    Widget name(String name, Author by, [VoidCallback? onTakenOut]) =>
        PersonName(
          name,
          dot: _draws && widget.canvas != null
              ? InkDot(by, _session.shared, widget.canvas!)
              : null,
          onTakenOut: onTakenOut,
        );
    return SizedBox(
      height: _peopleHeight,
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.5,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            spacing: 6,
            children: [
              const PersonName('You', isMe: true),
              for (final person in _state.people)
                name(
                  person.name,
                  person.isOwner ? Author.owner : Author.guest(person.id),
                  person.isOwner || _state.isGuest
                      ? null
                      : () => _session.takeOut(person),
                ),
              if (_state.hasVoiceAI) name('Voice AI', Author.voice),
              if (!_state.isGuest)
                TextButton.icon(
                  // Eight are the most.
                  onPressed: _state.people.length < 7 ? _invite : null,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: const Size(0, 40),
                  ),
                  icon: const Icon(Icons.person_add_alt_1_outlined, size: 17),
                  label: const Text(
                    'Add people',
                    style: TextStyle(fontSize: 13),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// "Add people", with the link, until it is turned off.
  void _invite() {
    final session = _session..addPeople();
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (context) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: ListenableBuilder(
              listenable: session,
              builder: (context, _) => InviteCard(
                session.state?.link,
                about:
                    'Anyone with the link can join until this session ends. '
                    'They need no account.',
                onShare: session.shareLink,
                onTurnOff: () {
                  session.turnLinkOff();
                  Navigator.pop(context);
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buttons({bool named = false}) {
    final screen = widget.stage == SessionStage.screen;
    return [
      RoundButton.canvas(
        widget.canvas == null
            ? null
            : () => _session.toggle(SessionStage.canvas),
        isOn: _draws,
        named: named,
      ),
      if (_state.screen != null)
        RoundButton(
          'Screen',
          () => _session.toggle(SessionStage.screen),
          icon: Icons.monitor_rounded,
          isOn: screen,
          named: named,
        )
      else if (!_state.isGuest)
        RoundButton(
          'Share Screen',
          _state.sharesScreen
              ? () => _session.toggle(SessionStage.screen)
              : () => unawaited(askForScreen(context, _session.shareScreen)),
          icon: Icons.present_to_all_rounded,
          isOn: screen,
          named: named,
        ),
      RoundButton.mute(_session.mute, muted: _state.muted, named: named),
      endButton(context, _session, named: named),
    ];
  }
}

/// Everybody with their initial. A green ring is around those who speak.
class _Faces extends StatelessWidget {
  const _Faces(this.state);
  final SessionState state;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.5,
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 18,
          runSpacing: 24,
          children: [
            _face('You', const Color(0xFF5A5F68), _speaks(state.me)),
            for (final person in state.people)
              _face(
                person.name,
                person.isOwner
                    ? const Color(0xFF3F5F8A)
                    : Ink.own(person.place).color,
                _speaks(person.id),
              ),
            if (state.hasVoiceAI)
              _face(
                'Voice AI',
                Ink.purple.color,
                state.answering,
                const Icon(
                  Icons.graphic_eq_rounded,
                  size: 36,
                  color: Colors.white,
                ),
              ),
          ],
        ),
      ),
    ),
  );

  bool _speaks(int person) => state.speaking.contains(person);

  static Widget _face(
    String name,
    Color color,
    bool speaks, [
    Widget? picture,
  ]) => Semantics(
    container: true,
    label: name,
    value: speaks ? 'speaks' : '',
    excludeSemantics: true,
    child: SizedBox(
      width: 100,
      child: Column(
        spacing: 6,
        children: [
          Container(
            width: 96,
            height: 96,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: speaks ? const Color(0xFF2AA24A) : Colors.transparent,
                width: 3,
              ),
            ),
            child: Container(
              alignment: Alignment.center,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              child:
                  picture ??
                  Text(
                    name.characters.take(1).toUpperCase().string,
                    textScaler: TextScaler.noScaling,
                    style: const TextStyle(
                      fontSize: 33,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
            ),
          ),
          Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14),
          ),
        ],
      ),
    ),
  );
}

/// Somebody's screen, or that the others see this phone's.
class _Screen extends StatelessWidget {
  const _Screen(this.controller, this.state);
  final WorkspaceController controller;
  final SessionState state;

  @override
  Widget build(BuildContext context) {
    final screen = state.screen;
    final whose = state.people.where((person) => person.id == screen);
    return ColoredBox(
      color: const Color(0xFF232724),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (screen != null)
            Padding(
              padding: const EdgeInsets.all(10),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: controller.gateway.sessionScreen(screen),
              ),
            )
          else
            const Center(
              child: Icon(
                Icons.present_to_all_rounded,
                size: 64,
                color: Color(0xFF8D948E),
              ),
            ),
          Align(
            alignment: Alignment.bottomLeft,
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: .67),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                screen == null
                    ? 'Your screen. The others see it.'
                    : '${whose.firstOrNull?.name ?? 'The owner'}’s screen',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: Colors.white),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// What the voice AI hears and says. It follows new words, except while one reads further
/// up.
class _Words extends StatefulWidget {
  const _Words(this.words);
  final List<SessionWords> words;
  @override
  State<_Words> createState() => _WordsState();
}

class _WordsState extends State<_Words> {
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomScrollView(
    controller: _scroll,
    physics: const StayAtEndPhysics(),
    slivers: [
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        sliver: SliverToBoxAdapter(
          child: widget.words.isEmpty
              ? const Text(
                  'What the voice AI hears and says stands here.',
                  style: TextStyle(fontSize: 15, color: AppColors.muted),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 11,
                  children: [
                    for (final said in widget.words)
                      NamedWords(key: ValueKey(said.id), switch (said.by) {
                        SessionSpeaker.me => 'You',
                        SessionSpeaker.person => said.name,
                        SessionSpeaker.voiceAI => 'Voice AI',
                      }, said.text),
                  ],
                ),
        ),
      ),
    ],
  );
}
