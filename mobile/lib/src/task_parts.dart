import 'package:flutter/material.dart';

import 'message_status.dart';
import 'theme.dart';

Color statusColor(MessageStatus status) => switch (status) {
  MessageStatus.cancelled => AppColors.muted,
  MessageStatus.paused => AppColors.amber,
  MessageStatus.completed => AppColors.deep,
  _ => AppColors.live,
};

/// What a task or a schedule is at, in its card's corner.
class StatusPill extends StatelessWidget {
  const StatusPill(this.label, this.color, {super.key});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.fromLTRB(8, 3, 9, 3),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .12),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ),
      ],
    ),
  );
}

/// One of the buttons under a task.
class TaskAction extends StatelessWidget {
  const TaskAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.color = AppColors.deep,
  });

  /// One that decides about a task Paused with its turn over.
  TaskAction.decision(
    MessageAction action, {
    Key? key,
    required VoidCallback? onPressed,
  }) : this(
         key: key,
         icon: switch (action) {
           MessageAction.tryAgain => Icons.replay_rounded,
           MessageAction.resume => Icons.play_arrow_rounded,
           MessageAction.markDone => Icons.check_rounded,
           MessageAction.cancel => Icons.close_rounded,
         },
         label: action.title,
         onPressed: onPressed,
       );
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final Color color;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: color,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
    ),
    icon: Icon(icon, size: 17),
    label: Text(label),
  );
}
