import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';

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
  List<HostSender>? rows;
  String? message;
  bool busy = false;
  static int nextChange = 0;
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
        state.deviceId == widget.reviewed.deviceId &&
        widget.controller.foreground;
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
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

  Future<void> load({
    HostSender? change,
    bool interrupt = false,
    bool confirmKey = false,
  }) async {
    if (!current || busy) return;
    final gateway = widget.controller.gateway;
    final contextId = widget.reviewed.context;
    final account = widget.reviewed.account!.id;
    setState(() {
      busy = true;
      message = null;
    });
    try {
      if (change != null) {
        final id = ++nextChange;
        activeChange = id;
        if (confirmKey) {
          await gateway.confirmHostMessagingKey(contextId, account, change, id);
        } else {
          await gateway.changeHostSending(
            contextId,
            account,
            change,
            interrupt,
            id,
          );
        }
        activeChange = null;
        if (!current) return;
      }
      final latest = await gateway.hostSenders(contextId, account);
      if (current) setState(() => rows = latest);
    } catch (error) {
      if (current) {
        setState(() {
          message = error is GatewayFailure
              ? error.message
              : 'Refresh the list to check host sending access.';
        });
      }
    } finally {
      activeChange = null;
      if (mounted) setState(() => busy = false);
    }
  }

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
      await load(change: row, interrupt: interrupt);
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
            onPressed: current && !busy ? () => load() : null,
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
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
                  if (rows?.isEmpty == true)
                    const Text('No paired Atem hosts on this device list.'),
                  for (final row in rows ?? const <HostSender>[])
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(row.host),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            row.removed
                                ? (row.revoked
                                      ? 'Host removed · Sending revoked'
                                      : 'Host removed')
                                : row.revoked
                                ? 'Sending revoked'
                                : 'Sending allowed by device list',
                          ),
                          if (!row.removed)
                            if (row.keyId != null)
                              SelectableText('Messaging key ${row.keyId}')
                            else
                              TextButton(
                                onPressed: busy
                                    ? null
                                    : () => load(change: row, confirmKey: true),
                                child: const Text('Confirm messaging key'),
                              ),
                        ],
                      ),
                      trailing: TextButton(
                        onPressed: busy ? null : () => choose(row),
                        child: Text(row.revoked ? 'Readmit' : 'Revoke'),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
