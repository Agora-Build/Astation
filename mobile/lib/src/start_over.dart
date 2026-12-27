import 'package:flutter/material.dart';

import 'account_widgets.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'note.dart';

/// What Credentials and Connections show when a read fails as
/// [GatewayFailure.credentialsLost]. Start Over deletes the saved credentials.
class StartOver extends StatefulWidget {
  const StartOver({
    super.key,
    required this.controller,
    required this.reviewed,
    required this.title,
    required this.onDone,
  });
  final WorkspaceController controller;

  /// The manager's state the page opened on.
  final WorkspaceSnapshot reviewed;

  /// The page's title, which notes show under.
  final GlobalKey title;

  /// Reads the page again.
  final Future<void> Function() onDone;

  static const text =
      'The devices that could open this account’s saved credentials are gone. Start over, then enter them again.';

  /// What a project's tab says instead, with no button.
  static const inProject =
      'The devices that could open this account’s saved credentials are gone. Start over in Account › Credentials.';
  static const button = 'Start Over…';
  static const question = 'Start over with credentials?';
  static const consequence =
      'The saved ones can’t be opened any more and are deleted. Hosts get new keys by themselves. Enter your credentials again, and tick your connections again.';

  @override
  State<StartOver> createState() => _StartOverState();
}

class _StartOverState extends State<StartOver> {
  bool _busy = false;

  Future<void> _start() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text(StartOver.question),
        content: const Text(StartOver.consequence),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('confirm-start-over'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Start Over'),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    setState(() => _busy = true);
    String? failure;
    try {
      await widget.controller.gateway.startCredentialsOver(
        widget.reviewed.context,
        widget.reviewed.account!.id,
      );
    } catch (error) {
      failure = error is GatewayFailure
          ? error.message
          : 'The change wasn’t saved. Try again.';
    }
    if (failure != null && mounted) {
      showNote(context, failure, problem: true, below: widget.title);
    }
    await widget.onDone();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text(StartOver.text, style: mutedText),
      const SizedBox(height: 14),
      OutlinedButton(
        key: const ValueKey('start-over'),
        onPressed: _busy ? null : _start,
        child: const Text(StartOver.button),
      ),
    ],
  );
}
