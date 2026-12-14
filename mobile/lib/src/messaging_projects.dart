import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'reveal.dart';

class MessagingProjectsPage extends StatefulWidget {
  const MessagingProjectsPage({
    super.key,
    required this.controller,
    required this.reviewed,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;

  @override
  State<MessagingProjectsPage> createState() => _MessagingProjectsPageState();
}

class _MessagingProjectsPageState extends State<MessagingProjectsPage> {
  MessagingProjects? snapshot;
  String? message;
  bool busy = false;
  int? operation;

  bool get current {
    final state = widget.controller.snapshot;
    return mounted &&
        widget.controller.foreground &&
        state != null &&
        state.enrolled &&
        state.managesDeviceList &&
        state.hostSendingManagementAvailable &&
        state.context == widget.reviewed.context &&
        state.deviceId == widget.reviewed.deviceId &&
        state.account?.id == widget.reviewed.account?.id &&
        state.deviceListGenesis == widget.reviewed.deviceListGenesis;
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    final id = operation;
    if (id != null) {
      unawaited(
        widget.controller.gateway
            .cancelHostSendingChange(widget.reviewed.context, id)
            .catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  Future<void> load([ProjectChange? change]) async {
    if (busy || !current) return;
    final account = widget.reviewed.account!.id;
    final contextId = widget.reviewed.context;
    final gateway = widget.controller.gateway;
    setState(() {
      busy = true;
      message = null;
    });
    try {
      if (change != null) {
        final id = nextHostSendingOperation();
        operation = id;
        try {
          await gateway.changeMessagingProject(
            contextId,
            account,
            snapshot!.genesis,
            change,
            id,
          );
        } catch (error) {
          if (current) {
            setState(
              () => message = error is GatewayFailure
                  ? error.message
                  : 'The change could not be confirmed.',
            );
          }
        } finally {
          operation = null;
        }
        if (!current) return;
      }
      final result = await gateway.messagingProjects(contextId, account);
      if (current) {
        if (result.genesis != widget.reviewed.deviceListGenesis) {
          throw const GatewayFailure(
            'context_changed',
            'Reopen messaging projects on the managing account.',
          );
        }
        setState(() => snapshot = result);
      }
    } catch (error) {
      if (current) {
        setState(() {
          snapshot = null;
          message ??= error is GatewayFailure
              ? error.message
              : 'Refresh to load messaging projects.';
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> edit(
    MessagingProjects list, [
    MessagingProject? existing,
  ]) async {
    final change = await showDialog<ProjectChange>(
      context: context,
      builder: (_) => _ProjectEditor(list: list, existing: existing),
    );
    if (change != null &&
        current &&
        list.head == snapshot?.head &&
        list.genesis == snapshot?.genesis) {
      await load(change);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (_, _) {
      final list = snapshot;
      final pending = list?.pending;
      return Scaffold(
        appBar: AppBar(
          title: const Text('Messaging projects'),
          actions: [
            IconButton(
              tooltip: 'Refresh',
              icon: const Icon(Icons.refresh),
              onPressed: current && !busy ? load : null,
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
                        'Reopen messaging projects on the managing account.',
                      )
                    else ...[
                      if (busy) const LinearProgressIndicator(),
                      if (message != null) Text(message!),
                      if (list != null) ...[
                        if (pending != null)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              'Finish the confirmed change to ${pending.project.name}',
                            ),
                            subtitle: const Text(
                              'Check whether the Station saved the signed change.',
                            ),
                            trailing: TextButton(
                              onPressed: busy ? null : () => load(pending),
                              child: const Text('Retry'),
                            ),
                          ),
                        if (list.projects.isEmpty)
                          const Text(
                            'No messaging projects on this device list.',
                          ),
                        for (final project in list.projects)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(project.name),
                            subtitle: Text(
                              [
                                project.hosts.join(', '),
                                project.ops.join(', '),
                              ].join('\n'),
                            ),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: busy || pending != null
                                ? null
                                : () => edit(list, project),
                          ),
                        const SizedBox(height: 16),
                        FilledButton(
                          onPressed:
                              busy || pending != null || list.hosts.length < 2
                              ? null
                              : () => edit(list),
                          child: const Text('Create project'),
                        ),
                        if (list.hosts.length < 2)
                          const Padding(
                            padding: EdgeInsets.only(top: 8),
                            child: Text(
                              'Confirm messaging keys for at least two allowed hosts in Host sending access.',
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
      );
    },
  );
}

class _ProjectEditor extends StatefulWidget {
  const _ProjectEditor({required this.list, this.existing});
  final MessagingProjects list;
  final MessagingProject? existing;

  @override
  State<_ProjectEditor> createState() => _ProjectEditorState();
}

class _ProjectEditorState extends State<_ProjectEditor> {
  static const defaults = ['message', 'notify', 'prompt'];
  late String name = widget.existing?.name ?? '';
  late final hosts = {...?widget.existing?.hosts};
  late final ops = {
    ...?widget.existing?.ops,
    if (widget.existing == null) ...defaults,
  };
  bool removing = false;

  String? get problem {
    final old = widget.existing;
    if (old == null) {
      if (!RegExp(r'^[a-z0-9-]{1,32}$').hasMatch(name)) {
        return 'Use 1 to 32 lowercase letters, numbers or hyphens.';
      }
      if (widget.list.projects.any((p) => p.name == name)) {
        return 'A project already uses this name.';
      }
    }
    if (hosts.length < 2 || ops.isEmpty) {
      return 'Keep at least two hosts and one permission.';
    }
    if (ops.contains('notify') && !ops.containsAll(defaults)) {
      return 'Notifications also need message and prompt.';
    }
    if (old != null &&
        hosts.length == old.hosts.length &&
        ops.length == old.ops.length) {
      return 'Uncheck a host or permission to restrict this project.';
    }
    return null;
  }

  void finish(ProjectChangeKind kind) {
    final project = (
      name: name,
      hosts: removing ? <String>[] : (hosts.toList()..sort()),
      ops: removing ? <String>[] : (ops.toList()..sort()),
    );
    Navigator.pop(context, (
      kind: kind,
      project: project,
      head: widget.list.head,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final old = widget.existing;
    final builtIn = const {
      'https://station.agora.build',
      'https://station-dev.agora.build',
    }.contains(widget.list.station);
    return AlertDialog(
      title: Text(
        removing
            ? 'Remove $name?'
            : old == null
            ? 'Create messaging project'
            : 'Restrict $name',
      ),
      content: RevealNewContent(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(widget.list.station),
              if (removing && old != null) ...[
                Text('Hosts: ${old.hosts.join(', ')}'),
                Text('Permissions: ${old.ops.join(', ')}'),
                const Text('Remove this grant from every listed host.'),
              ] else ...[
                if (old == null)
                  TextField(
                    decoration: const InputDecoration(
                      labelText: 'Project name',
                    ),
                    maxLength: 32,
                    onChanged: (value) => setState(() => name = value.trim()),
                  ),
                const Text('Hosts'),
                for (final id in old?.hosts ?? widget.list.hosts)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(id),
                    value: hosts.contains(id),
                    onChanged: (on) => setState(() {
                      if (on == true) {
                        hosts.add(id);
                      } else {
                        hosts.remove(id);
                      }
                    }),
                  ),
                if (old == null) ...[
                  const Text(
                    'Selected hosts can send messages, notifications and prompts to each other.',
                  ),
                  if (builtIn)
                    const Text(
                      'Agora.Build stores sealed messages for up to 24 hours. It can see which hosts exchange messages and when. Only the hosts can read the content.',
                    ),
                ] else ...[
                  const Text('Permissions'),
                  for (final op in old.ops)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(op),
                      value: ops.contains(op),
                      onChanged: (on) => setState(() {
                        if (on == true) {
                          ops.add(op);
                        } else {
                          ops.remove(op);
                        }
                      }),
                    ),
                ],
                if (problem != null) Text(problem!),
              ],
              if (old != null)
                const Text(
                  'Queued tasks that lose permission cannot start. Other projects may still grant access.',
                ),
            ],
          ),
        ),
      ),
      actions: [
        if (old != null && !removing)
          TextButton(
            onPressed: () => setState(() => removing = true),
            child: const Text('Remove project'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: !removing && problem != null
              ? null
              : () => finish(
                  removing
                      ? ProjectChangeKind.remove
                      : old == null
                      ? ProjectChangeKind.create
                      : ProjectChangeKind.restrict,
                ),
          child: Text(removing ? 'Confirm removal' : 'Continue'),
        ),
      ],
    );
  }
}
