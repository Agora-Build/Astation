import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'agent_auth.dart';
import 'chat.dart';
import 'controller.dart';
import 'models.dart';
import 'theme.dart';

/// What the owner chose and typed on an open card. It stays with the card, and
/// only in memory.
class AskDraft {
  AskDraft(this.target, this.ask)
    : answers = [for (final _ in ask.questions) AnswerDraft()];
  final AgentTarget target;
  final Ask ask;
  final List<AnswerDraft> answers;

  /// Set while the owner writes what should be different in the plan.
  bool changing = false;
  String change = '';
}

class AnswerDraft {
  final options = SplayTreeSet<int>();

  /// "Something else…" is chosen. Its words stay when it no longer is.
  bool own = false;
  String words = '';

  void choose(int option, {required bool several}) {
    if (!several) {
      options.clear();
      own = false;
    }
    if (!options.remove(option)) options.add(option);
  }

  void chooseOwn({required bool several}) {
    own = !own;
    if (own && !several) options.clear();
  }

  /// [canWrite]: this phone may send words of its own.
  AskAnswer read({required bool canWrite}) =>
      (options: [...options], words: own && canWrite ? sendable(words) : '');
}

/// [words] as a host takes them: lines and tabs, and nothing else that can't be
/// seen.
String sendable(String words) => words
    .replaceAll(RegExp(r'\r\n?'), '\n')
    .replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '')
    .trim();

/// What stands for [ask] on one line: its first question, or how the plan
/// begins.
String askTitle(Ask ask) => switch (ask.plan) {
  final plan? =>
    plan
        .split('\n')
        .map(plainLine)
        .firstWhere((line) => line.isNotEmpty, orElse: () => 'A plan'),
  null => ask.questions.first.text,
};

String _named(String? provider, {String unknown = 'The agent'}) =>
    provider == null || provider.isEmpty ? unknown : providerName(provider);

/// "Claude asks two things"
String askLabel(Ask ask, String? provider) {
  final name = _named(provider);
  return ask.plan != null
      ? '$name has a plan'
      : '$name asks${switch (ask.questions.length) {
          2 => ' two things',
          3 => ' three things',
          4 => ' four things',
          _ => '',
        }}';
}

IconData askIcon(Ask ask) => ask.plan != null
    ? Icons.lightbulb_outline_rounded
    : Icons.help_outline_rounded;

/// The way [text] is read, by its first letter.
TextDirection _direction(String text) =>
    RegExp(
      r'^\P{L}*[\u0590-\u08ff\ufb1d-\ufdff\ufe70-\ufefc]',
      unicode: true,
    ).hasMatch(text)
    ? TextDirection.rtl
    : TextDirection.ltr;

/// Why the agent has no answer, by what the host says. The Mac has the same words.
String askRefusal(String? detail, String? provider) => switch (detail) {
  'own words need the prompt permission' =>
    'This device can’t send your own words. Choose one of the answers.',
  'stale_target' => '${_named(provider)} no longer waits for this answer.',
  'one answer for each question' ||
  'a question has no answer' ||
  'the text is empty' => 'Answer every question first.',
  'an answer is stuck in the terminal; finish it there' => 'An answer is stuck in the terminal. Finish it there, or choose Don’t Answer.',
  'the text is over 2048 bytes' => _tooLong,
  'the text has a control character' =>
    'This text has hidden control characters, so it can’t be sent.',
  _ => '${_named(provider)} couldn’t take this answer. Try again.',
};

const _tooLong = 'This text is too long. It can have up to 2 KB.';

/// What the agent asks, to be answered here: its questions with their choices,
/// or its plan.
class QuestionCard extends StatefulWidget {
  const QuestionCard({
    super.key,
    required this.controller,
    required this.request,
  });
  final WorkspaceController controller;
  final ApprovalRequest request;

  @override
  State<QuestionCard> createState() => _QuestionCardState();
}

class _QuestionCardState extends State<QuestionCard> {
  bool _sending = false;

  /// The box the owner has just opened takes the keyboard.
  int? _opened;

  WorkspaceController get _controller => widget.controller;
  ApprovalRequest get _request => widget.request;
  AskDraft get _draft => _controller.askDraft(_request);
  Ask get _ask => _request.ask!;

  /// The host has an answer, or there can't be one.
  bool get _locked =>
      _sending || !_request.canAnswer || !_request.isPending(_controller.now());

  String? get _provider => _controller.agent(_request.target)?.provider;

