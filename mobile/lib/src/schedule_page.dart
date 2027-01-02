import 'dart:async';

import 'package:flutter/material.dart';

import 'account_widgets.dart';
import 'controller.dart';
import 'message_status.dart';
import 'models.dart';
import 'reveal.dart';
import 'schedule_card.dart';
import 'schedule_form.dart';
import 'task_parts.dart';
import 'theme.dart';

Future<void> showSchedule(
  BuildContext context,
  WorkspaceController controller,
  String host,
  String id,
) => Navigator.push(
  context,
  MaterialPageRoute<void>(builder: (_) => _SchedulePage(controller, host, id)),
);

/// [host]'s schedules that no open agent has.
Future<void> showWaitingSchedules(
  BuildContext context,
  WorkspaceController controller,
  String host,
) => Navigator.push(
  context,
  MaterialPageRoute<void>(builder: (_) => _WaitingPage(controller, host)),
);

/// A page over the others.
class _Page extends StatelessWidget {
  const _Page({required this.title, required this.about, required this.rows});
  final String title, about;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.surface,
    body: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 16, 6),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Back',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.chevron_left),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        about,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: smallText,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: RevealNewContent(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: rows,
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Closes a page with the account it is about, also under a sheet.
mixin _OfAccount<T extends StatefulWidget> on State<T> {
  WorkspaceController get _controller;
  late final _context = _controller.snapshot?.context;

  @override
  void initState() {
    super.initState();
    _context;
    _controller.addListener(_follow);
  }

  @override
  void dispose() {
    _controller.removeListener(_follow);
    super.dispose();
  }

  void _follow() {
    final state = _controller.snapshot;
    if (state?.context != _context || state?.enrolled != true) return _close();
    setState(_changed);
  }

  void _close() {
    final route = ModalRoute.of(context);
    if (route?.isActive != true) return;
    route!.isCurrent
        ? Navigator.pop(context)
        : Navigator.of(context).removeRoute(route);
  }

  void _changed();
}

class _WaitingPage extends StatefulWidget {
  const _WaitingPage(this.controller, this.host);
  final WorkspaceController controller;
  final String host;

  @override
  State<_WaitingPage> createState() => _WaitingPageState();
}

class _WaitingPageState extends State<_WaitingPage> with _OfAccount {
  @override
  WorkspaceController get _controller => widget.controller;

  @override
  void _changed() {}

  @override
  Widget build(BuildContext context) {
    final schedules = _controller.waitingSchedules(widget.host);
    return _Page(
      title: 'Schedules',
      about: 'On ${_controller.hostName(widget.host)}',
      rows: [
        if (schedules.isEmpty)
          const Text('No schedule waits for its agent.', style: mutedText),
        for (final schedule in schedules)
          ScheduleCard(
            key: ValueKey(('schedule', schedule.id)),
            controller: _controller,
            host: widget.host,
            schedule: schedule,
          ),
      ],
    );
  }
}

class _SchedulePage extends StatefulWidget {
  const _SchedulePage(this.controller, this.host, this.id);
  final WorkspaceController controller;
  final String host, id;

  @override
  State<_SchedulePage> createState() => _SchedulePageState();
}

class _SchedulePageState extends State<_SchedulePage> with _OfAccount {
  @override
  WorkspaceController get _controller => widget.controller;
  late Schedule? _schedule = _controller.schedule(widget.host, widget.id);

  /// The host doesn't have it any more. The page still says whose it was.
  bool _gone = false;

  /// As it was read last.
  ScheduleDetail? _detail;
  bool _reading = false, _failed = false;

  /// What the last read was about. Another state is read again.
  final _read = <Schedule>{};

  @override
  void initState() {
    super.initState();
    unawaited(_readRuns());
  }

  @override
  void _changed() {
    // Deleted here.
    if (_controller.earlier.deletedSchedule(widget.host, widget.id)) {
      return _close();
    }
    final now = _controller.schedule(widget.host, widget.id);
    _gone = now == null;
    _schedule = now ?? _schedule;
    unawaited(_readRuns());
  }

