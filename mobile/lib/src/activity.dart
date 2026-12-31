import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'account_group.dart';
import 'account_widgets.dart';
import 'controller.dart';
import 'gateway.dart';
import 'message_status.dart';
import 'models.dart';
import 'note.dart';
import 'theme.dart';

/// The time for an item of today, with its date for an earlier one, and the
/// phone's time zone: "10:41 PM PST".
String activityTime(
  DateTime created,
  DateTime now,
  MaterialLocalizations dates, {
  bool use24Hour = false,
}) {
  final local = created.toLocal();
  final time =
      '${dates.formatTimeOfDay(TimeOfDay.fromDateTime(local), alwaysUse24HourFormat: use24Hour)}'
      ' ${local.timeZoneName}';
  return DateUtils.isSameDay(local, now)
      ? time
      : '${dates.formatShortMonthDay(local)} · $time';
}

/// A group's Activity: its messages and tasks, newest first, each with its
/// step bar and the decisions that apply. Each host lists its own items, sent
/// and received, so either host of a pair answers for an item.
class GroupActivity extends StatefulWidget {
  const GroupActivity({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.group,
    required this.hosts,
    required this.title,
  });
  final WorkspaceController controller;

  /// The manager's state the page opened on.
  final WorkspaceSnapshot reviewed;
  final AccountGroup group;

  /// Every paired host's name by its ID.
  final Map<String, String> hosts;

  /// The page's title, which notes show under.
  final GlobalKey title;

  @override
  State<GroupActivity> createState() => _GroupActivityState();
}

class _GroupActivityState extends State<GroupActivity> {
  final _list = ActivityList();

  /// The `seq` each host has been read up to.
  final _cursors = <String, int>{};

  /// What each host had told of its changes when it was last read.
  final _heard = <String, int>{};

  /// A host has answered, or the group has none to ask.
  bool _read = false;

  /// The hosts that haven't answered since the page opened.
  List<String> _unread = const [];

  /// A read or a decision is on its way.
  bool _busy = true;

  bool get _current =>
      mounted && managesAccount(widget.controller, widget.reviewed);

  bool get _idle => _current && !_busy;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_follow);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_follow);
    super.dispose();
  }

  int _changes(String host) =>
      widget.controller.host(host)?.activityChanges ?? 0;

  /// Reads on from a connected host that says an item changed.
  void _follow() {
    if (!_idle) return;
    final changed = [
      for (final host in widget.group.hosts)
        if (_connected(host) && _changes(host) != (_heard[host] ?? 0)) host,
    ];
    if (changed.isEmpty) return;
    _busy = true;
    unawaited(_load(changed: changed));
  }

  /// Reads each host on from its cursor: everything at first, and what
  /// changed since after a decision. The hosts this phone isn't connected to
  /// come last: the device asks the owner once for all of them, and a no ends
  /// the read. After a decision only the host it went [to] is read with the
  /// connected ones, so nothing is asked for that. [changed]: only these.
  Future<void> _load({String? to, List<String>? changed}) async {
    final hosts = widget.group.hosts;
    final reading =
        changed ??
        [
          ...hosts.where(_connected),
          for (final host in hosts)
            if (!_connected(host) &&
                (to == null ? !_offline(host) : host == to))
              host,
        ];
    for (final host in reading) {
      try {
        await _readHost(host);
      } on GatewayFailure catch (failure) {
        if (failure.code == ActivityList.declined) break;
      } catch (_) {
        // The page says which hosts aren't shown.
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _read = _read || hosts.isEmpty;
      _unread = [
        for (final host in hosts)
          if (!_cursors.containsKey(host)) host,
      ];
    });
    _follow();
  }

  /// Pages are in ascending `seq`, so the newest items are on the last one:
  /// the read goes on to the end.
  Future<void> _readHost(String host) async {
    final reviewed = widget.reviewed;
    _heard[host] = _changes(host);
    while (_current) {
      final after = _cursors[host] ?? 0;
      final ActivityAnswer answer;
      try {
        answer = await widget.controller.gateway.groupActivity(
          reviewed.context,
          reviewed.account!.id,
          host,
          widget.group.id,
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

  HostStatus? _status(String host) => widget.controller.host(host)?.status;

  bool _connected(String host) => _status(host) == HostStatus.connected;

  bool _offline(String host) => _status(host) == HostStatus.offline;

  /// One decision, then the hosts read again: the row changes where it is.
  Future<void> _perform(MessageAction action, ActivityEntry entry) async {
    if (!_idle) return;
    final to = entry.sendTo(_status);
    if (to == null) {
      showNote(
        context,
        ActivityList.notSent,
        problem: true,
        below: widget.title,
      );
      return;
    }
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
    await _load(to: to);
  }

  @override
  Widget build(BuildContext context) {
    final entries = _list.entries;
    final hosts = widget.hosts;
    final away = [
      for (final host in _unread)
        if (!_connected(host)) hosts[host] ?? host,
    ];
    final now = DateTime.now();
    final dates = MaterialLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!_read && _busy)
          const LinearProgressIndicator()
        else if (_unread.isNotEmpty) ...[
          if (away.length < _unread.length)
            const Text(ActivityList.unread, style: mutedText),
          if (away.isNotEmpty)
            Text(ActivityList.notShown(away), style: mutedText),
          if (_unread.every(_offline))
            const SizedBox(height: 10)
          else
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: _busy ? null : _retry,
                child: const Text('Try again'),
              ),
            ),
        ],
        if (_read)
          AccountCard(
            empty: widget.group.messaging
                ? ActivityList.none
                : ActivityList.messagingOff,
            rows: [
              for (final entry in entries)
                _Row(
                  key: ValueKey('entry-${entry.row}'),
                  entry: entry,
                  route: entry.route(hosts),
                  line: entry.line(hosts),
                  time: activityTime(
                    entry.createdAt,
                    now,
                    dates,
                    use24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
                  ),
                  onAction: _idle ? (action) => _perform(action, entry) : null,
                ),
            ],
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
