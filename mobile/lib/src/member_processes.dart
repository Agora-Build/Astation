import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'theme.dart';
import 'reveal.dart';

class MemberProcessesPage extends StatefulWidget {
  const MemberProcessesPage({
    super.key,
    required this.controller,
    required this.reviewed,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;

  @override
  State<MemberProcessesPage> createState() => _MemberProcessesPageState();
}

class _MemberProcessesPageState extends State<MemberProcessesPage> {
  List<ProcessMember> members = [];
  MemberProcessReview? review;
  final editor = TextEditingController();
  String? message;
  String? checkedMember;
  List<MemberProcessReport> reports = [];
  static int nextCheck = 0;
  int? liveCheck;
  bool busy = false;
  final slot = RegExp(r'^[A-Za-z0-9._:-]{1,128}$');
  final process = RegExp(r'^[A-Za-z0-9_-]{21}[AQgw]$');

  bool get current {
    if (!mounted) return false;
    final state = widget.controller.snapshot;
    return state != null &&
        state.context == widget.reviewed.context &&
        state.account?.id == widget.reviewed.account?.id &&
        state.deviceId == widget.reviewed.deviceId &&
        state.deviceListGenesis == widget.reviewed.deviceListGenesis &&
        state.managesDeviceList &&
        state.enrolled;
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    final id = liveCheck;
    if (id != null) {
      unawaited(
        widget.controller.gateway
            .cancelMemberProcessCheck(widget.reviewed.context, id)
            .catchError((Object _) {}),
      );
    }
    editor.dispose();
    super.dispose();
  }

  Future<void> operation(
    Future<void> Function(AstationGateway, String, String) action,
  ) async {
    if (busy || !current || !widget.controller.foreground) return;
    setState(() {
      busy = true;
      message = null;
      checkedMember = null;
      reports = [];
    });
    try {
      await action(
        widget.controller.gateway,
        widget.reviewed.context,
        widget.reviewed.account!.id,
      );
    } catch (e) {
      if (current) {
        review = null;
        message = e is GatewayFailure
            ? e.message
            : 'Reopen the process review to try again.';
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> load() => operation((gateway, context, owner) async {
    final rows = await gateway.processMembers(context, owner);
    if (current) {
      members = rows;
      review = null;
    }
  });

  Future<void> open(ProcessMember row) => operation((
    gateway,
    context,
    owner,
  ) async {
    final result = await gateway.reviewMemberProcesses(context, owner, row.id);
    if (!current) return;
    review = result;
    final initial = [...result.previous];
    if (result.localProcess case final String pid) {
      initial.removeWhere((line) => line.startsWith('phone '));
      initial.add('phone $pid');
    }
    editor.text = (initial..sort()).join('\n');
  });

  Future<void> check(ProcessMember row) =>
      operation((gateway, context, owner) async {
        final id = ++nextCheck;
        liveCheck = id;
        try {
          final result = await gateway.checkMemberProcesses(
            context,
            owner,
            row.id,
            id,
          );
          if (current && widget.controller.foreground) {
            checkedMember = row.id;
            reports = result;
          }
        } finally {
          liveCheck = null;
        }
      });

  List<String>? rows(MemberProcessReview review) {
    final names = <String>{};
    final entries = <String>[];
    for (final line in editor.text.split('\n')) {
      if (line.trim().isEmpty) continue;
      final fields = line.trim().split(RegExp(r'\s+'));
      if (entries.length == 4096 ||
          fields.length != 2 ||
          !slot.hasMatch(fields[0]) ||
          !process.hasMatch(fields[1]) ||
          !names.add(fields[0])) {
        return null;
      }
      entries.add(fields.join(' '));
    }
    if (entries.isEmpty ||
        (review.localProcess != null &&
            !entries.contains('phone ${review.localProcess}'))) {
      return null;
    }
    return entries..sort();
  }

  Future<void> save(MemberProcessReview reviewed, List<String> lines) =>
      operation((gateway, context, owner) async {
        await gateway.acceptMemberProcesses(context, owner, reviewed.id, lines);
        if (!current) return;
        review = null;
        editor.clear();
        members = [
          for (final member in members)
            if (member.id == reviewed.member)
              ProcessMember(member.id, 'reviewed')
            else
              member,
        ];
        message = 'Process list saved for ${reviewed.member}.';
      });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final row = review;
      final authorized = current && widget.controller.foreground;
      final enabled = authorized && !busy;
      final entries = row == null ? null : rows(row);
      final chosen = entries?.toSet();
      final removed = chosen == null
          ? <String>[]
          : row!.previous.where((line) => !chosen.contains(line)).toList();
      return Scaffold(
        appBar: AppBar(title: const Text('Device processes')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 600),
              child: RevealNewContent(
                child: ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    if (!authorized)
                      const Text('Reopen the review on the managing account.')
                    else ...[
                      if (busy) const LinearProgressIndicator(),
                      if (message != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Text(message!),
                        ),
                      if (row == null) ...[
                        if (members.isEmpty && !busy)
                          TextButton(
                            onPressed: load,
                            child: const Text('Refresh devices'),
                          ),
                        for (final member in members) ...[
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(member.id),
                            subtitle: Text(switch (member.status) {
                              'reviewed' => 'Reviewed for this device list',
                              'processChanged' =>
                                'This phone has a new process ID',
                              'listChanged' => 'Device list changed',
                              'expired' => 'Service expired',
                              _ => 'Needs review',
                            }),
                            trailing: switch (member.status) {
                              'reviewed' || 'processChanged' => TextButton(
                                onPressed: enabled ? () => check(member) : null,
                                child: const Text('Check live'),
                              ),
                              'expired' => null,
                              _ => const Icon(Icons.chevron_right),
                            },
                            onTap: enabled && member.status != 'expired'
                                ? () => open(member)
                                : null,
                          ),
                          if (checkedMember == member.id)
                            for (final report in reports)
                              ListTile(
                                dense: true,
                                title: Text(report.slot),
                                subtitle: SelectableText(report.process),
                                trailing: Text(
                                  report.answered ? 'Answered' : 'No reply',
                                ),
                              ),
                        ],
                      ] else ...[
                        SelectableText(
                          row.member,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        Text(
                          'Device list revision ${row.revision} · ${row.station}',
                        ),
                        const SizedBox(height: 18),
                        const Text(
                          'Include every process using this member key, even if it is offline. Enter one slot name and process ID per line.',
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: editor,
                          enabled: enabled,
                          minLines: 3,
                          maxLines: 8,
                          maxLength: 1048576,
                          autocorrect: false,
                          enableSuggestions: false,
                          style: const TextStyle(
                            fontFamily: 'PlexMono',
                            fontSize: 13,
                          ),
                          onChanged: (_) => setState(() {}),
                          decoration: InputDecoration(
                            labelText: 'Processes',
                            counterText: '',
                            helperText: 'Find a phone’s slot and ID in Devices and Security → This Phone → Device compatibility.',
                            helperMaxLines: 2,
                            errorText: entries == null
                                ? 'Use a unique slot and a valid process ID for each row.'
                                : null,
                          ),
                        ),
                        if (removed.isNotEmpty) ...[
                          const SectionLabel(
                            'Previously approved rows being removed',
                          ),
                          SelectableText(removed.join('\n')),
                        ],
                        if (row.incidents.isNotEmpty) ...[
                          const SectionLabel('Reported conflicts'),
                          SelectableText(row.incidents.join('\n\n')),
                        ],
                        const SizedBox(height: 18),
                        FilledButton(
                          onPressed: enabled && entries != null
                              ? () => save(row, entries)
                              : null,
                          child: const Text('Approve list'),
                        ),
                        TextButton(
                          onPressed: enabled ? load : null,
                          child: const Text('Choose another member'),
                        ),
                      ],
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
