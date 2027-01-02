import 'package:flutter/material.dart';

import 'agent_auth.dart' show providerName;
import 'controller.dart';
import 'models.dart';
import 'note.dart';
import 'schedule_form.dart';
import 'schedule_page.dart';
import 'task_parts.dart';
import 'theme.dart';

/// "no agent is running" as the start of a line.
String capital(String words) =>
    '${words[0].toUpperCase()}${words.substring(1)}';

String countWords(int count, String word) =>
    '$count $word${count == 1 ? '' : 's'}';

/// "4 hours" or "1 day".
String spanWords(Duration span) {
  final minutes = span.inMinutes;
  if (minutes % Duration.minutesPerDay == 0) {
    return countWords(span.inDays, 'day');
  }
  return hourWords(span);
}

/// How long a run may take: "24 hours".
String hourWords(Duration span) => span.inMinutes % 60 == 0
    ? countWords(span.inHours, 'hour')
    : countWords(span.inMinutes, 'minute');

/// "Every 4 hours", "Every day" or "Every 2 weeks".
String everyWords(Duration every) {
  final weeks = every.inMinutes % (7 * Duration.minutesPerDay) == 0;
  final words = weeks
      ? countWords(every.inDays ~/ 7, 'week')
      : spanWords(every);
  return 'Every ${words.startsWith('1 ') ? words.substring(2) : words}';
}

String scheduleDay(BuildContext context, DateTime time) =>
    MaterialLocalizations.of(context).formatShortMonthDay(time.toLocal());

/// "Jan 31, 9:00 AM"
String scheduleTime(BuildContext context, DateTime time) =>
    '${scheduleDay(context, time)}, ${clockTime(context, time)}';

/// Days of the calendar, 1 for tomorrow. Also when the clocks change.
int daysUntil(DateTime time, DateTime now) =>
    (DateUtils.dateOnly(time.toLocal())
                .difference(DateUtils.dateOnly(now.toLocal()))
                .inHours /
            24)
        .round();

/// "at 1:00 PM" on the day it is [now], else "Jan 3, 1:00 PM".
String _at(BuildContext context, DateTime time, DateTime now) =>
    DateUtils.isSameDay(time.toLocal(), now.toLocal())
    ? 'at ${clockTime(context, time)}'
    : scheduleTime(context, time);

/// "All 412 tests passed.", or "Paused · failed" as the Tasks tab says it.
String _outcome(ScheduleRun run) {
  final answer = (run.answer ?? '')
      .split('\n')
      .map(plainLine)
      .where((line) => line.isNotEmpty)
      .firstOrNull;
  return answer ?? run.task.line(const {});
}

/// "162 runs so far: 156 done, 2 failed, 4 missed."
String _soFar(Schedule schedule) =>
    '${countWords(schedule.done + schedule.failed + schedule.missed, 'run')} '
    'so far: ${runCounts(schedule)}.';
String runCounts(Schedule schedule) =>
    '${schedule.done} done, ${schedule.failed} failed, '
    '${schedule.missed} missed';

/// "Claude in Vox on Genie"
String scheduledAgentWords(
  WorkspaceController controller,
  String host,
  Schedule schedule,
) => [
  providerName(schedule.provider),
  if (schedule.folder.isNotEmpty) 'in ${schedule.folder}',
  'on ${controller.hostName(host)}',
].join(' ');

/// Sends a request about a schedule, and shows why it failed.
Future<void> askSchedule(
  BuildContext context,
  Future<ScheduleAnswer> answer,
) async {
  final (:problem, now: _) = await answer;
  if (problem != null && context.mounted) {
    showNote(context, problem, problem: true);
  }
}

Future<void> endSchedule(
  BuildContext context,
  WorkspaceController controller,
  String host,
  Schedule schedule,
) async {
  final end = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: const Text('End this schedule?'),
      content: const Text(
        'No further runs start. A run that has already started goes on.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('End Schedule'),
        ),
      ],
    ),
  );
  if (end != true || !context.mounted) return;
  await askSchedule(
    context,
    controller.actOnSchedule(
      host,
      // It may have changed under the question.
      controller.schedule(host, schedule.id) ?? schedule,
      ScheduleAct.end,
    ),
  );
}

const makerRemoved = 'The device that made this schedule was removed. Keep it?';

