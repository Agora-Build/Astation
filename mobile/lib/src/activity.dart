import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'account_project.dart';
import 'account_widgets.dart';
import 'controller.dart';
import 'gateway.dart';
import 'message_status.dart';
import 'models.dart';
import 'note.dart';
import 'theme.dart';

/// The time for an item of today, with its date for an earlier one.
String activityTime(
  DateTime created,
  DateTime now,
  MaterialLocalizations dates,
) {
  final local = created.toLocal();
  final time = dates.formatTimeOfDay(TimeOfDay.fromDateTime(local));
  return DateUtils.isSameDay(local, now)
      ? time
      : '${dates.formatShortMonthDay(local)} · $time';
}

/// A project's Activity: its messages and tasks, newest first, each with its
/// step bar and the decisions that apply. Each host lists its own items, sent
/// and received, so either host of a pair answers for an item.
class ProjectActivity extends StatefulWidget {
  const ProjectActivity({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.project,
    required this.hosts,
    required this.title,
  });
  final WorkspaceController controller;

  /// The manager's state the page opened on.
  final WorkspaceSnapshot reviewed;
  final AccountProject project;

  /// Every paired host's name by its ID.
  final Map<String, String> hosts;

  /// The page's title, which notes show under.
  final GlobalKey title;

  @override
  State<ProjectActivity> createState() => _ProjectActivityState();
}

class _ProjectActivityState extends State<ProjectActivity> {
  final _list = ActivityList();

  /// The `seq` each host has been read up to.
  final _cursors = <String, int>{};

  /// A host has answered, or the project has none to ask.
  bool _read = false;

  /// A read or a decision is on its way.
  bool _busy = true;

  bool get _current =>
      mounted && managesAccount(widget.controller, widget.reviewed);

  bool get _idle => _current && !_busy;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// Reads each host on from its cursor: everything at first, and what
  /// changed since after a decision.
  Future<void> _load() async {
    final hosts = widget.project.hosts;
    for (final host in hosts) {
      try {
        await _readHost(host);
      } catch (_) {
        // One host that answers is enough.
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _read = _read || hosts.isEmpty;
    });
  }

  /// Pages are in ascending `seq`, so the newest items are on the last one:
  /// the read goes on to the end.
  Future<void> _readHost(String host) async {
    final reviewed = widget.reviewed;
    while (_current) {
      final after = _cursors[host] ?? 0;
      final ActivityAnswer answer;
      try {
        answer = await widget.controller.gateway.projectActivity(
          reviewed.context,
          reviewed.account!.id,
          host,
          widget.project.id,
          after,
        );
      } on GatewayFailure catch (failure) {
        if (failure.code != ActivityList.staleTarget || after == 0) rethrow;
        _cursors[host] = 0;
        continue;
      }
      if (!_current) return;
      setState(() {
        for (final entry in answer.entries) {
          _list.take(entry, host);
        }
        _read = true;
      });
      _cursors[host] = math.max(after, answer.next);
      // A cursor that doesn't move would read the same page again.
      if (!answer.more || answer.next <= after) return;
    }
  }

  void _retry() {
    setState(() => _busy = true);
    unawaited(_load());
  }

  /// Station reaches the host. Not while its status is unknown.
  bool _online(String host) =>
      widget.controller.snapshot?.hosts
          .where((row) => row.id == host)
          .firstOrNull
          ?.status
          .reachable ??
      false;

  /// One decision, then the hosts read again: the row changes where it is.
  Future<void> _perform(MessageAction action, ActivityEntry entry) async {
    final to = entry.sendTo(_online);
    if (!_idle || to == null) return;
    final reviewed = widget.reviewed;
    setState(() => _busy = true);
    try {
      await widget.controller.gateway.sendWorkRequest(
        reviewed.context,
        reviewed.account!.id,
        to,
        entry.id,
        action.request,
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      showNote(
        context,
        error is GatewayFailure ? error.message : ActivityList.notSent,
        problem: true,
        below: widget.title,
      );
      return;
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final entries = _list.entries;
    if (entries.isEmpty && !_read) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_busy)
            const LinearProgressIndicator()
          else ...[
            const Text(ActivityList.unread, style: mutedText),
            TextButton(onPressed: _retry, child: const Text('Try again')),
          ],
        ],
      );
    }
    final hosts = widget.hosts;
    final now = DateTime.now();
    final dates = MaterialLocalizations.of(context);
    return AccountCard(
      empty: widget.project.messaging
          ? ActivityList.none
          : ActivityList.messagingOff,
      rows: [
        for (final entry in entries)
          _Row(
            key: ValueKey('entry-${entry.row}'),
            entry: entry,
            route: entry.route(hosts),
            line: entry.line(hosts),
            time: activityTime(entry.createdAt, now, dates),
            onAction: _idle ? (action) => _perform(action, entry) : null,
          ),
      ],
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    super.key,
    required this.entry,
    required this.route,
    required this.line,
    required this.time,
    required this.onAction,
  });
  final ActivityEntry entry;

  /// "Truck → Genie", "Paused · needs a decision"
  final String route, line;
  final String time;

  /// Null while a read or a decision is on its way.
  final ValueChanged<MessageAction>? onAction;

  @override
  Widget build(BuildContext context) {
    final actions = entry.actions;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AccountRow(
          title: '${entry.kind.label} · $route',
          sub: entry.shortId,
          trailing: Text(time, style: smallText),
        ),
        if (entry.steps.isNotEmpty) ...[
          _Steps(entry),
          const SizedBox(height: 4),
        ],
        Text(
          line,
          style: entry.status == MessageStatus.paused
              ? smallText.copyWith(color: AppColors.amber)
              : smallText,
        ),
        if (actions.isNotEmpty)
          Wrap(
            spacing: 8,
            children: [
              for (final action in actions)
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(44, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: onAction == null ? null : () => onAction!(action),
                  child: Text(
                    action.title,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
            ],
          ),
        // A button's tap area already reaches 6 below it.
        SizedBox(height: actions.isEmpty ? 12 : 6),
      ],
    );
  }
}

/// An item's steps as segments, filled up to the one it is at. The line under
/// the bar says the same in words.
class _Steps extends StatelessWidget {
  const _Steps(this.entry);
  final ActivityEntry entry;

  @override
  Widget build(BuildContext context) {
    final current = entry.current;
    return ExcludeSemantics(
      child: Row(
        key: const ValueKey('steps'),
        children: [
          for (var step = 0; step < entry.steps.length; step++) ...[
            if (step > 0) const SizedBox(width: 4),
            Expanded(
              child: Container(
                height: 4,
                decoration: BoxDecoration(
                  color: step > current
                      ? AppColors.line
                      : step == current && entry.waiting
                      ? AppColors.amber
                      : AppColors.live,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
