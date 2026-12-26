import 'package:flutter/material.dart';

import 'account_project.dart';
import 'account_widgets.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';

/// Pairs a host, then offers to put it in one of the account's projects.
Future<void> pairHost(
  BuildContext context,
  WorkspaceController controller,
) async {
  // The page that asked can be gone by the time the host is paired.
  final navigator = Navigator.of(context, rootNavigator: true);
  final host = await controller.pairHost();
  final state = controller.snapshot;
  if (host == null || state?.account == null) return;
  final AccountProjects loaded;
  try {
    loaded = await controller.gateway.accountProjects(
      state!.context,
      state.account!.id,
    );
  } catch (_) {
    // It is paired, and Projects can add it later.
    return;
  }
  if (loaded.projects.isEmpty ||
      !navigator.mounted ||
      !managesAccount(controller, state)) {
    return;
  }
  await showModalBottomSheet<bool>(
    context: navigator.context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _ProjectSheet(
      controller: controller,
      reviewed: state,
      host: host,
      loaded: loaded,
    ),
  );
}

/// "Add Truck to a project?", which is Not now until one is picked.
class _ProjectSheet extends StatefulWidget {
  const _ProjectSheet({
    required this.controller,
    required this.reviewed,
    required this.host,
    required this.loaded,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;
  final String host;
  final AccountProjects loaded;

  @override
  State<_ProjectSheet> createState() => _ProjectSheetState();
}

class _ProjectSheetState extends State<_ProjectSheet> with SheetSaving {
  late var loaded = widget.loaded;

  /// The project's ID, or empty for Not now.
  String picked = '';

  Future<String?> _save() async {
    final project = loaded.projects.where((row) => row.id == picked).first;
    final edit = ProjectRules.hosts(project, [
      ...{...project.hosts, widget.host},
    ]);
    if (edit.project == null) return edit.text;
    final gateway = widget.controller.gateway;
    final context = widget.reviewed.context;
    final account = widget.reviewed.account!.id;
    try {
      await gateway.setAccountProject(
        context,
        account,
        edit.project!,
        edit.text,
        loaded.revision,
      );
      return null;
    } on GatewayFailure catch (error) {
      if (error.code != GatewayFailure.stale) return error.message;
      // The next try is based on what the projects are now.
      try {
        final now = await gateway.accountProjects(context, account);
        if (mounted) {
          setState(() {
            loaded = now;
            if (!now.projects.any((row) => row.id == picked)) picked = '';
          });
        }
      } catch (_) {}
      return 'Your projects changed on another device. Check them and try again.';
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final host = widget.controller.host(widget.host);
      final rows = [
        ('', 'Not now'),
        for (final project in loaded.projects) (project.id, project.name),
      ];
      return AccountSheet(
        title: 'Add ${host?.shortName ?? widget.host} to a project?',
        text: ProjectRules.hostsText,
        problem: problem,
        button: picked.isEmpty ? 'Done' : 'Add with $deviceCheck',
        onSave: saving
            ? null
            : picked.isEmpty
            ? () => Navigator.pop(context, false)
            : () => run(_save),
        children: [
          const SizedBox(height: 6),
          RadioGroup<String>(
            groupValue: picked,
            onChanged: (value) => setState(() => picked = value ?? ''),
            child: Column(
              children: [
                for (final (id, name) in rows)
                  RadioListTile<String>(
                    key: ValueKey('pair-project-$id'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    value: id,
                    title: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 14),
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
    },
  );
}
