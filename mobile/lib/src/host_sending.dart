import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'reveal.dart';

class HostSendingPage extends StatefulWidget {
  const HostSendingPage({
    super.key,
    required this.controller,
    required this.reviewed,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;

  @override
  State<HostSendingPage> createState() => _HostSendingPageState();
}

class _HostSendingPageState extends State<HostSendingPage> {
  HostSendingAccess? access;
  final observations =
      <String, ({HostMessagingSetting setting, TimeOfDay at})>{};
  String? message;
  bool busy = false;
  int? activeChange;

  bool get current {
    final state = widget.controller.snapshot;
    return mounted &&
        state != null &&
        state.enrolled &&
        state.managesDeviceList &&
        state.hostSendingManagementAvailable &&
        state.account?.id == widget.reviewed.account?.id &&
        state.deviceListGenesis == widget.reviewed.deviceListGenesis &&
        state.context == widget.reviewed.context &&
        state.station == widget.reviewed.station &&
        state.deviceId == widget.reviewed.deviceId &&
        widget.controller.foreground;
  }

  bool matches(HostSender row) =>
      current &&
      row.head == widget.controller.snapshot?.deviceListHead &&
      row.genesis == widget.controller.snapshot?.deviceListGenesis;

  void discardStaleObservations() {
    if (!current ||
        access?.head != widget.controller.snapshot?.deviceListHead) {
      observations.clear();
    }
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(discardStaleObservations);
    load();
  }

  @override
  void dispose() {
    widget.controller.removeListener(discardStaleObservations);
    final id = activeChange;
    if (id != null) {
      unawaited(
        widget.controller.gateway
            .cancelHostSendingChange(widget.reviewed.context, id)
            .catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  AstationGateway get gateway => widget.controller.gateway;
  String get contextId => widget.reviewed.context;
  String get owner => widget.reviewed.account!.id;

  Future<void> load([Future<void> Function(int id)? apply]) async {
    if (!current || busy) return;
    setState(() {
      busy = true;
      message = null;
      observations.clear();
    });
    try {
      if (apply != null) {
        final id = nextHostSendingOperation();
        activeChange = id;
        try {
          await apply(id);
        } catch (error) {
          if (current) {
            setState(
              () => message = error is GatewayFailure
                  ? error.message
                  : 'Refresh to check whether the Station saved the change.',
            );
          }
        }
        activeChange = null;
        if (!current) return;
      }
      final latest = await gateway.hostSenders(contextId, owner);
      if (current) {
        if (latest.genesis != widget.reviewed.deviceListGenesis) {
          throw const GatewayFailure(
            'context_changed',
            'Reopen host sending access on the managing account.',
          );
        }
        setState(() => access = latest);
      }
    } catch (error) {
      if (current) {
        setState(() {
          access = null;
          message ??= error is GatewayFailure
              ? error.message
              : 'Refresh the list to check host sending access.';
        });
      }
    } finally {
      activeChange = null;
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> finish(HostSendingAccess reviewed, SavedHostChange saved) =>
      load((id) async {
        if (access?.pending != saved ||
            reviewed.head != widget.controller.snapshot?.deviceListHead) {
          return;
        }
        final satisfied = await gateway.resumeHostChange(
          contextId,
          owner,
          reviewed.genesis,
          saved.entryHash,
          id,
        );
        if (current) {
          setState(
            () => message = satisfied
                ? 'The device list confirms the saved change.'
                : 'Another change took its place. Review the current access before trying again.',
          );
        }
      });

  String savedLabel(SavedHostChange saved) => switch (saved.action) {
    SavedHostAction.revoke => 'Revoke sending access for ${saved.host}',
    SavedHostAction.revokeAndInterrupt =>
      'Revoke sending access for ${saved.host} and request interruption of running work',
    SavedHostAction.readmit => 'Readmit ${saved.host} to send messages',
    SavedHostAction.confirmKey =>
      'Confirm messaging key ${saved.keyId} for ${saved.host}',
    SavedHostAction.rotateKey =>
      'Rotate the messaging key for ${saved.host} to ${saved.keyId}',
    SavedHostAction.rotateAndRetire =>
      'Rotate to ${saved.keyId} and retire the previous key for ${saved.host}',
  };

  Future<void> rotateKey(HostSender row) async {
    if (busy || !matches(row) || row.keyId == null) return;
    final retire = await showDialog<bool>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Rotate messaging key'),
        children: [
          ListTile(
            title: const Text('Allow messages in transit'),
            subtitle: const Text(
              'Atem keeps the current key for up to 24 hours.',
            ),
            onTap: () => Navigator.pop(context, false),
          ),
          ListTile(
            title: const Text('Retire the current key immediately'),
            subtitle: const Text(
              'Messages and replies encrypted for this key can be lost.',
            ),
            onTap: () => Navigator.pop(context, true),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    if (retire == null || busy || !matches(row) || access?.pending != null) {
      return;
    }
    await load(
      (id) => gateway.confirmHostMessagingKey(
        contextId,
        owner,
        row,
        id,
        retirePrevious: retire,
      ),
    );
  }

  Future<void> checkSetting(HostSender row) async {
    if (busy || !matches(row)) return;
    final id = nextHostSendingOperation();
    setState(() {
      activeChange = id;
      busy = true;
      message = null;
      observations.remove(row.host);
    });
    try {
      final setting = await widget.controller.gateway.checkHostMessaging(
        widget.reviewed.context,
        widget.reviewed.account!.id,
        row,
        id,
      );
      if (matches(row)) {
        setState(
          () =>
              observations[row.host] = (setting: setting, at: TimeOfDay.now()),
        );
      }
    } catch (_) {
      if (matches(row)) {
        setState(
          () => message =
              'Could not confirm the messaging setting for ${row.host}.',
        );
      }
    } finally {
      activeChange = null;
      if (mounted) setState(() => busy = false);
    }
  }

  String enrollmentLabel(HostSender row) {
    if (row.removed) {
      return row.revoked ? 'Host removed · Sending revoked' : 'Host removed';
    }
    if (row.revoked) return 'Sending revoked';
    if (row.keyId == null) return 'Needs a messaging key';
    if (row.projects.isEmpty) return 'Needs a messaging project';
    return row.hasMessagingPeer
        ? 'Enrolled for host messaging'
        : 'Needs a messaging peer';
  }

  String settingLabel(HostMessagingSetting setting) => switch (setting) {
    HostMessagingSetting.enabled => 'Messaging on',
    HostMessagingSetting.disabled => 'Messaging off',
    HostMessagingSetting.paused => 'Host work paused',
    HostMessagingSetting.advertised =>
      'Messaging advertised. Update Atem to check its setting.',
    HostMessagingSetting.unavailable =>
      'Messaging unavailable on this connection.',
  };

  Future<void> choose(HostSender row) async {
    bool interrupt = false;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(
            row.revoked ? 'Readmit this host?' : 'Revoke sending access?',
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(row.host),
              const SizedBox(height: 12),
              Text(
                row.revoked
                    ? 'Allow new messages from this host within its project grants. Cancelled tasks stay cancelled.'
                    : 'Cancel queued work from this host and stop accepting its new messages.',
              ),
              if (!row.revoked)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Request interruption of running work from this host',
                  ),
                  value: interrupt,
                  onChanged: (value) => update(() => interrupt = value == true),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Continue'),
            ),
          ],
        ),
      ),
    );
    if (approved == true && current) {
      await load(
        (id) => gateway.changeHostSending(contextId, owner, row, interrupt, id),
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) => Scaffold(
      appBar: AppBar(
        title: const Text('Host sending access'),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: current && !busy
                ? () async {
                    await widget.controller.refresh();
                    await load();
                  }
                : null,
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: RevealNewContent(
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  if (!current)
                    const Text(
                      'Reopen host sending access on the managing account.',
                    )
                  else ...[
                    if (busy) const LinearProgressIndicator(),
                    if (message != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Text(message!),
                      ),
                    if (access != null &&
                        access!.head !=
                            widget.controller.snapshot?.deviceListHead)
                      const Text(
                        'The device list changed. Refresh to review host sending access.',
                      )
                    else if (access case final list?) ...[
                      if (list.pending case final saved?)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Previously confirmed change'),
                          subtitle: Text(savedLabel(saved)),
                          trailing: TextButton(
                            onPressed: busy ? null : () => finish(list, saved),
                            child: const Text('Finish'),
                          ),
                        ),
                      if (list.rows.isEmpty)
                        const Text('No paired Atem hosts on this device list.'),
                      for (final row in list.rows)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(row.host),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(enrollmentLabel(row)),
                              if (row.projects.isNotEmpty)
                                Text('Projects: ${row.projects.join(', ')}'),
                              if (!row.removed &&
                                  !row.revoked &&
                                  row.keyId != null &&
                                  row.projects.isNotEmpty &&
                                  !row.hasMessagingPeer)
                                const Text(
                                  'A second host needs a confirmed key and shared message, notify and prompt permissions.',
                                ),
                              if (!row.removed)
                                if (row.keyId != null) ...[
                                  SelectableText('Messaging key ${row.keyId}'),
                                  TextButton(
                                    onPressed:
                                        busy ||
                                            list.pending != null ||
                                            !matches(row)
                                        ? null
                                        : () => rotateKey(row),
                                    child: const Text('Rotate messaging key'),
                                  ),
                                ] else
                                  TextButton(
                                    onPressed: busy || list.pending != null
                                        ? null
                                        : () => load(
                                            (id) =>
                                                gateway.confirmHostMessagingKey(
                                                  contextId,
                                                  owner,
                                                  row,
                                                  id,
                                                ),
                                          ),
                                    child: const Text('Confirm messaging key'),
                                  ),
                              if (!row.removed) ...[
                                if (matches(row) &&
                                    observations.containsKey(row.host))
                                  Text(
                                    '${settingLabel(observations[row.host]!.setting)} · Checked ${observations[row.host]!.at.format(context)}',
                                  ),
                                TextButton(
                                  onPressed: busy || !matches(row)
                                      ? null
                                      : () => checkSetting(row),
                                  child: const Text('Check messaging setting'),
                                ),
                              ],
                            ],
                          ),
                          trailing: TextButton(
                            onPressed: busy || list.pending != null
                                ? null
                                : () => choose(row),
                            child: Text(row.revoked ? 'Readmit' : 'Revoke'),
                          ),
                        ),
                    ],
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
