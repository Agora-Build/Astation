import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'models.dart';
import 'theme.dart';

/// This phone as an unlock custodian: removals that didn't finish, and
/// notices.
class UnlockCustody extends StatelessWidget {
  const UnlockCustody({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) {
    final state = controller.snapshot!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final removal in state.hostRemovals)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: _RemovalCard(
              controller: controller,
              state: state,
              removal: removal,
            ),
          ),
        for (final notice in state.custodyNotices)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: _NoticeCard(
              controller: controller,
              state: state,
              notice: notice,
            ),
          ),
      ],
    );
  }
}

class _RemovalCard extends StatelessWidget {
  const _RemovalCard({
    required this.controller,
    required this.state,
    required this.removal,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot state;
  final HostRemovalOffer removal;

  @override
  Widget build(BuildContext context) {
    final enabled = controller.foreground && !controller.busy;
    return QuietCard(
      key: ValueKey('host-removal-${removal.host}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Removing ${removal.hostLabel} didn’t finish',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Text(
            '${removal.reason} Until it’s removed from your account, other devices can still unlock it.',
            style: const TextStyle(
              fontSize: 12,
              height: 1.6,
              color: AppColors.muted,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              FilledButton(
                key: const ValueKey('host-removal-retry'),
                onPressed: enabled
                    ? () =>
                          unawaited(controller.retryHostRemoval(state, removal))
                    : null,
                child: const Text('Retry'),
              ),
              if (removal.canCancel)
                OutlinedButton(
                  key: const ValueKey('host-removal-cancel'),
                  onPressed: enabled
                      ? () => unawaited(
                          controller.cancelHostRemoval(state, removal),
                        )
                      : null,
                  child: const Text('Cancel Removal'),
                ),
              TextButton(
                key: const ValueKey('host-removal-later'),
                onPressed: enabled
                    ? () => unawaited(
                        controller.dismissHostRemoval(state, removal),
                      )
                    : null,
                child: const Text('Later'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({
    required this.controller,
    required this.state,
    required this.notice,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot state;
  final CustodyNotice notice;

  @override
  Widget build(BuildContext context) => QuietCard(
    key: ValueKey('custody-notice-${notice.id}'),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 2),
          child: Icon(Icons.info_outline, size: 18, color: AppColors.amber),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                notice.title,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              if (notice.text.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  notice.text,
                  style: const TextStyle(
                    fontSize: 12,
                    height: 1.6,
                    color: AppColors.muted,
                  ),
                ),
              ],
            ],
          ),
        ),
        IconButton(
          tooltip: 'Dismiss',
          onPressed: controller.busy
              ? null
              : () => unawaited(controller.dismissCustodyNotice(state, notice)),
          icon: const Icon(Icons.close, size: 18),
        ),
      ],
    ),
  );
}
