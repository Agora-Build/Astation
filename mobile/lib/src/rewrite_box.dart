import 'package:flutter/material.dart';

import 'gateway.dart';
import 'models.dart';
import 'reveal.dart';
import 'rewrite.dart';
import 'theme.dart';

/// Above the box while words stand in it: Polish and Translate, as switched
/// on, and going back and forward through what they made.
class RewriteRow extends StatelessWidget {
  const RewriteRow(
    this.rewriter,
    this.target, {
    super.key,
    required this.onProblem,
  });
  final Rewriter rewriter;
  final AgentTarget target;
  final ValueChanged<String> onProblem;

  Future<void> _polish() async => _say(await rewriter.polish(target));

  Future<void> _translate(BuildContext context, {bool choose = false}) async {
    if (choose || rewriter.language == null) {
      final picked = await _showLanguages(context, rewriter.language);
      if (picked == null) return;
      rewriter.language = picked;
    }
    _say(await rewriter.translate(target));
  }

  void _say(String? problem) {
    if (problem != null) onProblem(problem);
  }

  @override
  Widget build(BuildContext context) {
    final working = rewriter.working(target);
    final language = translationLanguages[rewriter.language];
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  if (rewriter.polishes)
                    _RewriteButton(
                      label: working == AiAction.polish
                          ? 'Polishing…'
                          : 'Polish',
                      icon: Icons.auto_awesome_outlined,
                      working: working == AiAction.polish,
                      onPressed: working == null ? _polish : null,
                    ),
                  if (rewriter.polishes && rewriter.translates)
                    const SizedBox(width: 8),
                  if (rewriter.translates)
                    _RewriteButton(
                      label: working == AiAction.translate
                          ? 'Translating…'
                          : language == null
                          ? 'Translate'
                          : 'To $language',
                      icon: Icons.translate_rounded,
                      working: working == AiAction.translate,
                      onPressed: working == null
                          ? () => _translate(context)
                          : null,
                      onLongPress: working == null
                          ? () => _translate(context, choose: true)
                          : null,
                    ),
                ],
              ),
            ),
          ),
          _step(
            'Go back one step',
            Icons.undo_rounded,
            rewriter.canGoBack(target) ? () => rewriter.goBack(target) : null,
          ),
          _step(
            'Go forward one step',
            Icons.redo_rounded,
            rewriter.canGoForward(target)
                ? () => rewriter.goForward(target)
                : null,
          ),
        ],
      ),
    );
  }

  Widget _step(String label, IconData icon, VoidCallback? onPressed) => Padding(
    padding: const EdgeInsets.only(left: 6),
    child: IconButton.filled(
      tooltip: label,
      onPressed: onPressed,
      style: IconButton.styleFrom(
        backgroundColor: AppColors.sage,
        foregroundColor: AppColors.ink,
        disabledBackgroundColor: Colors.transparent,
        disabledForegroundColor: AppColors.line,
        minimumSize: const Size(32, 32),
        fixedSize: const Size(32, 32),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(icon, size: 17),
    ),
  );
}

class _RewriteButton extends StatelessWidget {
  const _RewriteButton({
    required this.label,
    required this.icon,
    required this.working,
    required this.onPressed,
    this.onLongPress,
  });
  final String label;
  final IconData icon;
  final bool working;
  final VoidCallback? onPressed, onLongPress;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: onPressed,
    onLongPress: onLongPress,
    style: TextButton.styleFrom(
      backgroundColor: AppColors.sage,
      foregroundColor: AppColors.ink,
      disabledBackgroundColor: AppColors.sage,
      disabledForegroundColor: AppColors.muted,
      padding: const EdgeInsets.symmetric(horizontal: 13),
      minimumSize: const Size(0, 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    icon: working
        ? const SizedBox.square(
            dimension: 13,
            child: CircularProgressIndicator(strokeWidth: 1.5),
          )
        : Icon(icon, size: 15),
    label: Text(label, style: const TextStyle(fontSize: 13)),
  );
}

Future<String?> _showLanguages(BuildContext context, String? chosen) =>
    showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => RevealNewContent(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(22, 0, 22, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Translate to',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 4),
              Text(
                chosen == null
                    ? 'Hold the button later to change it.'
                    : 'For all chats on this phone.',
                style: const TextStyle(fontSize: 12.5, color: AppColors.muted),
              ),
              const SizedBox(height: 8),
              for (final MapEntry(key: tag, value: name)
                  in translationLanguages.entries)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(name),
                  trailing: tag == chosen
                      ? const Icon(Icons.check, color: AppColors.olive)
                      : null,
                  onTap: () => Navigator.pop(context, tag),
                ),
            ],
          ),
        ),
      ),
    );
