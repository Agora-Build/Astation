import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'account_widgets.dart';
import 'agent_auth.dart' show providerName;
import 'controller.dart';
import 'gateway.dart';
import 'keyboard.dart';
import 'models.dart';
import 'note.dart';
import 'reveal.dart';
import 'schedule_card.dart';
import 'task_check_card.dart';
import 'theme.dart';

/// Repeats the task in the box of [target]'s Tasks tab. The form writes in
/// that very text.
Future<void> repeatTask(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target, {
  required VoidCallback onSendInChat,
}) async {
  await _show(
    context,
    (onNote) => _ScheduleForm(
      controller: controller,
      host: target.host,
      target: target,
      provider: controller.agent(target)?.provider ?? '',
      onSendInChat: onSendInChat,
      onNote: onNote,
    ),
  );
  // The box shows what was written in the form.
  controller.fillBox(target, controller.draft(target));
}

Future<void> changeSchedule(
  BuildContext context,
  WorkspaceController controller,
  String host,
  Schedule schedule,
) => _show(
  context,
  (onNote) => _ScheduleForm(
    controller: controller,
    host: host,
    schedule: schedule,
    provider: schedule.provider,
    onNote: onNote,
  ),
);

/// A new schedule for [target] with the text and the times of one that ended.
Future<void> startAgain(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target,
  Schedule schedule,
) => _show(
  context,
  (onNote) => _ScheduleForm(
    controller: controller,
    host: target.host,
    target: target,
    schedule: schedule,
    provider: schedule.provider,
    onNote: onNote,
  ),
);

Future<void> _show(
  BuildContext context,
  Widget Function(ValueChanged<String> onNote) form,
) {
  closeKeyboard();
  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => form((note) {
      if (context.mounted) showNote(context, note);
    }),
  );
}

/// One of some lengths of time, or a number the owner types.
class _Span {
  _Span(List<Duration> choices, {this.hours = false, required Duration value})
    : choices = [...choices] {
    this.value = value;
  }
  final List<Duration> choices;

  /// The number may be hours, not only days.
  final bool hours;
  final count = TextEditingController(), typing = FocusNode();
  Duration? _chosen;
  bool inDays = true;

  bool get isOther => _chosen == null;

  /// Null while there is no number.
  Duration? get value =>
      _chosen ??
      switch (int.tryParse(count.text)) {
        final number? =>
          inDays ? Duration(days: number) : Duration(hours: number),
        null => null,
      };
  set value(Duration? value) {
    if (value == null) return;
    final inDays = value.inMinutes % Duration.minutesPerDay == 0;
    if (!choices.contains(value)) {
      if (inDays || hours && value.inMinutes % 60 == 0) {
        _type(value, inDays: inDays);
        _chosen = null;
        return;
      }
      // What only another program sets.
      choices.add(value);
    }
    _chosen = value;
  }

  void _type(Duration value, {required bool inDays}) {
    this.inDays = inDays;
    count.text = '${inDays ? value.inDays : value.inHours}';
  }

  /// The number starts as what was chosen.
  void other() {
    final was = _chosen;
    if (was == null) return;
    _type(was, inDays: !hours || was.inMinutes % Duration.minutesPerDay == 0);
    _chosen = null;
    count.selection = TextSelection(
      baseOffset: 0,
      extentOffset: count.text.length,
    );
    typing.requestFocus();
  }

  void dispose() {
    count.dispose();
    typing.dispose();
  }
}

/// When the first run is due: as the schedule already has it, at once, or at a
/// time the owner picks.
enum _First { planned, now, picked }

class _ScheduleForm extends StatefulWidget {
  const _ScheduleForm({
    required this.controller,
    required this.host,
    this.target,
    this.schedule,
    required this.provider,
    this.onSendInChat,
    required this.onNote,
  });
  final WorkspaceController controller;
  final String host;

  /// The agent of a new schedule. Null for a change.
  final AgentTarget? target;