  Future<void> _readRuns() async {
    final schedule = _schedule;
    if (_controller.host(widget.host)?.canSchedule != true) {
      // It may change while the host is away.
      _read.clear();
      return;
    }
    if (_reading || _gone || schedule == null || _read.contains(schedule)) {
      return;
    }
    _reading = true;
    final detail = await _controller.readSchedule(widget.host, widget.id);
    if (!mounted) return;
    _read
      ..clear()
      ..addAll([schedule, ?detail?.schedule]);
    setState(() {
      _reading = false;
      _failed = detail == null;
      _detail = detail ?? _detail;
    });
    return _readRuns();
  }

  void _again() {
    _read.clear();
    unawaited(_readRuns());
    setState(() => _failed = false);
  }

  Future<void> _decide(ScheduleRun run, MessageAction action) async {
    await askSchedule(context, _controller.decideRun(widget.host, run, action));
    // An older run's state isn't part of the schedule's.
    if (mounted) _again();
  }

  @override
  Widget build(BuildContext context) {
    final schedule = _schedule;
    if (schedule == null) return const SizedBox.shrink();
    final host = widget.host;
    final now = _controller.now();
    final ended = schedule.state == ScheduleState.ended;
    final able = _controller.canSchedule(host);
    final about = scheduledAgentWords(_controller, host, schedule);
    if (_gone) {
      return _Page(
        title: 'Schedule',
        about: about,
        rows: const [Text('This schedule is gone.', style: mutedText)],
      );
    }
    return _Page(
      title: 'Schedule',
      about: about,
      rows: [
        Text(
          _detail?.text ?? schedule.shownText,
          style: const TextStyle(fontSize: 15, height: 1.45),
        ),
        const SizedBox(height: 14),
        QuietCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
          child: Column(
            children: [
              for (final (index, (name, value)) in _facts(
                schedule,
                now,
              ).indexed) ...[
                if (index > 0) const Divider(height: 1),
                _Fact(name, value),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (ended)
          EndedScheduleButtons(
            controller: _controller,
            host: host,
            schedule: schedule,
          )
        else ...[
          if (schedule.senderRemoved) ...[
            const Text(makerRemoved, style: mutedText),
            const SizedBox(height: 10),
          ],
          if (schedule.mayRenew) ...[
            FilledButton(
              onPressed: able ? () => _act(schedule, ScheduleAct.renew) : null,
              child: Text('Renew for ${spanWords(schedule.length)}'),
            ),
            const SizedBox(height: 8),
          ],
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              scheduleButton(
                'Change',
                able
                    ? () => changeSchedule(context, _controller, host, schedule)
                    : null,
              ),
              if (schedule.state == ScheduleState.paused)
                scheduleButton(
                  schedule.senderRemoved ? 'Keep It' : 'Resume',
                  able ? () => _act(schedule, ScheduleAct.resume) : null,
                )
              else
                scheduleButton(
                  'Pause',
                  able ? () => _act(schedule, ScheduleAct.pause) : null,
                ),
              EndScheduleButton(
                onPressed: able
                    ? () => endSchedule(context, _controller, host, schedule)
                    : null,
              ),
            ],
          ),
        ],
        ..._runs(schedule, now, able),
      ],
    );
  }

  Future<void> _act(Schedule schedule, ScheduleAct act) => askSchedule(
    context,
    _controller.actOnSchedule(widget.host, schedule, act),
  );

  /// "Today, 1:00 PM" or "Jan 31, 9:00 AM".
  String _time(DateTime time, DateTime now) {
    final day = switch (daysUntil(time, now)) {
      0 => 'Today',
      1 => 'Tomorrow',
      -1 => 'Yesterday',
      _ => scheduleDay(context, time),
    };
    return '$day, ${clockTime(context, time)}';
  }

  /// The device it was ended on. Its time came without one.
  String _on(String? device) => device == null
      ? ''
      : ', on ${_controller.snapshot?.nameOf(device) ?? 'another device'}';

  List<(String, String)> _facts(Schedule schedule, DateTime now) {
    final ended = schedule.state == ScheduleState.ended;
    final next = schedule.state == ScheduleState.paused
        ? 'None while paused'
        : switch ((schedule.waits, schedule.nextAt)) {
            (final waits?, _) => capital(waits.reason.waits),
            (_, final next?) => _time(next, now),
            _ => null,
          };
    return [
      if (!ended && next != null) ('Next run', next),
      (
        'Repeats',
        '${everyWords(schedule.every)}, ${spanWords(schedule.run)} each',
      ),
      if (schedule.endedAt case final at?)
        ('Ended', scheduleTime(context, at) + _on(schedule.endedBy))
      else
        ('Ends', scheduleTime(context, schedule.endsAt)),
      ('So far', runCounts(schedule)),
      if (schedule.lastMissed case final missed?)
        ('Last missed', '${_time(missed.at, now)}. ${missed.reason.missed}'),
    ];
  }

  List<Widget> _runs(Schedule schedule, DateTime now, bool able) {
    final runs = _detail?.runs ?? [?schedule.last];
    if (runs.isEmpty && _detail != null && !_failed) return const [];
    return [
      const SizedBox(height: 20),
      const Text(
        'Runs',
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: AppColors.muted,
        ),
      ),
      const SizedBox(height: 8),
      if (runs.isNotEmpty)
        QuietCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
          child: Column(
            children: [
              for (final (index, run) in runs.indexed) ...[
                if (index > 0) const Divider(height: 1),
                _Run(
                  key: ValueKey(('run', run.task.id)),
                  run,
                  _time(run.task.createdAt, now),
                  able ? (action) => _decide(run, action) : null,
                ),
              ],
            ],
          ),
        ),
      if (_detail == null && _reading)
        const Padding(
          padding: EdgeInsets.all(16),
          child: Center(
            child: SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        ),
      if (_failed && !_reading) ...[
        const SizedBox(height: 8),
        Ends(
          const Text('The host didn’t send the runs.', style: mutedText),
          TextButton(onPressed: _again, child: const Text('Try again')),
        ),
      ],
    ];
  }
}