  bool get _canWrite => _controller.agent(_request.target)?.canControl == true;

  List<AskAnswer> get _answers => [
    for (final answer in _draft.answers) answer.read(canWrite: _canWrite),
  ];

  @override
  void initState() {
    super.initState();
    _show();
  }

  @override
  void didUpdateWidget(QuestionCard old) {
    super.didUpdateWidget(old);
    _show();
  }

  /// A card opened from a list shows from its top.
  void _show() {
    if (!_controller.takeAskToShow(_request)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(Scrollable.ensureVisible(context));
    });
  }

  void _change(VoidCallback change) {
    unawaited(_controller.markApprovalSeen(_request));
    setState(change);
  }

  Future<void> _send(
    String decision, {
    List<AskAnswer>? answers,
    String? message,
  }) async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _sending = true);
    await _controller.answer(
      _request,
      decision,
      answers: answers,
      message: message,
    );
    if (mounted) setState(() => _sending = false);
  }

  @override
  Widget build(BuildContext context) {
    final receipt = _request.receipt;
    final refused = !_sending && receipt?.status == 'rejected';
    return GestureDetector(
      excludeFromSemantics: true,
      onTap: () => unawaited(_controller.markApprovalSeen(_request)),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 13),
        decoration: BoxDecoration(
          color: const Color(0xFFFBF8EF),
          border: Border.all(color: AppColors.line),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Head(
              askIcon(_ask),
              _locked && !refused && receipt != null
                  ? receipt.label
                  : askLabel(_ask, _provider),
            ),
            if (_ask.plan case final plan?)
              ..._plan(plan)
            else
              for (final (index, question) in _ask.questions.indexed)
                ..._question(index, question),
            if (refused)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  askRefusal(receipt!.detail, _provider),
                  style: const TextStyle(fontSize: 12.5, color: _problem),
                ),
              ),
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: _buttons()),
          ],
        ),
      ),
    );
  }

  List<Widget> _question(int index, AskedQuestion question) {
    final answer = _draft.answers[index];
    void choose(int option) =>
        _change(() => answer.choose(option, several: question.several));
    return [
      Padding(
        padding: const EdgeInsets.only(top: 9, bottom: 7),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (question.header.isNotEmpty) _small(question.header),
            Text(
              question.text,
              textDirection: _direction(question.text),
              style: const TextStyle(
                fontSize: 14,
                height: 1.4,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (question.several) _small('You can choose several.'),
          ],
        ),
      ),
      for (final (option, (:label, :description)) in question.options.indexed)
        _Choice(
          label,
          description: description,
          several: question.several,
          chosen: answer.options.contains(option),
          onTap: _locked ? null : () => choose(option),
        ),
      if (_canWrite) ...[
        _Choice(
          'Something else…',
          several: question.several,
          chosen: answer.own,
          onTap: _locked
              ? null
              : () => _change(() {
                  answer.chooseOwn(several: question.several);
                  _opened = index;
                }),
        ),
        if (answer.own)
          _WordsBox(
            answer.words,
            hint: 'Your own words',
            enabled: !_locked,
            takesKeyboard: _opened == index,
            onChanged: (words) => setState(() => answer.words = words),
          ),
      ],
    ];
  }

  List<Widget> _plan(String plan) => [
    const SizedBox(height: 9),
    _Plan(_controller, plan),
    if (_draft.changing)
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: _WordsBox(
          _draft.change,
          hint:
              'What should ${_named(_provider, unknown: 'the agent')} change?',
          enabled: !_locked,
          takesKeyboard: _opened == 0,
          onChanged: (words) => setState(() => _draft.change = words),
        ),
      ),
  ];

  List<Widget> _buttons() {
    final canSend = !_locked && _controller.canReview(_request.target);
    if (_ask.plan == null) {
      final answers = _answers;
      return [
        _button(
          'Send',
          first: true,
          canSend && _ask.takes(answers)
              ? () => _send('answer', answers: answers)
              : null,
        ),
        _button('Don’t Answer', canSend ? () => _send('deny') : null),
      ];
    }
    if (_draft.changing) {
      final change = sendable(_draft.change);
      return [
        _button(
          'Send',
          first: true,
          canSend && change.isNotEmpty && Ask.fits(change)
              ? () => _send('deny', message: change)
              : null,
        ),
        _button(
          'Cancel',
          _locked ? null : () => _change(() => _draft.changing = false),
        ),
      ];
    }
    return [
      _button(
        'Go Ahead',
        first: true,
        canSend ? () => _send('allowOnce') : null,
      ),
      _button(
        'Change It…',
        _locked
            ? null
            : () => _change(() {
                _draft.changing = true;
                _opened = 0;
              }),
      ),
    ];
  }

  static Widget _button(
    String label,
    VoidCallback? onPressed, {
    bool first = false,
  }) {
    const shape = StadiumBorder(), size = Size(44, 44);
    return first
        ? FilledButton(
            style: FilledButton.styleFrom(shape: shape, minimumSize: size),
            onPressed: onPressed,
            child: Text(label),
          )
        : OutlinedButton(
            style: OutlinedButton.styleFrom(
              shape: shape,
              minimumSize: size,
              foregroundColor: AppColors.ink,
              backgroundColor: AppColors.surface,
            ),
            onPressed: onPressed,
            child: Text(label),
          );
  }

  static Widget _small(String text) => Text(
    text,
    textDirection: _direction(text),
    style: const TextStyle(fontSize: 12, height: 1.4, color: AppColors.muted),
  );
}

