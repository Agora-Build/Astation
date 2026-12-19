import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';
import 'models.dart';
import 'theme.dart';

const _danger = Color(0xFFA6423A);

/// This phone as an unlock custodian: the request at the front of the queue,
/// removals that didn't finish, and notices.
class UnlockCustody extends StatelessWidget {
  const UnlockCustody({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) {
    final state = controller.snapshot!;
    final request = state.unlockRequests.firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (request != null) ...[
          SectionLabel(
            'Unlock requests',
            trailing: Text(
              '${state.unlockRequests.length}',
              style: const TextStyle(color: AppColors.amber, fontSize: 12),
            ),
          ),
          UnlockPrompt(
            controller: controller,
            state: state,
            request: request,
            waiting: state.unlockRequests.length - 1,
          ),
        ],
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

class UnlockPrompt extends StatelessWidget {
  const UnlockPrompt({
    super.key,
    required this.controller,
    required this.state,
    required this.request,
    this.waiting = 0,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot state;
  final UnlockRequest request;

  /// Requests queued behind this one.
  final int waiting;

  @override
  Widget build(BuildContext context) {
    final dates = MaterialLocalizations.of(context);
    String when(DateTime date, {bool time = true}) {
      final local = date.toLocal();
      final day = dates.formatMediumDate(local);
      return time
          ? '$day · ${dates.formatTimeOfDay(TimeOfDay.fromDateTime(local))}'
          : day;
    }

    final enabled =
        controller.foreground && !controller.busy && !request.authenticating;
    final releasing = request.stage == UnlockStage.releaseOldKey;
    return QuietCard(
      key: ValueKey('unlock-${request.id}'),
      color: AppColors.sage,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.lock_open_outlined, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  request.hostLabel,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          const Text(
            'This host is locked and asks for its storage key. Approve only if you restarted it.',
            style: TextStyle(fontSize: 12, height: 1.6, color: AppColors.muted),
          ),
          const SizedBox(height: 12),
          _Fact('Requested', when(request.requested)),
          _Fact('Key made', when(request.keyMade, time: false)),
          _Fact(
            'Last release',
            request.lastRelease == null
                ? 'Never by this phone'
                : when(request.lastRelease!),
          ),
          if (request.bootId.isNotEmpty)
            _Fact('Boot ID', request.bootId, mono: true),
          if (request.staleKey case final String stale) ...[
            const SizedBox(height: 10),
            Text(
              stale,
              key: const ValueKey('unlock-stale-key'),
              style: const TextStyle(
                fontSize: 12,
                height: 1.6,
                color: AppColors.amber,
              ),
            ),
          ],
          if (releasing) ...[
            const SizedBox(height: 10),
            const Text(
              'You confirmed it is you. Release Old Key to send this older key.',
              style: TextStyle(fontSize: 12, height: 1.6),
            ),
          ],
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (releasing)
                FilledButton(
                  key: const ValueKey('unlock-release-old-key'),
                  style: FilledButton.styleFrom(backgroundColor: _danger),
                  onPressed: enabled
                      ? () =>
                            unawaited(controller.releaseOldKey(state, request))
                      : null,
                  child: const Text('Release Old Key'),
                )
              else
                FilledButton.icon(
                  key: const ValueKey('unlock-approve'),
                  onPressed: enabled
                      ? () =>
                            unawaited(controller.approveUnlock(state, request))
                      : null,
                  icon: const Icon(Icons.fingerprint, size: 18),
                  label: Text(
                    request.authenticating ? 'Confirming…' : 'Approve',
                  ),
                ),
              OutlinedButton(
                key: const ValueKey('unlock-deny'),
                onPressed: enabled
                    ? () => unawaited(controller.denyUnlock(state, request))
                    : null,
                child: const Text('Deny'),
              ),
              TextButton(
                key: const ValueKey('unlock-deny-revoke'),
                style: TextButton.styleFrom(foregroundColor: _danger),
                onPressed: enabled
                    ? () => unawaited(
                        controller.denyUnlock(state, request, revoke: true),
                      )
                    : null,
                child: const Text('Deny and Revoke'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'Deny and Revoke denies this unlock and removes the host from your account.',
            style: TextStyle(fontSize: 11, height: 1.5, color: AppColors.muted),
          ),
          if (waiting > 0) ...[
            const SizedBox(height: 8),
            Text(
              waiting == 1
                  ? '1 more request is waiting.'
                  : '$waiting more requests are waiting.',
              key: const ValueKey('unlock-waiting'),
              style: const TextStyle(fontSize: 12, color: AppColors.muted),
            ),
          ],
        ],
      ),
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact(this.label, this.value, {this.mono = false});
  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 96,
          child: Text(
            label,
            style: const TextStyle(fontSize: 12, color: AppColors.muted),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              fontSize: 12,
              fontFamily: mono ? 'PlexMono' : null,
            ),
          ),
        ),
      ],
    ),
  );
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