  /// The one to change, or whose text and times a new one starts with.
  final Schedule? schedule;
  final String provider;
  final VoidCallback? onSendInChat;

  /// Says that it went without the check, once the form is closed.
  final ValueChanged<String> onNote;

  @override
  State<_ScheduleForm> createState() => _ScheduleFormState();
}

class _ScheduleFormState extends State<_ScheduleForm> with SheetSaving {
  WorkspaceController get _controller => widget.controller;
  bool get _isChange => widget.target == null;
  bool get _fromBox => widget.schedule == null;

  final _text = TextEditingController(), _writing = FocusNode();
  final _card = GlobalKey(), _why = GlobalKey();

  /// The schedule as it was read last, with its whole text. A change names it.
  late Schedule? _base = widget.schedule;
  String? _original;
  bool _unread = false;

  late final _every = _Span(
    const [
      Duration(hours: 1),
      Duration(hours: 4),
      Duration(hours: 12),
      Duration(days: 1),
      Duration(days: 7),
    ],
    hours: true,
    value: _base?.every ?? const Duration(hours: 4),
  );
  late final _length = _Span(const [
    Duration(days: 7),
    Duration(days: 30),
    Duration(days: 90),
  ], value: _base?.length ?? const Duration(days: 30));
  late Duration _run = _base?.run ?? _controller.taskDeadline(widget.target!);
  late var _first = _isChange ? _First.planned : _First.now;
  DateTime? _picked;

  /// Set while the AI reads the text.
  Object? _check;
  TaskCheck? _found;

  /// The AI's own text that the owner chose last. It isn't checked again.
  String? _ready;
  late final String? _context;

  @override
  void initState() {
    super.initState();
    _context = _controller.snapshot?.context;
    if (_base case final base?) {
      _text.text = _controller.earlier.typedSchedule(widget.host, base.id);
      unawaited(_read(base.id));
    } else {
      _text.text = _controller.draft(widget.target!);
    }
    _controller.addListener(_follow);
  }

  @override
  void dispose() {
    _controller.removeListener(_follow);
    _text.dispose();
    _writing.dispose();
    _every.dispose();
    _length.dispose();
    super.dispose();
  }

  void _follow() {
    final state = _controller.snapshot;
    if (state?.context != _context || state?.enrolled != true) {
      // Another account.
      final route = ModalRoute.of(context);
      if (route?.isActive == true) Navigator.of(context).removeRoute(route!);
    } else if (_check != null && !_controller.foreground) {
      setState(() => _check = null);
    }
  }

  Future<void> _read(String id) async {
    final detail = await _controller.readSchedule(widget.host, id);
    if (!mounted) return;
    setState(() {
      _unread = detail == null;
      if (detail != null) _take(detail);
    });
  }

  /// What the owner didn't change follows the host.
  void _take(ScheduleDetail now) {
    final base = _base!, schedule = now.schedule;
    if (_text.text.isEmpty || _text.text == _original) _text.text = now.text;
    if (_every.value == base.every) _every.value = schedule.every;
    if (_length.value == base.length) _length.value = schedule.length;
    if (_run == base.run) _run = schedule.run;
    _base = schedule;
    _original = now.text;
  }

  void _written(String text) {
    if (_fromBox) {
      _controller.saveDraft(widget.target!, text);
    } else {
      _controller.earlier.typeSchedule(
        widget.host,
        _base!.id,
        text == _original ? '' : text,
      );
    }
    setState(() => _found = null);
  }

  void _write(String text) {
    _text.text = text;
    _written(text);
  }

  /// Atem takes no other control characters.
  String get _words => _text.text
      .replaceAll(RegExp(r'[\x00-\x08\x0B-\x1F\x7F-\x9F]'), '')
      .trim();

  DateTime? get _firstAt => switch (_first) {
    _First.now => null,
    _First.picked => _picked,
    _First.planned => switch (_base?.nextAt) {
      final next? when next.isAfter(_controller.now()) => next,
      _ => null,
    },
  };