const _problem = Color(0xFFB3261E);

class _Head extends StatelessWidget {
  const _Head(this.icon, this.text);
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Icon(icon, size: 16, color: AppColors.muted),
      const SizedBox(width: 7),
      Expanded(
        child: Text(
          text,
          style: const TextStyle(fontSize: 12.5, color: AppColors.muted),
        ),
      ),
    ],
  );
}

/// One of the answers. A round mark takes the place of another one, a square
/// one stands beside it.
class _Choice extends StatelessWidget {
  const _Choice(
    this.label, {
    this.description = '',
    required this.several,
    required this.chosen,
    required this.onTap,
  });
  final String label, description;
  final bool several, chosen;
  final VoidCallback? onTap;

  Widget _mark(double size) => Container(
    width: size,
    height: size,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: chosen ? AppColors.deep : null,
      border: Border.all(
        color: chosen ? AppColors.deep : AppColors.muted,
        width: 1.5,
      ),
      borderRadius: BorderRadius.circular(several ? 4 : size),
    ),
    child: chosen
        ? Icon(
            several ? Icons.check_rounded : Icons.circle,
            size: size * (several ? .75 : .45),
            color: AppColors.surface,
          )
        : null,
  );

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: MergeSemantics(
      child: Semantics(
        checked: chosen,
        inMutuallyExclusiveGroup: !several,
        enabled: onTap != null,
        child: Material(
          color: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(color: chosen ? AppColors.deep : AppColors.line),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: _mark(MediaQuery.textScalerOf(context).scale(16)),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          label,
                          textDirection: _direction(label),
                          style: const TextStyle(
                            fontSize: 14.5,
                            height: 1.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        if (description.isNotEmpty)
                          Text(
                            description,
                            textDirection: _direction(description),
                            style: const TextStyle(
                              fontSize: 12.5,
                              height: 1.5,
                              color: AppColors.muted,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// The owner's words, as many as a host takes.
class _WordsBox extends StatefulWidget {
  const _WordsBox(
    this.words, {
    required this.hint,
    required this.enabled,
    required this.takesKeyboard,
    required this.onChanged,
  });

  /// What it begins with.
  final String words;
  final String hint;
  final bool enabled, takesKeyboard;
  final ValueChanged<String> onChanged;

  @override
  State<_WordsBox> createState() => _WordsBoxState();
}

class _WordsBoxState extends State<_WordsBox> {
  late final _text = TextEditingController(text: widget.words);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final length = utf8.encode(sendable(_text.text)).length;
    final tooLong = length > Ask.maximumWords;
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: BorderSide(color: color),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: TextField(
        controller: _text,
        autofocus: widget.takesKeyboard,
        readOnly: !widget.enabled,
        minLines: 2,
        maxLines: 6,
        textCapitalization: TextCapitalization.sentences,
        onChanged: widget.onChanged,
        style: const TextStyle(fontSize: 15, height: 1.4),
        decoration: InputDecoration(
          hintText: widget.hint,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 11,
            vertical: 9,
          ),
          enabledBorder: border(AppColors.deep),
          focusedBorder: border(AppColors.deep),
          errorBorder: border(_problem),
          focusedErrorBorder: border(_problem),
          errorText: tooLong ? _tooLong : null,
          errorMaxLines: 3,
          // Bytes: a letter may count as several.
          counterText: length > Ask.maximumWords * 3 / 4
              ? '$length / ${Ask.maximumWords}'
              : null,
        ),
      ),
    );
  }
}

/// A plan, a few lines high until all of it is asked for.
class _Plan extends StatefulWidget {
  const _Plan(this.controller, this.text);
  final WorkspaceController controller;
  final String text;

  @override
  State<_Plan> createState() => _PlanState();
}

class _PlanState extends State<_Plan> {
  bool _all = false, _more = false;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Container(
        width: double.infinity,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: AppColors.surface,
          border: Border.all(color: AppColors.line),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Stack(
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: _all ? double.infinity : 190,
              ),
              child: NotificationListener<ScrollMetricsNotification>(
                onNotification: (notification) {
                  final more = _all || notification.metrics.maxScrollExtent > 0;
                  if (more != _more) setState(() => _more = more);
                  return true;
                },
                child: SingleChildScrollView(
                  physics: const NeverScrollableScrollPhysics(),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 13,
                    vertical: 9,
                  ),
                  child: chatMarkdown(context, widget.controller, widget.text),
                ),
              ),
            ),
            if (_more && !_all)
              const Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 44,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0x00FFFEFA), AppColors.surface],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      if (_more)
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: AppColors.deep,
            padding: EdgeInsets.zero,
            minimumSize: const Size(44, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: () => setState(() => _all = !_all),
          child: Text(_all ? 'Show less' : 'Show all'),
        ),
    ],
  );
}

