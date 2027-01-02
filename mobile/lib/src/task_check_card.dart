import 'package:flutter/material.dart';

import 'gateway.dart';
import 'theme.dart';

/// What the Station's AI asks about a task before it is sent or repeated.
class TaskCheckCard extends StatelessWidget {
  const TaskCheckCard({
    super.key,
    required this.found,
    required this.agent,
    required this.onTake,
    this.onSendInChat,
    this.onSendOnce,
    required this.onEdit,
    required this.onSendAnyway,
    this.anyway = 'Send Anyway',
    this.margin = const EdgeInsets.fromLTRB(12, 6, 12, 4),
  });
  final TaskCheck found;

  /// What the agent is called.
  final String agent;
  final ValueChanged<String> onTake;
  final VoidCallback onEdit;

  /// Null where it can't go that way: then there is no such button.
  final VoidCallback? onSendInChat, onSendOnce;

  /// Null while no task can be sent.
  final VoidCallback? onSendAnyway;
  final String anyway;
  final EdgeInsets margin;

  static const _border = Color(0xFFEAD9B2);

  @override
  Widget build(BuildContext context) {
    final chat = found.verdict == TaskVerdict.chat;
    final once = found.verdict == TaskVerdict.once;
    final text = chat
        ? '$agent can answer it in the chat. A task is for work with a result.'
        : once && found.question.isEmpty
        ? 'What should each run do?'
        : found.question;
    final (instead, onInstead) = chat
        ? ('Send in Chat', onSendInChat)
        : ('Send It Once', once ? onSendOnce : null);
    return Container(
      width: double.infinity,
      margin: margin,
      padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
      decoration: BoxDecoration(
        color: const Color(0xFFFBF8EF),
        border: Border.all(color: _border),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            liveRegion: true,
            header: true,
            child: Text(
              switch (found.verdict) {
                TaskVerdict.chat => 'This looks like a chat message',
                TaskVerdict.goal => 'What should be done?',
                TaskVerdict.once => 'Done after the first run',
                _ => 'What should come back?',
              },
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: AppColors.amber,
              ),
            ),
          ),
          if (text.isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(text, style: const TextStyle(fontSize: 14.5, height: 1.45)),
          ],
          for (final ready in found.texts)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Semantics(
                button: true,
                hint: 'Puts it in the box',
                child: Material(
                  color: AppColors.surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: const BorderSide(color: _border),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => onTake(ready),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 12,
                      ),
                      child: Text(
                        ready,
                        style: const TextStyle(fontSize: 14, height: 1.45),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          const SizedBox(height: 12),
          if (onInstead != null) ...[
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(44),
              ),
              onPressed: onInstead,
              child: Text(instead),
            ),
            const SizedBox(height: 8),
          ],
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _button('Edit My Text', onEdit),
              _button(anyway, onSendAnyway),
            ],
          ),
        ],
      ),
    );
  }

  static Widget _button(String label, VoidCallback? onPressed) =>
      OutlinedButton(
        style: OutlinedButton.styleFrom(
          backgroundColor: AppColors.surface,
          padding: const EdgeInsets.symmetric(horizontal: 16),
        ),
        onPressed: onPressed,
        child: Text(label),
      );
}

/// In place of Send while the AI reads the task.
class CheckingTask extends StatelessWidget {
  const CheckingTask({super.key});

  @override
  Widget build(BuildContext context) => MediaQuery.withClampedTextScaling(
    // The task keeps some room beside it.
    maxScaleFactor: 1.5,
    child: Semantics(
      liveRegion: true,
      child: Container(
        height: 40,
        margin: const EdgeInsets.all(4),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: AppColors.sage,
          borderRadius: BorderRadius.circular(20),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox.square(
              dimension: 13,
              child: CircularProgressIndicator(strokeWidth: 1.5),
            ),
            SizedBox(width: 8),
            Text(
              'Checking…',
              style: TextStyle(fontSize: 13, color: AppColors.muted),
            ),
          ],
        ),
      ),
    ),
  );
}