/// What a schedule is at: its pill's words and color.
(String, Color) scheduleState(Schedule schedule, DateTime now) {
  if (schedule.state == ScheduleState.ended) return ('Ended', AppColors.muted);
  if (schedule.asksRenewal) {
    return (
      switch (daysUntil(schedule.endsAt, now)) {
        <= 0 => 'Ends today',
        1 => 'Ends tomorrow',
        final days => 'Ends in $days days',
      },
      AppColors.amber,
    );
  }
  return schedule.state == ScheduleState.paused
      ? ('Paused', AppColors.amber)
      : (everyWords(schedule.every), AppColors.live);
}

/// Two words or widgets at the ends of a line, or under each other.
class Ends extends StatelessWidget {
  const Ends(this.start, this.end, {super.key});
  final Widget start, end;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 10,
      runSpacing: 4,
      children: [start, end],
    ),
  );
}

/// A schedule by the box of its agent's Tasks tab. A tap opens its page.
class ScheduleCard extends StatelessWidget {
  const ScheduleCard({
    super.key,
    required this.controller,
    required this.host,
    required this.schedule,
  });
  final WorkspaceController controller;
  final String host;
  final Schedule schedule;

  static const _quiet = TextStyle(fontSize: 12, color: AppColors.muted);

  @override
  Widget build(BuildContext context) {
    final now = controller.now();
    final ended = schedule.state == ScheduleState.ended;
    final asks = schedule.asksRenewal && !ended;
    final (label, color) = scheduleState(schedule, now);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        color: asks ? const Color(0xFFFBF8EF) : AppColors.paper,
        shape: RoundedRectangleBorder(
          side: BorderSide(
            color: asks ? const Color(0xFFEAD9B2) : AppColors.line,
          ),
          borderRadius: BorderRadius.circular(18),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => showSchedule(context, controller, host, schedule.id),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Ends(
                  StatusPill(label, color),
                  Text(_corner(context, now), style: _quiet),
                ),
                const SizedBox(height: 10),
                Text(
                  schedule.shownText,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 15, height: 1.45),
                ),
                ..._below(context, now),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _corner(BuildContext context, DateTime now) {
    if (schedule.state == ScheduleState.ended) {
      return schedule.endedEarly(now)
          ? ''
          : scheduleTime(context, schedule.endsAt);
    }
    if (schedule.asksRenewal) return scheduleTime(context, schedule.endsAt);
    if (schedule.state == ScheduleState.paused) {
      return 'ends ${scheduleDay(context, schedule.endsAt)}';
    }
    if (schedule.waits != null) return 'waits';
    if (now.isBefore(schedule.startsAt)) return '';
    return switch (schedule.nextAt) {
      final next? => 'next ${_at(context, next, now)}',
      null => '',
    };
  }

  List<Widget> _below(BuildContext context, DateTime now) {
    final able = controller.canSchedule(host);
    VoidCallback? act(ScheduleAct act) => able
        ? () => askSchedule(
            context,
            controller.actOnSchedule(host, schedule, act),
          )
        : null;
    if (schedule.state == ScheduleState.ended) {
      return [
        const SizedBox(height: 10),
        EndedScheduleButtons(
          controller: controller,
          host: host,
          schedule: schedule,
        ),
      ];
    }
    if (schedule.asksRenewal) {
      return [
        const SizedBox(height: 7),
        Text(_soFar(schedule), style: _quiet),
        const SizedBox(height: 10),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44)),
          onPressed: act(ScheduleAct.renew),
          child: Text('Renew for ${spanWords(schedule.length)}'),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            scheduleButton(
              'Change',
              able
                  ? () => changeSchedule(context, controller, host, schedule)
                  : null,
            ),
            scheduleButton('Let It End', act(ScheduleAct.letEnd)),
          ],
        ),
      ];
    }
    if (schedule.senderRemoved) {
      return [
        const SizedBox(height: 7),
        const Text(makerRemoved, style: _quiet),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            scheduleButton('Keep It', act(ScheduleAct.resume)),
            EndScheduleButton(
              onPressed: able
                  ? () => endSchedule(context, controller, host, schedule)
                  : null,
            ),
          ],
        ),
      ];
    }
    final active = schedule.state == ScheduleState.active;
    final begun = !now.isBefore(schedule.startsAt);
    return [
      if (active) ...[
        if (begun) ...[
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value:
                  now.difference(schedule.startsAt).inMinutes /
                  schedule.endsAt.difference(schedule.startsAt).inMinutes,
              minHeight: 5,
              color: AppColors.olive,
              backgroundColor: AppColors.line,
            ),
          ),
        ],
        const SizedBox(height: 8),
        Ends(
          Text(
            begun
                ? _day(now)
                : 'Starts ${_at(context, schedule.startsAt, now)}',
            style: _quiet,
          ),
          Text('ends ${scheduleDay(context, schedule.endsAt)}', style: _quiet),
        ),
      ],
      if (_latest(context, now) case final latest?)
        Padding(
          padding: const EdgeInsets.only(top: 7),
          child: Text(
            latest,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13, height: 1.45),
          ),
        ),
    ];
  }

  /// "Day 7 of 30", also once it was renewed.
  String _day(DateTime now) {
    final days =
        (schedule.endsAt.difference(schedule.startsAt).inMinutes /
                Duration.minutesPerDay)
            .ceil();
    final day = now.difference(schedule.startsAt).inDays + 1;
    return 'Day ${day > days ? days : day} of $days';
  }

  String? _latest(BuildContext context, DateTime now) {
    if (schedule.waits case final waits?
        when schedule.state == ScheduleState.active) {
      return 'Waits: ${waits.reason.waits}.';
    }
    final last = schedule.last;
    if (last == null) return null;
    final at = DateUtils.isSameDay(last.at.toLocal(), now.toLocal())
        ? clockTime(context, last.at)
        : scheduleTime(context, last.at);
    return '$at: ${_outcome(last)}';
  }
}

