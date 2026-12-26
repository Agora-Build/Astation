import 'package:flutter/material.dart';

import 'controller.dart';
import 'models.dart';
import 'theme.dart';
import 'reveal.dart';

class SavedWorkspacePicker extends StatefulWidget {
  const SavedWorkspacePicker({
    super.key,
    required this.controller,
    required this.catalog,
    required this.selected,
  });
  final WorkspaceController controller;
  final WorkspaceCatalog catalog;
  final LaunchWorkspace? selected;

  @override
  State<SavedWorkspacePicker> createState() => _SavedWorkspacePickerState();
}

class _SavedWorkspacePickerState extends State<SavedWorkspacePicker> {
  String query = '';

  bool get current => identical(
    widget.controller.catalogFor(widget.catalog.scope),
    widget.catalog,
  );

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
    constraints: const BoxConstraints(maxWidth: 480, maxHeight: 520),
    child: ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final workspaces = current
            ? widget.catalog.workspaces.where((item) {
                final separator = item.root.endsWith('/') ? '' : '/';
                return '${item.root}$separator${item.path}'
                    .toLowerCase()
                    .contains(query);
              }).toList()
            : const <LaunchWorkspace>[];
        return Padding(
          padding: const EdgeInsets.all(16),
          child: RevealNewContent(
            child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Saved workspaces',
                          style: TextStyle(
                            fontFamily: 'PlexSerif',
                            fontSize: 23,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close',
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ),
                if (!current)
                  const SliverToBoxAdapter(
                    child: Text(
                      'The workspace list changed. Reopen the picker.',
                    ),
                  )
                else ...[
                  SliverToBoxAdapter(
                    child: TextField(
                      decoration: const InputDecoration(
                        labelText: 'Find by folder or root',
                        prefixIcon: Icon(Icons.search),
                      ),
                      onChanged: (value) =>
                          setState(() => query = value.trim().toLowerCase()),
                    ),
                  ),
                  if (workspaces.isEmpty)
                    const SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Text('No matching saved workspaces.'),
                      ),
                    ),
                  SliverList.builder(
                    itemCount: workspaces.length,
                    itemBuilder: (context, index) {
                      final item = workspaces[index];
                      return ListTile(
                        title: Text(item.path),
                        subtitle: Text(item.root),
                        selected: item.id == widget.selected?.id,
                        onTap: () {
                          if (current) Navigator.pop(context, item);
                        },
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
        );
      },
    ),
  );
}

class WorkspaceBrowser extends StatefulWidget {
  const WorkspaceBrowser({
    super.key,
    required this.controller,
    required this.scope,
  });
  final WorkspaceController controller;
  final WorkspaceBrowseScope scope;

  @override
  State<WorkspaceBrowser> createState() => _WorkspaceBrowserState();
}

class _WorkspaceBrowserState extends State<WorkspaceBrowser> {
  String? root;
  List<LaunchWorkspace> trail = [];
  String get path => trail.lastOrNull?.path ?? '';
  Future<WorkspaceDirectory?>? listing;
  bool retired = false;
  String folderName = '';
  String? nameError;

  List<String> get roots =>
      widget.controller.catalogFor(widget.scope)?.roots ?? const [];

  bool get current =>
      widget.controller.workspaceBrowseScope(widget.scope.host) ==
          widget.scope &&
      (root == null || roots.contains(root));

  @override
  void initState() {
    super.initState();
    retired = !current;
    widget.controller.addListener(_hostChanged);
  }

  void _hostChanged() => setState(() => retired = retired || !current);

  @override
  void dispose() {
    widget.controller.removeListener(_hostChanged);
    super.dispose();
  }

  void open(String? nextRoot, List<LaunchWorkspace> nextTrail) {
    if (retired || !current) return;
    setState(() {
      root = nextRoot;
      trail = nextTrail;
      folderName = '';
      nameError = null;
      listing = nextRoot == null ? null : read(nextRoot, path);
    });
  }

  void openNamed(WorkspaceDirectory page) {
    final catalog = widget.controller.catalogFor(widget.scope);
    if (retired ||
        !current ||
        catalog == null ||
        page.workspace.root != root ||
        page.workspace.path != path) {
      return;
    }
    final child = page.childNamed(
      folderName,
      catalog,
      repo: trail.lastOrNull?.repo,
    );
    if (child == null) {
      setState(() => nameError = 'Enter one valid subfolder name.');
      return;
    }
    FocusScope.of(context).unfocus();
    open(root, [...trail, child]);
  }

  Future<WorkspaceDirectory?> read(String root, String path) async {
    try {
      return await widget.controller.browseWorkspace(
        widget.scope,
        root,
        path,
        active: () =>
            mounted && this.root == root && this.path == path && !retired,
      );
    } on Exception {
      return null;
    }
  }