  /// Why it can't start with these times.
  String? get _wrong {
    final every = _every.value, length = _length.value;
    if (every == null ||
        every < Schedule.shortestInterval ||
        every > Schedule.longestInterval) {
      return 'It can run every 1 hour to 30 days.';
    }
    if (length == null ||
        length < Schedule.shortestLength ||
        length > Schedule.longestLength) {
      return 'It can last 1 day to 90 days.';
    }
    if (every >= length) return 'It has to run at least twice.';
    if (_first == _First.picked) {
      final now = _controller.now(), at = _picked!;
      if (at.isBefore(now) || at.isAfter(now.add(Schedule.longestWait))) {
        return 'The first run can be up to 30 days from now.';
      }
    }
    return utf8.encode(_words).length > 17 * 1024
        ? 'This task is too large. Shorten it and try again.'
        : null;
  }

  /// "180 runs over 30 days. You’re asked about renewing 3 days before the
  /// end."
  String _summary() {
    final every = _every.value!, length = _length.value!;
    final runs = (length.inMinutes / every.inMinutes).ceil();
    return '${countWords(runs, 'run')} over ${spanWords(length)}. '
        'You’re asked about renewing ${switch (length.inDays) {
          >= 14 => '3 days before the end',
          >= 3 => '1 day before the end',
          _ => 'at the last run',
        }}.';
  }

  ScheduleTiming? get _timing {
    final every = _every.value!, length = _length.value!;
    final base = _base;
    if (_first == _First.planned &&
        every == base!.every &&
        length == base.length) {
      return null;
    }
    return (every: every, length: length, firstAt: _firstAt);
  }

  bool get _canSend =>
      _check == null &&
      !saving &&
      (_fromBox || _original != null) &&
      _words.isNotEmpty &&
      _wrong == null &&
      _controller.canSchedule(widget.host) &&
      (_isChange || _controller.agent(widget.target!)?.connected == true);

  /// Starts or saves it, unless the AI asks about its text first.
  Future<void> _send({bool checked = false}) async {
    if (!_canSend) return;
    final text = _words;
    String? note;
    if (!checked &&
        _controller.earlier.checksTasks &&
        text != _ready &&
        !(_isChange && text == _original!.trim())) {
      closeKeyboard();
      final check = Object();
      setState(() {
        _check = check;
        _found = null;
      });
      final answer = await _controller.checkTask(text, every: _every.value);
      // The controller sends nothing beside another request.
      while (mounted && identical(_check, check) && _controller.busy) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (!mounted || !identical(_check, check)) return;
      final found = answer.check;
      final asks = found != null && found.verdict != TaskVerdict.pass;
      setState(() {
        _check = null;
        if (asks) _found = found;
      });
      if (asks) return _reveal(_card);
      note = answer.note;
    }
    setState(() => _found = null);
    await run(() => _save(text, note));
    if (mounted && problem != null) _reveal(_why);
  }

  Future<String?> _save(String text, String? note) async {
    final answer = _isChange
        ? await _controller.changeSchedule(
            widget.host,
            _base!,
            text,
            run: _run,
            timing: _timing,
          )
        : await _controller.startSchedule(
            widget.target!,
            text,
            run: _run,
            timing: _timing!,
          );
    if (answer.now case final now? when mounted) _take(now);
    if (answer.problem == null) {
      _sent();
      if (note != null) widget.onNote(note);
    }
    return answer.problem;
  }

  void _sent() => _fromBox
      ? _controller.taskSent(widget.target!)
      : _controller.earlier.typeSchedule(widget.host, _base!.id, '');

  Future<void> _sendOnce() async {
    final text = _words;
    await run(() async {
      final id = await _controller.sendTaskOnce(widget.target!, text, _run);
      if (id != null) {
        _sent();
        return null;
      }
      final problem = _controller.error;
      _controller.clearError();
      return problem ?? 'The request wasn’t sent. Try again.';
    });
    if (mounted && problem != null) _reveal(_why);
  }

  /// Scrolls until [key]'s widget and what is under it are in sight.
  void _reveal(GlobalKey key) =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final shown = key.currentContext;
        if (shown == null || !shown.mounted) return;
        final position = Scrollable.of(shown).position;
        final box = shown.findRenderObject()!;
        final top = RenderAbstractViewport.of(box).getOffsetToReveal(box, 0);
        unawaited(
          glide(position, math.min(top.offset - 12, position.maxScrollExtent)),
        );
      });

  Future<void> _pick() async {
    closeKeyboard();
    final now = _controller.now();
    final last = now.add(Schedule.longestWait);
    final was = _picked ?? now.add(const Duration(hours: 1));
    final day = await showDatePicker(
      context: context,
      initialDate: was.isBefore(now) || was.isAfter(last) ? now : was,
      firstDate: now,
      lastDate: last,
    );
    if (day == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: _picked == null
          ? TimeOfDay(hour: was.hour, minute: 0)
          : TimeOfDay.fromDateTime(was),
    );
    if (time == null || !mounted) return;
    setState(() {
      _first = _First.picked;
      _picked = DateTime(day.year, day.month, day.day, time.hour, time.minute);
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving,
    child: ListenableBuilder(
      listenable: _controller,
      builder: (context, _) => RevealNewContent(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            22,
            6,
            22,
            26 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AbsorbPointer(
                absorbing: _check != null,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: _fields(context),
                ),
              ),
              const SizedBox(height: 18),
              _box(),
              const SizedBox(height: 14),
              if (_found case final found?) ...[
                _question(found),
                const SizedBox(height: 14),
              ],
              _button(),
              if (problem ?? _away case final why?)
                Padding(
                  key: _why,
                  padding: const EdgeInsets.only(top: 10),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      why,
                      key: const ValueKey('sheet-problem'),
                      style: const TextStyle(
                        color: AppColors.amber,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );

  /// Why nothing can be sent now.
  String? get _away => _controller.host(widget.host)?.canSchedule == true
      ? null
      : '${_controller.hostName(widget.host)} isn’t connected.';

  List<Widget> _fields(BuildContext context) {
    final original = _original;
    final reading = !_fromBox && original == null;
    return [
      Text(
        _isChange ? 'Change this schedule' : 'Repeat this task',
        style: sheetTitleText,
      ),
      sheetLabel('Task'),
      const SizedBox(height: 8),
      TextField(
        key: const ValueKey('schedule-text'),
        controller: _text,
        focusNode: _writing,
        readOnly: _check != null,
        enabled: !reading || _text.text.isNotEmpty,
        minLines: 3,
        maxLines: 8,
        keyboardType: TextInputType.multiline,
        textCapitalization: TextCapitalization.sentences,
        onChanged: _written,
        style: const TextStyle(fontSize: 15, height: 1.45),
        decoration: InputDecoration(
          hintText: reading ? 'Reading the text…' : 'What should each run do?',
          contentPadding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        ),
      ),
      if (reading && _unread)
        _textButton('The host didn’t send the text. Try again', () {
          setState(() => _unread = false);
          unawaited(_read(_base!.id));
        })
      else if (original != null && _text.text != original)
        _textButton('Discard my changes', () => _write(original)),
      sheetLabel('How often'),
      const SizedBox(height: 8),
      ..._span('often', _every),
      sheetLabel('For how long'),
      const SizedBox(height: 8),
      ..._span('long', _length),
      sheetLabel('First run'),
      const SizedBox(height: 8),
      _chips([
        if (_isChange)
          _chip(
            'As Planned',
            _first == _First.planned,
            () => _first = _First.planned,
          ),
        _chip('Now', _first == _First.now, () => _first = _First.now),
        ChoiceChip(
          key: const ValueKey('schedule-pick'),
          label: Text(
            _first == _First.picked
                ? scheduleTime(context, _picked!)
                : 'Pick a time',
          ),
          selected: _first == _First.picked,
          onSelected: (_) => unawaited(_pick()),
        ),
      ]),
      sheetLabel('Each run may take'),
      const SizedBox(height: 8),
      _chips([
        for (final run in {
          ...WorkspaceController.taskDeadlines,
          ?_base?.run,
          _run,
        })
          _chip(hourWords(run), _run == run, () => _run = run),
      ]),
    ];
  }

  Widget _textButton(String label, VoidCallback onPressed) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton(
      style: TextButton.styleFrom(padding: EdgeInsets.zero),
      onPressed: onPressed,
      child: Text(label),
    ),
  );

  List<Widget> _span(String name, _Span span) => [
    _chips([
      for (final choice in span.choices)
        _chip(
          span == _every && choice.inDays == 7 ? '1 week' : spanWords(choice),
          span.value == choice && !span.isOther,
          () => span.value = choice,
        ),
      _chip('Other', span.isOther, span.other, key: ValueKey('$name-other')),
    ]),
    if (span.isOther) ...[
      const SizedBox(height: 10),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          SizedBox(
            width: MediaQuery.textScalerOf(context).scale(84),
            child: TextField(
              key: ValueKey('$name-count'),
              controller: span.count,
              focusNode: span.typing,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(3),
              ],
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(isDense: true),
            ),
          ),
          if (span.hours) ...[
            _chip('hours', !span.inDays, () => span.inDays = false),
            _chip('days', span.inDays, () => span.inDays = true),
          ] else
            const Text('days'),
        ],
      ),
    ],
  ];

  Widget _chips(List<Widget> chips) => Wrap(
    spacing: 8,
    // Small ones have the room to touch them as a gap.
    runSpacing: MediaQuery.textScalerOf(context).scale(10) > 13 ? 8 : 0,
    children: chips,
  );

  Widget _chip(
    String label,
    bool selected,
    VoidCallback onSelected, {
    Key? key,
  }) => ChoiceChip(
    key: key,
    label: Text(label),
    selected: selected,
    onSelected: (_) => setState(onSelected),
  );

  Widget _box() {
    final wrong = _wrong;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
      decoration: BoxDecoration(
        color: AppColors.sage,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        wrong ?? _summary(),
        key: const ValueKey('schedule-summary'),
        style: TextStyle(
          fontSize: 13,
          height: 1.5,
          color: wrong == null ? AppColors.ink : AppColors.amber,
        ),
      ),
    );
  }

  Widget _question(TaskCheck found) => TaskCheckCard(
    key: _card,
    found: found,
    agent: providerName(widget.provider),
    margin: EdgeInsets.zero,
    anyway: _isChange ? 'Save Anyway' : 'Start Anyway',
    onTake: (text) {
      _ready = text.trim();
      _write(text);
    },
    onSendInChat: !_fromBox
        ? null
        : () {
            Navigator.pop(context);
            widget.onSendInChat?.call();
          },
    onSendOnce: _isChange || !_controller.canSendTask(widget.target!)
        ? null
        : () => unawaited(_sendOnce()),
    onEdit: () {
      setState(() => _found = null);
      _writing.requestFocus();
    },
    onSendAnyway: _canSend ? () => unawaited(_send(checked: true)) : null,
  );

  Widget _button() => FilledButton(
    key: const ValueKey('sheet-save'),
    onPressed: _canSend ? () => unawaited(_send()) : null,
    child: _check == null
        ? Text(_isChange ? 'Save' : 'Start Schedule')
        : const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox.square(
                dimension: 14,
                child: CircularProgressIndicator(strokeWidth: 1.5),
              ),
              SizedBox(width: 10),
              Flexible(child: Text('Checking…')),
            ],
          ),
  );
}