Widget scheduleButton(String label, VoidCallback? onPressed) => OutlinedButton(
  style: OutlinedButton.styleFrom(
    backgroundColor: AppColors.surface,
    padding: const EdgeInsets.symmetric(horizontal: 16),
  ),
  onPressed: onPressed,
  child: Text(label),
);

/// It asks before anything ends.
class EndScheduleButton extends StatelessWidget {
  const EndScheduleButton({super.key, required this.onPressed});
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => TextButton(
    style: TextButton.styleFrom(
      minimumSize: const Size(44, 44),
      foregroundColor: Theme.of(context).colorScheme.error,
    ),
    onPressed: onPressed,
    child: const Text('End Schedule'),
  );
}

class EndedScheduleButtons extends StatelessWidget {
  const EndedScheduleButtons({
    super.key,
    required this.controller,
    required this.host,
    required this.schedule,
  });
  final WorkspaceController controller;
  final String host;
  final Schedule schedule;

  @override
  Widget build(BuildContext context) {
    final target = controller.scheduledAgent(host, schedule);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        scheduleButton(
          'Start Again',
          target != null && controller.canSchedule(host)
              ? () => startAgain(context, controller, target, schedule)
              : null,
        ),
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(44, 44),
            foregroundColor: AppColors.muted,
          ),
          onPressed: () => controller.deleteSchedule(host, schedule),
          child: const Text('Delete'),
        ),
      ],
    );
  }
}

/// On a host's card: how many of its schedules no open agent has.
class WaitingSchedules extends StatelessWidget {
  const WaitingSchedules({
    super.key,
    required this.controller,
    required this.host,
  });
  final WorkspaceController controller;
  final String host;

  @override
  Widget build(BuildContext context) {
    final waiting = controller.waitingSchedules(host);
    if (waiting.isEmpty) return const SizedBox.shrink();
    return InkWell(
      key: ValueKey('host-schedules-$host'),
      borderRadius: BorderRadius.circular(8),
      onTap: () => waiting.length == 1
          ? showSchedule(context, controller, host, waiting.single.id)
          : showWaitingSchedules(context, controller, host),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: Row(
          children: [
            const Icon(Icons.repeat_rounded, size: 15, color: AppColors.amber),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                waiting.length == 1
                    ? '1 schedule waits for its agent'
                    : '${waiting.length} schedules wait for their agents',
                style: const TextStyle(fontSize: 12, color: AppColors.amber),
              ),
            ),
            const Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: AppColors.muted,
            ),
          ],
        ),
      ),
    );
  }
}