  void up() {
    if (trail.isEmpty) {
      open(null, []);
    } else {
      open(root, trail.sublist(0, trail.length - 1));
    }
  }

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
    constraints: const BoxConstraints(maxWidth: 480, maxHeight: 520),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: FutureBuilder<WorkspaceDirectory?>(
        future: listing,
        builder: (context, snapshot) {
          final loaded = snapshot.connectionState == ConnectionState.done;
          final page = loaded && !retired && root != null
              ? snapshot.data
              : null;
          final selected = page == null
              ? null
              : (trail.lastOrNull ?? page.workspace);
          final choice = widget.controller.currentWorkspace(selected);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: RevealNewContent(
                  child: CustomScrollView(
                    key: ValueKey((root, path)),
                    slivers: [
                      SliverToBoxAdapter(
                        child: Row(
                          children: [
                            if (!retired && root != null)
                              IconButton(
                                onPressed: up,
                                tooltip: 'Up one level',
                                icon: const Icon(Icons.arrow_back),
                              ),
                            const Expanded(
                              child: Text(
                                'Browse folders',
                                style: TextStyle(
                                  fontFamily: 'PlexSerif',
                                  fontSize: 23,
                                ),
                              ),
                            ),
                            IconButton(
                              onPressed: () => Navigator.pop(context),
                              tooltip: 'Close',
                              icon: const Icon(Icons.close),
                            ),
                          ],
                        ),
                      ),
                      if (retired)
                        const SliverToBoxAdapter(
                          child: Text(
                            'The connection or access changed. Reopen the folder picker.',
                          ),
                        )
                      else if (root == null)
                        SliverList.builder(
                          itemCount: roots.length,
                          itemBuilder: (context, index) {
                            final item = roots[index];
                            return ListTile(
                              leading: const Icon(Icons.folder_outlined),
                              title: Text(item),
                              trailing: const Icon(Icons.chevron_right),
                              onTap: () => open(item, []),
                            );
                          },
                        )
                      else ...[
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(
                              [root!, if (path.isNotEmpty) path].join(' / '),
                              style: const TextStyle(
                                fontFamily: 'PlexMono',
                                color: AppColors.muted,
                              ),
                            ),
                          ),
                        ),
                        if (page != null && page.more)
                          SliverToBoxAdapter(
                            child: TextField(
                              autocorrect: false,
                              enableSuggestions: false,
                              textInputAction: TextInputAction.go,
                              decoration: InputDecoration(
                                labelText: 'Open a subfolder by name',
                                helperText:
                                    'Atem lists the first 256 subfolders.',
                                errorText: nameError,
                                suffixIcon: IconButton(
                                  tooltip: 'Open folder',
                                  icon: const Icon(Icons.arrow_forward),
                                  onPressed: () => openNamed(page),
                                ),
                              ),
                              onChanged: (value) {
                                folderName = value;
                                if (nameError != null) {
                                  setState(() => nameError = null);
                                }
                              },
                              onSubmitted: (_) => openNamed(page),
                            ),
                          ),
                        if (!loaded)
                          const SliverToBoxAdapter(
                            child: Center(child: CircularProgressIndicator()),
                          )
                        else if (page == null)
                          SliverToBoxAdapter(
                            child: Column(
                              children: [
                                const Text('Could not read this folder.'),
                                TextButton(
                                  onPressed: () => open(root, trail),
                                  child: const Text('Try again'),
                                ),
                              ],
                            ),
                          )
                        else if (page.folders.isEmpty)
                          const SliverToBoxAdapter(child: Text('No subfolders'))
                        else
                          SliverList.builder(
                            itemCount: page.folders.length,
                            itemBuilder: (context, index) {
                              final folder = page.folders[index];
                              final details = [
                                ?folder.project,
                                if (folder.workspaceId != null)
                                  'Saved workspace',
                                if (folder.inUse) 'Agent running',
                              ].join(' · ');
                              return ListTile(
                                leading: const Icon(Icons.folder_outlined),
                                title: Text(folder.name),
                                subtitle: details.isEmpty
                                    ? null
                                    : Text(details),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: () => open(root, [
                                  ...trail,
                                  page.child(
                                    folder,
                                    repo: trail.lastOrNull?.repo,
                                  ),
                                ]),
                              );
                            },
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              if (page != null && choice == null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    trail.isEmpty ? 'Choose a subfolder to launch an agent.' : 'This workspace is unavailable. Refresh the workspace list.',
                  ),
                ),
              if (page != null)
                FilledButton(
                  onPressed: choice == null
                      ? null
                      : () {
                          if (!retired &&
                              current &&
                              choice.root == root &&
                              choice.path == path &&
                              widget.controller.currentWorkspace(choice) !=
                                  null) {
                            Navigator.pop(context, choice);
                          }
                        },
                  child: const Text('Use this folder'),
                ),
            ],
          );
        },
      ),
    ),
  );
}