class _Fact extends StatelessWidget {
  const _Fact(this.name, this.value);
  final String name, value;

  @override
  Widget build(BuildContext context) {
    final label = Text(name, style: mutedText);
    final large = MediaQuery.textScalerOf(context).scale(10) > 13;
    final words = Text(
      value,
      textAlign: large ? TextAlign.start : TextAlign.end,
      style: const TextStyle(
        fontSize: 13,
        height: 1.5,
        fontWeight: FontWeight.w600,
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: large
          ? SizedBox(
              width: double.infinity,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [label, words],
              ),
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                label,
                const SizedBox(width: 20),
                Expanded(child: words),
              ],
            ),
    );
  }
}

/// A run inside its schedule, with what came of it.
class _Run extends StatelessWidget {
  const _Run(this.run, this.time, this.onDecide, {super.key});
  final ScheduleRun run;
  final String time;
  final ValueChanged<MessageAction>? onDecide;

  @override
  Widget build(BuildContext context) {
    final task = run.task;
    final answer = Schedule.cut(run.answer?.trim() ?? '');
    final reason = task.reason ?? '';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Ends(
            StatusPill(task.status.label, statusColor(task.status)),
            Text(time, style: smallText),
          ),
          if (answer.isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(answer, style: const TextStyle(fontSize: 14, height: 1.45)),
          ] else if (reason.isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(capital(reason), style: mutedText),
          ],
          if (task.needsDecision)
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                alignment: WrapAlignment.end,
                children: [
                  for (final action in task.actions)
                    TaskAction.decision(
                      action,
                      onPressed: onDecide == null
                          ? null
                          : () => onDecide!(action),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
