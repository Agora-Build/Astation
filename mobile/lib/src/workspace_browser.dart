import 'package:flutter/material.dart';

import 'controller.dart';
import 'models.dart';
import 'theme.dart';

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
  String path = '';
  Future<WorkspaceDirectory?>? listing;
  bool retired = false;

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

  void open(String? nextRoot, String nextPath) {
    if (retired || !current) return;
    setState(() {
      root = nextRoot;
      path = nextPath;
      listing = nextRoot == null ? null : read(nextRoot, nextPath);
    });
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
    if (path.isEmpty) {
      open(null, '');
    } else {
      final separator = path.lastIndexOf('/');
      open(root, separator < 0 ? '' : path.substring(0, separator));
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
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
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
                            onTap: () => open(item, ''),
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
                                onPressed: () => open(root, path),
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
                              if (folder.workspaceId != null) 'Saved workspace',
                              if (folder.inUse) 'Agent running',
                            ].join(' · ');
                            return ListTile(
                              leading: const Icon(Icons.folder_outlined),
                              title: Text(folder.name),
                              subtitle: details.isEmpty ? null : Text(details),
                              trailing: const Icon(Icons.chevron_right),
                              onTap: () => open(
                                root,
                                path.isEmpty
                                    ? folder.name
                                    : '$path/${folder.name}',
                              ),
                            );
                          },
                        ),
                      if (page?.more == true)
                        const SliverToBoxAdapter(
                          child: Text(
                            'Atem returned the first 256 matching subfolders.',
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              if (page != null)
                FilledButton(
                  onPressed:
                      widget.controller.currentWorkspace(page.workspace) == null
                      ? null
                      : () {
                          if (!retired &&
                              current &&
                              page.workspace.root == root &&
                              page.workspace.path == path) {
                            Navigator.pop(context, page.workspace);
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