/// A question or plan in the chat, with what became of it. It reads the same
/// on all devices.
class AskView extends StatelessWidget {
  const AskView(this.record, {super.key, required this.provider});
  final AskRecord record;
  final String provider;

  /// What was asked, each with its answer where the chat has one.
  List<(String, String?)> get _rows {
    final ask = record.ask;
    if (ask.plan != null) {
      return [
        (
          askTitle(ask),
          switch (record.state) {
            AskState.allowed => 'Go ahead',
            AskState.denied => switch (record.note) {
              final note? when note.isNotEmpty => 'Change it: $note',
              _ => 'Change it',
            },
            _ => null,
          },
        ),
      ];
    }
    return [
      for (final (index, question) in ask.questions.indexed)
        (
          question.text,
          switch (record.state) {
            AskState.answered || AskState.terminal => _said(
              question,
              record.answers.elementAtOrNull(index),
            ),
            AskState.denied => switch (record.note) {
              final note? when note.isNotEmpty => note,
              _ => 'No answer',
            },
            _ => null,
          },
        ),
    ];
  }

  static String? _said(AskedQuestion question, AskAnswer? answer) {
    if (answer == null) return null;
    final said = [
      for (final option in answer.options) ?_label(question, option),
      if (answer.words.isNotEmpty) answer.words,
    ];
    if (said.isEmpty) return 'No answer';
    // Apart, so one written from right to left leaves the order as it is.
    return said.length == 1
        ? said.single
        : said.map((part) => '\u2068$part\u2069').join(', ');
  }

  static String? _label(AskedQuestion question, int option) =>
      question.options.elementAtOrNull(option)?.label;

  @override
  Widget build(BuildContext context) {
    final asked = record.ask.plan == null;
    final (icon, head) = switch (record.state) {
      AskState.pending => (askIcon(record.ask), askLabel(record.ask, provider)),
      AskState.answered ||
      AskState.allowed => (Icons.check_rounded, 'You answered'),
      AskState.denied => (
        Icons.check_rounded,
        asked && (record.note ?? '').isEmpty
            ? 'You didn’t answer'
            : 'You answered',
      ),
      AskState.terminal => (Icons.check_rounded, 'Answered in the terminal'),
      AskState.expired => (Icons.schedule_rounded, 'Expired'),
      AskState.closed => (Icons.close_rounded, 'Closed without an answer'),
    };
    return Container(
      padding: const EdgeInsets.fromLTRB(13, 9, 13, 9),
      decoration: BoxDecoration(
        border: Border.all(color: AppColors.line),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Head(icon, head),
          for (final (question, answer) in _rows) ...[
            const SizedBox(height: 5),
            Text(
              question,
              textDirection: _direction(question),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 14,
                height: 1.5,
                color: AppColors.muted,
              ),
            ),
            if (answer != null)
              Text(
                answer,
                textDirection: _direction(answer),
                style: const TextStyle(
                  fontSize: 14,
                  height: 1.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
          ],
        ],
      ),
    );
  }
}
