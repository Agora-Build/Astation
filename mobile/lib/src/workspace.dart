import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'agent_auth.dart';
import 'chat.dart';
import 'controller.dart';
import 'gateway.dart' show GatewayFailure;
import 'device_access.dart';
import 'device_verifier_check.dart';
import 'station_servers.dart';
import 'station_selection.dart';
import 'integrations.dart';
import 'manager_offer.dart';
import 'models.dart';
import 'note.dart';
import 'theme.dart';
import 'unlock_custody.dart';
import 'workspace_browser.dart';
import 'reveal.dart';

class WorkspaceMaster extends StatelessWidget {
  const WorkspaceMaster({super.key, required this.controller});
  final WorkspaceController controller;
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const BoxDecoration(
      border: Border(right: BorderSide(color: AppColors.line)),
    ),
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(22, 10, 12, 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const AstationBrand(),
              IconButton(
                tooltip: 'Open account',
                onPressed: () => controller.selectTab(WorkspaceTab.account),
                icon: AccountAvatar(account: controller.snapshot?.account),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (controller.snapshot?.preview ?? false)
          Container(
            width: double.infinity,
            color: AppColors.sage,
            padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 16),
            child: const Text(
              'DESIGN PREVIEW · SAMPLE DATA',
              style: TextStyle(
                fontFamily: 'PlexMono',
                fontSize: 9,
                color: AppColors.deep,
              ),
            ),
          ),
        Expanded(
          child: switch (controller.tab) {
            WorkspaceTab.chats => ChatsHome(controller: controller),
            WorkspaceTab.agents => AgentsHome(controller: controller),
            WorkspaceTab.account => AccountHome(controller: controller),
          },
        ),
        const Divider(height: 1),
        NavigationBar(
          selectedIndex: controller.tab.index,
          onDestinationSelected: (index) =>
              controller.selectTab(WorkspaceTab.values[index]),
          destinations: [
            NavigationDestination(
              icon: Badge(
                isLabelVisible: controller.pendingApprovals.isNotEmpty,
                label: Text('${controller.pendingApprovals.length}'),
                child: const Icon(Icons.chat_bubble_outline_rounded),
              ),
              label: 'Chats',
            ),
            const NavigationDestination(
              icon: Icon(Icons.dns_outlined),
              label: 'Agents',
            ),
            const NavigationDestination(
              icon: Icon(Icons.person_outline_rounded),
              label: 'Account',
            ),
          ],
        ),
      ],
    ),
  );
}

/// The signed-in account's picture, else its initials, else a person.
class AccountAvatar extends StatelessWidget {
  const AccountAvatar({super.key, required this.account, this.radius = 16});
  final AccountSummary? account;
  final double radius;
  @override
  Widget build(BuildContext context) {
    final initials = _initials(account?.name ?? '');
    final picture = account?.picture;
    return CircleAvatar(
      key: const ValueKey('account-avatar'),
      radius: radius,
      backgroundColor: const Color(0xFFDFE8D2),
      foregroundImage: picture == null
          ? null
          : NetworkImage(picture.toString()),
      onForegroundImageError: picture == null ? null : (_, _) {},
      child: initials.isEmpty
          ? Icon(
              Icons.person_outline,
              size: radius * 1.1,
              color: AppColors.deep,
            )
          : Text(
              initials,
              style: TextStyle(
                fontSize: radius * .7,
                fontWeight: FontWeight.w600,
                color: AppColors.deep,
              ),
            ),
    );
  }
}

String _initials(String name) {
  final parts = name
      .trim()
      .split(RegExp(r'\s+'))
      .where((part) => part.isNotEmpty)
      .take(2);
  return parts.map((part) => part.characters.first.toUpperCase()).join();
}

class ChatsHome extends StatelessWidget {
  const ChatsHome({super.key, required this.controller});
  final WorkspaceController controller;
  @override
  Widget build(BuildContext context) {
    final chats = controller.recentChats;
    final state = controller.snapshot!;
    checkOpenTarget(controller, WorkspaceTab.chats, state);
    return RefreshIndicator(
      onRefresh: controller.refresh,
      child: RevealNewContent(
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(22),
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Chats',
                  style: TextStyle(fontFamily: 'PlexSerif', fontSize: 32),
                ),
                IconButton(
                  key: const ValueKey('chats-new'),
                  tooltip: 'Find or create an agent',
                  onPressed: () => controller.selectTab(WorkspaceTab.agents),
                  icon: const Icon(Icons.add),
                ),
              ],
            ),
            if (state.canPairFirstHost) ...[
              const Text(
                'Pair the machine where you want to run your first agent.',
                style: TextStyle(color: AppColors.muted, fontSize: 12),
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: controller.busy || !controller.foreground
                    ? null
                    : () {
                        controller.selectTab(WorkspaceTab.agents);
                        unawaited(controller.pairHost());
                      },
                icon: const Icon(Icons.add_link_rounded),
                label: const Text('Pair an Atem'),
              ),
            ] else if (chats.isNotEmpty)
              const Text(
                'Pick up where you left off.',
                style: TextStyle(color: AppColors.muted, fontSize: 12),
              ),
            if (state.access == DeviceAccess.notEnrolled ||
                state.access == DeviceAccess.pending) ...[
              const SizedBox(height: 20),
              _EnrollmentCard(controller: controller),
            ],
            if (state.access == DeviceAccess.revoked) ...[
              const SizedBox(height: 20),
              RemovedDeviceCard(controller: controller),
            ],
            if (state.unlockRequests.isNotEmpty ||
                state.hostRemovals.isNotEmpty ||
                state.custodyNotices.isNotEmpty)
              OpenTargetAnchor(
                key: const ValueKey('open-custody'),
                controller: controller,
                target: OpenTarget.custody,
                child: UnlockCustody(controller: controller),
              ),
            if (controller.snapshot!.recoveryRequests.isNotEmpty)
              _RecoveryRequests(controller: controller),
            if (state.managerRequests.isNotEmpty)
              ManagerRequestNotices(controller: controller),
            if (controller.pendingApprovals.isNotEmpty)
              ApprovalDeck(controller: controller)
            else if (controller.snapshot!.recoveryRequests.isEmpty &&
                state.unlockRequests.isEmpty &&
                state.managerRequests.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 26, bottom: 8),
                child: Row(
                  children: [
                    Icon(Icons.check, size: 16, color: AppColors.olive),
                    SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        'No approvals waiting',
                        style: TextStyle(fontSize: 12, color: AppColors.muted),
                      ),
                    ),
                  ],
                ),
              ),
            SectionLabel(
              'Latest chats',
              trailing: Text(
                '${chats.length}',
                style: const TextStyle(
                  fontFamily: 'PlexMono',
                  fontSize: 10,
                  color: AppColors.muted,
                ),
              ),
            ),
            if (chats.isEmpty && !state.canPairFirstHost)
              QuietCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Your conversations will appear here.'),
                    const SizedBox(height: 8),
                    const Text(
                      'Find an agent to start a conversation.',
                      style: TextStyle(color: AppColors.muted, fontSize: 12),
                    ),
                    const SizedBox(height: 16),
                    OutlinedButton(
                      onPressed: () =>
                          controller.selectTab(WorkspaceTab.agents),
                      child: const Text('Find an agent'),
                    ),
                  ],
                ),
              ),
            // A saved chat's card shows whether Station reaches its host.
            if (chats.any((chat) => chat.agent == null))
              HostListWatch(
                key: const ValueKey('chats-presence'),
                controller: controller,
                child: const SizedBox.shrink(),
              ),
            for (final chat in chats)
              ChatCard(controller: controller, chat: chat),
            if (controller.snapshot?.notice case final String notice) ...[
              const SizedBox(height: 18),
              Text(
                notice,
                style: const TextStyle(
                  color: AppColors.muted,
                  fontSize: 12,
                  height: 1.6,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EnrollmentCard extends StatelessWidget {
  const _EnrollmentCard({required this.controller});
  final WorkspaceController controller;
  @override
  Widget build(BuildContext context) => QuietCard(
    color: AppColors.sage,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Row(
          children: [
            Icon(Icons.verified_user_outlined, size: 18),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Device access',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        const SizedBox(height: 9),
        Text(
          controller.snapshot?.access == DeviceAccess.pending
              ? 'Continue the saved request to finish setup on this phone.'
              : controller.snapshot?.enrollmentAvailable == true
              ? 'Create a device list on this phone, scan a manager’s invitation, or restore with your Recovery Kit.'
              : '$deviceSetupUnavailable You are signed in; agent access still requires device verification.',
          style: const TextStyle(
            fontSize: 12,
            height: 1.6,
            color: AppColors.muted,
          ),
        ),
        const SizedBox(height: 12),
        DeviceAccessButton(controller: controller),
      ],
    ),
  );
}

class ApprovalDeck extends StatefulWidget {
  const ApprovalDeck({super.key, required this.controller});
  final WorkspaceController controller;
  @override
  State<ApprovalDeck> createState() => _ApprovalDeckState();
}

class _ApprovalDeckState extends State<ApprovalDeck> {
  String? _active;
  double _drag = 0;
  int get _index {
    final index = widget.controller.pendingApprovals.indexWhere(
      (item) => item.key == _active,
    );
    return index < 0 ? 0 : index;
  }

  void _move(int offset) {
    final items = widget.controller.pendingApprovals;
    if (items.isNotEmpty) {
      setState(
        () => _active =
            items[(_index + offset + items.length) % items.length].key,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pending = widget.controller.pendingApprovals;
    if (pending.isEmpty) return const SizedBox.shrink();
    final current = pending[_index];
    return Column(
      children: [
        SectionLabel(
          'Needs your approval',
          trailing: Text(
            '${pending.length}',
            style: const TextStyle(color: AppColors.amber, fontSize: 12),
          ),
        ),
        GestureDetector(
          onHorizontalDragStart: (_) => _drag = 0,
          onHorizontalDragUpdate: (event) => _drag += event.delta.dx,
          onHorizontalDragEnd: (_) {
            if (_drag.abs() >= 48) _move(_drag < 0 ? 1 : -1);
          },
          child: Padding(
            padding: EdgeInsets.only(bottom: pending.length > 1 ? 8 : 0),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                if (pending.length > 1)
                  Positioned(
                    left: 6,
                    right: 6,
                    top: 10,
                    bottom: -6,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: const Color(0xFFF0ECDf),
                        border: Border.all(color: const Color(0xFFE3D6BD)),
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                  ),
                ApprovalPreview(
                  controller: widget.controller,
                  request: current,
                ),
              ],
            ),
          ),
        ),
        if (pending.length > 1)
          OverflowBar(
            alignment: MainAxisAlignment.spaceBetween,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: 'Previous approval',
                    onPressed: () => _move(-1),
                    icon: const Icon(Icons.chevron_left, size: 19),
                  ),
                  Text(
                    '${_index + 1} of ${pending.length}',
                    style: const TextStyle(
                      fontFamily: 'PlexMono',
                      fontSize: 10,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Next approval',
                    onPressed: () => _move(1),
                    icon: const Icon(Icons.chevron_right, size: 19),
                  ),
                ],
              ),
              TextButton(
                onPressed: () => _showAll(context),
                child: const Text('Show all'),
              ),
            ],
          ),
      ],
    );
  }

  void _showAll(BuildContext context) => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: .7,
      builder: (context, scroll) => ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) => RevealNewContent(
          child: ListView(
            controller: scroll,
            padding: const EdgeInsets.all(20),
            children: [
              const Text(
                'Pending approvals',
                style: TextStyle(fontSize: 21, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 16),
              for (final item in widget.controller.pendingApprovals)
                Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: ApprovalPreview(
                    controller: widget.controller,
                    request: item,
                    beforeOpen: () => Navigator.pop(context),
                  ),
                ),
              if (widget.controller.pendingApprovals.isEmpty)
                const Text('No approvals waiting.'),
            ],
          ),
        ),
      ),
    ),
  );
}

class ApprovalPreview extends StatelessWidget {
  const ApprovalPreview({
    super.key,
    required this.controller,
    required this.request,
    this.beforeOpen,
  });
  final WorkspaceController controller;
  final ApprovalRequest request;
  final VoidCallback? beforeOpen;
  @override
  Widget build(BuildContext context) {
    final agent = controller.agent(request.target);
    return QuietCard(
      color: const Color(0xFFFBF8EF),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ProviderSymbol(provider: agent?.provider ?? 'Agent'),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      agent?.name ?? 'Agent',
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${agent?.provider ?? 'Agent'} on ${controller.host(request.target.host)?.displayName ?? request.target.host}',
                      style: const TextStyle(
                        fontSize: 10,
                        color: AppColors.muted,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                Icons.verified_user_outlined,
                size: 17,
                color: AppColors.amber,
              ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            request.summary,
            style: const TextStyle(fontSize: 14, height: 1.5),
          ),
          if (request.command.isNotEmpty) ...[
            const SizedBox(height: 10),
            CodeLabel(request.command),
          ],
          const SizedBox(height: 12),
          FilledButton.icon(
            key: ValueKey(request.reviewId),
            onPressed: () {
              unawaited(controller.markApprovalSeen(request));
              final navigator = Navigator.of(context);
              beforeOpen?.call();
              if (agent?.canOpenChat == true) {
                controller.selectConversation(request.target);
              } else if (agent != null) {
                showAgentDetails(navigator.context, controller, agent);
              }
            },
            label: const Text('Review request'),
            icon: const Icon(Icons.chevron_right, size: 17),
          ),
        ],
      ),
    );
  }
}

class ProviderSymbol extends StatelessWidget {
  const ProviderSymbol({super.key, required this.provider, this.size = 36});
  final String provider;
  final double size;
  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: provider.toLowerCase().contains('claude')
          ? const Color(0xFFF3E4D6)
          : AppColors.sage,
      borderRadius: BorderRadius.circular(size * 0.3),
    ),
    alignment: Alignment.center,
    child: Text(
      provider.toLowerCase().contains('claude') ? 'C' : '>_',
      style: TextStyle(
        fontFamily: 'PlexMono',
        color: AppColors.deep,
        fontSize: size * 0.36,
      ),
    ),
  );
}

class AgentStatus extends StatelessWidget {
  const AgentStatus({super.key, required this.agent, this.fontSize = 10});
  final AgentSummary agent;
  final double fontSize;
  @override
  Widget build(BuildContext context) {
    final color = !agent.connected || agent.lifecycle == AgentLifecycle.stopped
        ? AppColors.muted
        : agent.activity == AgentActivity.waiting
        ? AppColors.amber
        : AppColors.live;
    final label = !agent.connected
        ? 'Reconnecting'
        : agent.lifecycle == AgentLifecycle.stopped
        ? 'Stopped'
        : switch (agent.activity) {
            AgentActivity.ready => 'Ready',
            AgentActivity.working => 'Working',
            AgentActivity.waiting => 'Waiting',
            AgentActivity.unknown => 'Unknown',
          };
    return StatusDot(label: label, color: color, fontSize: fontSize);
  }
}

class StatusDot extends StatelessWidget {
  const StatusDot({
    super.key,
    required this.label,
    required this.color,
    this.fontSize = 10,
  });
  final String label;
  final Color color;
  final double fontSize;
  @override
  Widget build(BuildContext context) => Row(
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
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: fontSize, color: color),
        ),
      ),
    ],
  );
}

/// A host's status mark: green connected, a spinner while connecting, orange
/// disconnected, white with a green outline available, grey offline, and none
/// while unknown.
class HostStatusDot extends StatelessWidget {
  const HostStatusDot({super.key, required this.status});
  final HostStatus? status;
  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 8,
    child: switch (status) {
      null => null,
      HostStatus.connecting => const CircularProgressIndicator(
        strokeWidth: 1.5,
        color: AppColors.muted,
      ),
      final HostStatus known => DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: switch (known) {
            HostStatus.connected => AppColors.live,
            HostStatus.disconnected => AppColors.amber,
            HostStatus.available => Colors.white,
            HostStatus.offline || HostStatus.connecting => AppColors.muted,
          },
          // On the near-white cards, the outline is what shows.
          border: known == HostStatus.available
              ? Border.all(color: AppColors.live, width: 1.5)
              : null,
        ),
      ),
    },
  );
}

/// Asks Station which hosts it reaches while [child], a host list, shows.
class HostListWatch extends StatefulWidget {
  const HostListWatch({
    super.key,
    required this.controller,
    required this.child,
  });
  final WorkspaceController controller;
  final Widget child;
  @override
  State<HostListWatch> createState() => _HostListWatchState();
}

class _HostListWatchState extends State<HostListWatch> {
  @override
  void initState() {
    super.initState();
    widget.controller.showHostList(true);
  }

  @override
  void dispose() {
    widget.controller.showHostList(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class AgentListTile extends StatelessWidget {
  const AgentListTile({
    super.key,
    required this.controller,
    required this.agent,
  });
  final WorkspaceController controller;
  final AgentSummary agent;
  @override
  Widget build(BuildContext context) => _ChatTile(
    key: ValueKey('agent-${agent.target.key}'),
    controller: controller,
    chat: RecentChat.fromAgent(agent),
    onTap: agent.canOpenChat
        ? () => controller.selectConversation(agent.target)
        : controller.snapshot!.rules.any((row) => row.target == agent.target) ||
              controller.pendingApprovals.any(
                (row) => row.target == agent.target,
              )
        ? () => showAgentDetails(context, controller, agent)
        : null,
  );
}

/// A Chats card: name and time, the latest line, then status with the host
/// at the right. The provider symbol already names the agent.
class ChatCard extends StatelessWidget {
  const ChatCard({super.key, required this.controller, required this.chat});
  final WorkspaceController controller;
  final RecentChat chat;
  @override
  Widget build(BuildContext context) {
    final agent = chat.agent;
    return _ChatTile(
      key: ValueKey('chat-${chat.target.key}'),
      controller: controller,
      chat: chat,
      host: controller.host(chat.target.host)?.displayName ?? chat.target.host,
      onTap: agent == null
          ? controller.busy || !controller.foreground
                ? null
                : () => controller.reopenChat(chat.target)
          : () => controller.selectConversation(agent.target),
    );
  }
}

/// The card Chats and a host's page share. A host's page leaves out [host].
class _ChatTile extends StatelessWidget {
  const _ChatTile({
    super.key,
    required this.controller,
    required this.chat,
    required this.onTap,
    this.host,
  });
  final WorkspaceController controller;
  final RecentChat chat;
  final VoidCallback? onTap;
  final String? host;
  @override
  Widget build(BuildContext context) {
    final agent = chat.agent;
    final preview = controller.chatPreview(chat.target);
    const quiet = TextStyle(fontSize: 10, color: AppColors.muted);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 3, vertical: 8),
        leading: chat.provider.isEmpty
            ? const Icon(Icons.chat_bubble_outline)
            : ProviderSymbol(provider: chat.provider),
        title: Row(
          children: [
            Expanded(
              child: Text(
                chat.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (chat.activitySince > 0) ...[
              const SizedBox(width: 12),
              Text(
                relativeTime(
                  DateTime.fromMillisecondsSinceEpoch(chat.activitySince),
                  controller.now(),
                ),
                key: const ValueKey('chat-time'),
                style: const TextStyle(
                  fontFamily: 'PlexMono',
                  fontSize: 9,
                  color: AppColors.muted,
                ),
              ),
            ],
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (preview.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Text(
                  preview,
                  key: const ValueKey('chat-preview'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: AppColors.ink.withValues(alpha: .72),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(top: 7),
              child: Row(
                children: [
                  if (agent != null)
                    AgentStatus(agent: agent)
                  // A saved chat shows its host's status, none while unknown.
                  else if (controller.host(chat.target.host)?.status
                      case final HostStatus status)
                    Row(
                      key: const ValueKey('chat-host-status'),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        HostStatusDot(status: status),
                        const SizedBox(width: 6),
                        Text(status.label, style: quiet),
                      ],
                    ),
                  if (host case final String host) ...[
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        host,
                        key: const ValueKey('chat-host'),
                        textAlign: TextAlign.end,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: quiet,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
        onTap: onTap,
        onLongPress: () => showConversationSwitcher(context, controller),
      ),
    );
  }
}

String relativeTime(DateTime date, DateTime now) {
  final age = now.difference(date);
  if (age.inMinutes < 1) return 'Now';
  if (age.inMinutes < 60) return '${age.inMinutes}m';
  if (age.inHours < 24) return '${age.inHours}h';
  return '${date.month}/${date.day}';
}

class AgentsHome extends StatefulWidget {
  const AgentsHome({super.key, required this.controller});
  final WorkspaceController controller;
  @override
  State<AgentsHome> createState() => _AgentsHomeState();
}

class _AgentsHomeState extends State<AgentsHome> {
  String _query = '';
  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final selectedHost = controller.host(controller.selectedHost);
    final state = controller.snapshot!;
    return HostListWatch(
      controller: controller,
      child: RefreshIndicator(
        onRefresh: controller.refresh,
        child: RevealNewContent(
          child: ListView(
            padding: const EdgeInsets.all(22),
            children: [
              if (selectedHost != null) ...[
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    key: const ValueKey('all-machines'),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsetsDirectional.only(end: 12),
                    ),
                    onPressed: () => controller.selectTab(WorkspaceTab.agents),
                    icon: const Icon(Icons.chevron_left),
                    label: const Text('All machines'),
                  ),
                ),
                // Atem names a host by its machine, so the name usually
                // repeats the start of the ID shown below.
                if (selectedHost.displayName != selectedHost.id) ...[
                  Text(
                    selectedHost.name,
                    style: const TextStyle(
                      fontFamily: 'PlexSerif',
                      fontSize: 30,
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                SelectableText(
                  selectedHost.id,
                  style: const TextStyle(
                    fontFamily: 'PlexMono',
                    fontSize: 10,
                    color: AppColors.muted,
                  ),
                ),
                const SizedBox(height: 10),
                if (selectedHost.status case final HostStatus status)
                  Row(
                    key: const ValueKey('host-page-status'),
                    children: [
                      HostStatusDot(status: status),
                      const SizedBox(width: 6),
                      Text(
                        status.label,
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppColors.muted,
                        ),
                      ),
                    ],
                  ),
                const SectionLabel('Agents'),
                if (selectedHost.connectionNotice case final String notice)
                  Text(notice, style: const TextStyle(color: AppColors.muted)),
                if (selectedHost.trustGeneration != null &&
                    selectedHost.status?.canConnect == true)
                  TextButton(
                    onPressed: () => controller.selectHost(selectedHost),
                    child: Text(
                      selectedHost.status == HostStatus.disconnected
                          ? 'Retry'
                          : 'Connect to host',
                    ),
                  ),
                if (selectedHost.status == HostStatus.connected &&
                    !controller.recentAgents.any(
                      (agent) => agent.target.host == selectedHost.id,
                    ))
                  const Text(
                    'No running agents.',
                    style: TextStyle(color: AppColors.muted),
                  ),
                for (final agent in controller.recentAgents.where(
                  (agent) => agent.target.host == selectedHost.id,
                ))
                  AgentListTile(controller: controller, agent: agent),
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  onPressed:
                      selectedHost.status.reachable && controller.foreground
                      ? () => showLaunchAgent(context, controller, selectedHost)
                      : null,
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('New agent'),
                ),
              ] else ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Agents',
                      style: TextStyle(fontFamily: 'PlexSerif', fontSize: 32),
                    ),
                    if (state.enrolled &&
                        (state.enrollmentAvailable ||
                            state.hostPairingAvailable))
                      IconButton(
                        key: const ValueKey('agents-pair'),
                        tooltip: 'Pair an Atem',
                        onPressed:
                            !state.hostPairingAvailable ||
                                controller.busy ||
                                !controller.foreground
                            ? null
                            : controller.pairHost,
                        icon: const Icon(Icons.add_link_rounded),
                      ),
                  ],
                ),
                if (state.hosts.isNotEmpty)
                  const Text(
                    'Choose a machine to find your agents.',
                    style: TextStyle(color: AppColors.muted, fontSize: 12),
                  ),
                if (state.enrolled &&
                    (state.enrollmentAvailable ||
                        state.hostPairingAvailable)) ...[
                  if (!state.hostPairingAvailable) ...[
                    const SizedBox(height: 8),
                    Text(switch (state) {
                      WorkspaceSnapshot(
                        managerSetup: 'waitingForHandoff' || 'staleHandoff',
                      ) =>
                        'This phone has manager access. Open Account and tap Finish Manager Setup to pair an Atem.',
                      WorkspaceSnapshot(managesDeviceList: true) => 'This phone has manager access. It needs the current account keys before it can pair a host.',
                      WorkspaceSnapshot(managerRequestApproved: true) => 'Your manager approved this phone. Open Account and tap Manager Request Approved to finish setup.',
                      WorkspaceSnapshot(managerRequestAvailable: true) => 'Open Manager Access in Account to pair an Atem from this phone.',
                      _ => 'Pairing requires manager access on this device list. Use its home manager to pair a host.',
                    }, style: const TextStyle(color: AppColors.muted)),
                  ],
                ],
                if (controller.snapshot?.notice case final String notice) ...[
                  const SizedBox(height: 12),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      notice,
                      style: const TextStyle(color: AppColors.muted),
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                if (state.hosts.isNotEmpty)
                  TextField(
                    onChanged: (value) => setState(() => _query = value),
                    decoration: const InputDecoration(
                      hintText: 'Find a machine or ID',
                      prefixIcon: Icon(Icons.search, size: 19),
                    ),
                  )
                else if (state.access == DeviceAccess.notEnrolled ||
                    state.access == DeviceAccess.pending)
                  _EnrollmentCard(controller: controller)
                else if (state.access == DeviceAccess.revoked)
                  RemovedDeviceCard(controller: controller)
                else
                  QuietCard(
                    child: Text(switch (state.access) {
                      DeviceAccess.unavailable =>
                        'Device access status is unavailable.',
                      _ when state.hostPairingAvailable =>
                        'Pair the machine where you want to run your agent.',
                      _ => 'No paired hosts on this device list.',
                    }),
                  ),
                if (_machines(state.hosts, _query) case final machines
                    when machines.isNotEmpty) ...[
                  SectionLabel(
                    'Machines',
                    trailing: Text(
                      '${machines.length}',
                      style: const TextStyle(
                        fontFamily: 'PlexMono',
                        fontSize: 10,
                        color: AppColors.muted,
                      ),
                    ),
                  ),
                  for (final (machine, hosts) in machines)
                    _MachineCard(
                      controller: controller,
                      machine: machine,
                      hosts: hosts,
                    ),
                ],
                const SizedBox(height: 8),
                const Text(
                  'Each device connects independently.',
                  style: TextStyle(
                    color: AppColors.muted,
                    fontSize: 11,
                    height: 1.7,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Hosts grouped by machine, machines with a connected host first. The
/// machine is part of each ID, so searching it keeps all its hosts.
List<(String, List<HostSummary>)> _machines(
  List<HostSummary> hosts,
  String query,
) {
  final find = query.trim().toLowerCase();
  final groups = <String, List<HostSummary>>{};
  for (final host in hosts) {
    final machine = host.machine;
    if (find.isEmpty ||
        '${host.name} ${host.id}'.toLowerCase().contains(find)) {
      groups.putIfAbsent(machine, () => []).add(host);
    }
  }
  int rank(List<HostSummary> group) =>
      group.any((h) => h.status == HostStatus.connected)
      ? 0
      : group.any((h) => h.status.reachable)
      ? 1
      : 2;
  return [
    for (final entry in groups.entries)
      (entry.key, entry.value..sort((a, b) => rank([a]).compareTo(rank([b])))),
  ]..sort((a, b) {
    final byState = rank(a.$2).compareTo(rank(b.$2));
    return byState != 0
        ? byState
        : a.$1.toLowerCase().compareTo(b.$1.toLowerCase());
  });
}

class _MachineCard extends StatelessWidget {
  const _MachineCard({
    required this.controller,
    required this.machine,
    required this.hosts,
  });
  final WorkspaceController controller;
  final String machine;
  final List<HostSummary> hosts;
  @override
  Widget build(BuildContext context) {
    final live = hosts.any((host) => host.status == HostStatus.connected);
    final color = live ? AppColors.live : AppColors.muted;
    // The ID keeps at most 12 characters of the hostname; a name all its
    // hosts report is the whole one.
    final names = {for (final host in hosts) host.hostName};
    final title = names.length == 1 && names.first != null
        ? '\u2068${names.first}\u2069'
        : machine;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: QuietCard(
        key: ValueKey('machine-$machine'),
        color: hosts.every((host) => host.status == HostStatus.offline)
            ? AppColors.sage
            : AppColors.surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.dns_outlined,
                  key: ValueKey('machine-icon-$machine'),
                  color: color,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Semantics(
                    label: '$title, ${live ? 'connected' : 'not connected'}',
                    excludeSemantics: true,
                    child: Text(
                      title,
                      key: ValueKey('machine-name-$machine'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                        color: color,
                      ),
                    ),
                  ),
                ),
                if (hosts.length > 1)
                  Text(
                    '${hosts.length} Atem hosts',
                    style: const TextStyle(
                      fontSize: 11,
                      color: AppColors.muted,
                    ),
                  ),
              ],
            ),
            for (final (index, host) in hosts.indexed) ...[
              if (index > 0) const Divider(height: 28),
              _HostRow(controller: controller, host: host),
            ],
          ],
        ),
      ),
    );
  }
}

class _HostRow extends StatelessWidget {
  const _HostRow({required this.controller, required this.host});
  final WorkspaceController controller;
  final HostSummary host;
  @override
  Widget build(BuildContext context) {
    final connected = host.status == HostStatus.connected;
    final agents = controller.recentAgents
        .where((agent) => agent.target.host == host.id)
        .length;
    final detail = [
      if (host.status case final HostStatus status) status.label,
      if (connected) agents == 1 ? '1 agent' : '$agents agents',
      if (host.platform != 'Atem host') host.platform,
    ].join(' · ');
    return Column(
      key: ValueKey('host-${host.id}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, row) => Row(
            children: [
              Expanded(
                child: Semantics(
                  label: [
                    host.displayName,
                    if (host.status case final HostStatus status) status.label,
                  ].join(', '),
                  excludeSemantics: true,
                  child: Text(
                    host.displayName,
                    key: ValueKey('host-name-${host.id}'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'PlexMono',
                      fontSize: 12,
                      color: connected ? AppColors.live : AppColors.muted,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              HostStatusDot(
                key: ValueKey('host-dot-${host.id}'),
                status: host.status,
              ),
              const SizedBox(width: 6),
              // The name keeps at least about half the row.
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: row.maxWidth * .55),
                child: Text(
                  detail,
                  key: ValueKey('host-detail-${host.id}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: AppColors.muted),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton(
              onPressed: () => controller.selectHost(host),
              child: const Text('View agents'),
            ),
            OutlinedButton(
              onPressed: host.status.reachable && controller.foreground
                  ? () => showLaunchAgent(context, controller, host)
                  : null,
              child: const Text('New agent'),
            ),
          ],
        ),
      ],
    );
  }
}

Future<void> showLaunchAgent(
  BuildContext context,
  WorkspaceController controller,
  HostSummary host,
) async {
  LaunchProfile? selected;
  LaunchWorkspace? workspace;
  String? authChoice;
  String? modelChoice;
  LaunchProfile? launched;
  WorkspaceBrowseScope? selectionScope;
  String? listError;
  bool loadingList = false;
  var listGeneration = 0;
  final reviewed = controller.snapshot;
  if (reviewed == null) return;
  bool sameManager() {
    final current = controller.snapshot;
    return current != null &&
        current.context == reviewed.context &&
        current.account?.id == reviewed.account?.id &&
        current.deviceId == reviewed.deviceId &&
        current.deviceListGenesis == reviewed.deviceListGenesis &&
        controller.host(host.id)?.trustGeneration == host.trustGeneration &&
        current.enrolled;
  }

  bool ready(AgentTarget target) {
    final agent = controller.agent(target);
    return sameManager() &&
        controller.foreground &&
        controller.host(host.id)?.status == HostStatus.connected &&
        target.account == reviewed.account?.id &&
        target.host == host.id &&
        target.trustGeneration == host.trustGeneration &&
        agent?.canOpenChat == true;
  }

  if (host.status?.canConnect == true) unawaited(controller.selectHost(host));
  LaunchReceipt? receipt;
  String? launchBeforeSubmit;
  bool submitted = false;
  bool opening = false;
  Timer? poll;
  int automaticChecks = 0;
  final scroll = ScrollController();
  String? shownProgress;
  Timer? follow;
  // Taps that moved the launch on, and fingers on the sheet now.
  var steps = 0;
  var touching = 0;
  var checking = false;
  final opened = await showModalBottomSheet<AgentTarget>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final state = controller.snapshot;
          final machine = controller.host(host.id);
          final connected =
              state != null &&
              sameManager() &&
              machine?.status == HostStatus.connected;
          final previousLaunch =
              connected && state.access == DeviceAccess.control
              ? machine?.lastLaunch
              : null;
          // The native journal can receive the host reply before a lookup
          // returns, or after the sheet's automatic lookups have ended.
          receipt = receipt?.updatedBy(previousLaunch);
          final profiles = connected
              ? state.profiles.where((p) => p.host == host.id).toList()
              : <LaunchProfile>[];
          final scope = controller.workspaceBrowseScope(host.id);
          Future<void> load(WorkspaceBrowseScope reviewedScope) async {
            if (!context.mounted || selectionScope != reviewedScope) return;
            final generation = ++listGeneration;
            setState(() {
              loadingList = true;
              listError = null;
              workspace = null;
            });
            String? failure;
            try {
              await controller.listWorkspaces(reviewedScope);
            } catch (error) {
              failure = error is GatewayFailure
                  ? error.message
                  : 'Could not read the workspaces.';
            }
            if (context.mounted &&
                selectionScope == reviewedScope &&
                generation == listGeneration) {
              setState(() {
                loadingList = false;
                listError = failure;
              });
            }
          }

          if (scope != selectionScope) {
            listGeneration++;
            controller.closeWorkspaceList();
            selected = null;
            workspace = null;
            selectionScope = scope;
            loadingList = scope != null;
            listError = null;
            if (scope != null) {
              WidgetsBinding.instance.addPostFrameCallback(
                (_) => unawaited(load(scope)),
              );
            }
          }
          final catalog = controller.catalogFor(scope);
          final choices = catalog?.workspaces ?? const <LaunchWorkspace>[];
          final profile = profiles
              .where(
                (p) => p.id == selected?.id && p.revision == selected?.revision,
              )
              .firstOrNull;
          final choice = connected
              ? controller.currentWorkspace(workspace)
              : null;
          final modes = profile?.auth ?? const <String>[];
          final auth = modes.contains(authChoice)
              ? authChoice
              : modes.firstOrNull;
          final models = profile?.modelChoices ?? const <String>[];
          final model = models.contains(modelChoice)
              ? modelChoice
              : models.contains(profile?.model)
              ? profile?.model
              : null;
          final trust = host.trustGeneration;
          final supportsWorkspaces =
              connected &&
              trust != null &&
              machine?.workspaceLaunchAvailable == true;
          final target = receipt?.target;
          final session = target == null
              ? null
              : state?.agents
                    .where(
                      (agent) =>
                          agent.target.host == target.host &&
                          agent.target.session == target.session,
                    )
                    .firstOrNull;
          bool sheetActive() =>
              context.mounted &&
              ModalRoute.of(context)?.isCurrent == true &&
              sameManager() &&
              controller.foreground;
          Future<void> refreshOptions() async {
            final generation = listGeneration;
            await controller.refresh();
            if (sheetActive() &&
                scope != null &&
                generation == listGeneration &&
                controller.workspaceBrowseScope(host.id) == scope) {
              await load(scope);
            }
          }

          Future<void> chooseWorkspace(
            BuildContext button,
            Widget picker,
          ) async {
            final box = button.findRenderObject() as RenderBox;
            final picked = await showDialog<LaunchWorkspace>(
              context: context,
              anchorPoint: box.localToGlobal(box.size.center(Offset.zero)),
              builder: (_) => picker,
            );
            if (sheetActive() &&
                picked != null &&
                controller.workspaceBrowseScope(host.id) == scope &&
                controller.currentWorkspace(picked) != null) {
              setState(() => workspace = picked);
            }
          }

          if (!opening &&
              receipt?.status == 'started' &&
              target != null &&
              ready(target) &&
              sheetActive()) {
            opening = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              opening = false;
              if (sheetActive() && ready(target)) {
                Navigator.of(context).pop(target);
              }
            });
          }
          Future<void> step(
            Future<LaunchReceipt?> Function(LaunchReceipt saved, int trust)
            action,
          ) async {
            final saved = receipt;
            if (trust == null ||
                saved == null ||
                !saved.pending ||
                !sheetActive() ||
                controller.busy) {
              return;
            }
            steps++;
            final next = await action(saved, trust);
            if (context.mounted && sameManager() && next != null) {
              setState(() => receipt = receipt?.updatedBy(next));
            }
          }

          // A poll's answer is dropped once a tap has moved the launch on:
          // replies aren't ordered, and an older one would undo that step.
          Future<void> autoCheck() async {
            final saved = receipt;
            final before = steps;
            if (trust == null ||
                saved == null ||
                !saved.pending ||
                !sheetActive() ||
                checking) {
              return;
            }
            checking = true;
            final LaunchReceipt? next;
            try {
              next = await controller.queryLaunch(
                reviewed.context,
                host.id,
                trust,
                saved,
                quiet: true,
              );
            } finally {
              checking = false;
            }
            if (context.mounted &&
                sameManager() &&
                next != null &&
                before == steps) {
              setState(() => receipt = receipt?.updatedBy(next));
            }
          }

          Future<void> check() => step(
            (saved, trust) =>
                controller.queryLaunch(reviewed.context, host.id, trust, saved),
          );

          // The host's sign-in check and a sign-in in progress end on their
          // own (15 s and 10 min), so they do not use up automatic checks.
          bool awaitingSignIn() =>
              const {'pending', 'signing_in'}.contains(receipt?.report?.check);
          if (receipt?.pending == true &&
              connected &&
              sheetActive() &&
              !controller.busy &&
              (awaitingSignIn() || automaticChecks < 6)) {
            poll ??= Timer(const Duration(seconds: 2), () {
              poll = null;
              if (!sheetActive()) return;
              if (!awaitingSignIn()) automaticChecks++;
              unawaited(autoCheck());
            });
          } else {
            poll?.cancel();
            poll = null;
          }
          final report = receipt?.report;
          final refusal = receipt?.pending == true ? null : report?.refusal;
          final signIn = receipt?.signingIn == true ? report?.signIn : null;
          final summary = report == null || refusal != null
              ? null
              : launchReportSummary(
                  report,
                  session?.provider ??
                      launched?.provider ??
                      report.signIn?.provider,
                );
          // After Create agent the launch's progress is at the bottom: follow
          // each new step there, leaving any scrolling in between alone.
          final progress = submitted
              ? '${receipt?.status}|${report?.check}|${signIn?.state}'
              : null;
          if (progress != shownProgress) {
            shownProgress = progress;
            if (progress != null) {
              follow?.cancel();
              follow = Timer(revealSettle, () {
                // Never pull the page from under a finger or a fling.
                if (!scroll.hasClients ||
                    touching > 0 ||
                    scroll.position.userScrollDirection !=
                        ScrollDirection.idle) {
                  return;
                }
                unawaited(
                  glide(scroll.position, scroll.position.maxScrollExtent),
                );
              });
            }
          }
          return Listener(
            onPointerDown: (_) => touching++,
            onPointerUp: (_) => touching--,
            onPointerCancel: (_) => touching--,
            child: SingleChildScrollView(
              controller: scroll,
              padding: EdgeInsets.fromLTRB(
                22,
                6,
                22,
                24 + MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'New agent',
                          style: TextStyle(
                            fontFamily: 'PlexSerif',
                            fontSize: 28,
                          ),
                        ),
                      ),
                      if (connected &&
                          machine?.profileReconnectRequired != true)
                        IconButton(
                          onPressed: controller.busy || loadingList
                              ? null
                              : refreshOptions,
                          icon: const Icon(Icons.refresh),
                          tooltip: 'Refresh profiles and workspaces',
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Run on ${host.displayName}',
                    style: const TextStyle(
                      color: AppColors.muted,
                      fontSize: 12,
                    ),
                  ),
                  if (receipt == null &&
                      previousLaunch != null &&
                      (!submitted ||
                          (!controller.busy &&
                              previousLaunch.requestId != launchBeforeSubmit)))
                    TextButton.icon(
                      icon: const Icon(Icons.history),
                      label: Text(
                        previousLaunch.pending
                            ? 'Check pending launch'
                            : 'Check last launch',
                      ),
                      onPressed: controller.busy || !controller.foreground
                          ? null
                          : () {
                              final current = controller
                                  .host(host.id)
                                  ?.lastLaunch;
                              if (!sheetActive() ||
                                  current?.requestId !=
                                      previousLaunch.requestId) {
                                return;
                              }
                              setState(() {
                                receipt = previousLaunch;
                                submitted = true;
                              });
                              if (previousLaunch.pending) unawaited(check());
                            },
                    ),
                  const SizedBox(height: 20),
                  if (profiles.isEmpty)
                    Text(
                      connected
                          ? (machine?.profileNotice ??
                                'No agent profiles are approved for this phone on Atem.')
                          : (sameManager()
                                    ? machine?.connectionNotice
                                    : null) ??
                                'Reconnect to this Atem to choose an agent.',
                      style: const TextStyle(
                        color: AppColors.muted,
                        height: 1.6,
                      ),
                    ),
                  if (sameManager() &&
                      machine != null &&
                      machine.trustGeneration == host.trustGeneration &&
                      (machine.status?.canConnect == true ||
                          (connected && machine.profileReconnectRequired)))
                    TextButton(
                      onPressed: controller.busy || !controller.foreground
                          ? null
                          : () => controller.selectHost(machine),
                      child: const Text('Reconnect to host'),
                    ),
                  for (final profile in profiles)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: ProviderSymbol(provider: profile.provider),
                      title: Text(profile.name),
                      subtitle: profile.name == profile.provider
                          ? null
                          : Text(profile.provider),
                      trailing: Icon(
                        selected?.id == profile.id &&
                                selected?.revision == profile.revision
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        color: AppColors.olive,
                      ),
                      onTap: submitted
                          ? null
                          : () => setState(() {
                              selected = profile;
                              authChoice = null;
                              modelChoice = null;
                            }),
                    ),
                  if (profile != null)
                    LaunchOptions(
                      profile: profile,
                      auth: auth,
                      model: model,
                      enabled: !submitted,
                      onAuth: (value) => setState(() => authChoice = value),
                      onModel: (value) => setState(() => modelChoice = value),
                    ),
                  const SizedBox(height: 20),
                  if (profile != null) ...[
                    const SectionLabel('Workspace'),
                    if (loadingList)
                      const LinearProgressIndicator()
                    else if (listError != null && scope != null) ...[
                      Text(listError!),
                      TextButton(
                        onPressed: () => load(scope),
                        child: const Text('Retry workspace list'),
                      ),
                    ] else if (choices.isEmpty &&
                        choice == null &&
                        (catalog?.roots.isEmpty ?? true))
                      Text(
                        supportsWorkspaces
                            ? 'No recorded workspaces on this Atem.'
                            : 'Workspace launch is unavailable on this connection.',
                        style: const TextStyle(color: AppColors.muted),
                      ),
                    if (catalog != null && choices.length > 3)
                      Builder(
                        builder: (button) => ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.folder_outlined),
                          title: Text(choice?.path ?? 'Choose saved workspace'),
                          subtitle: Text(
                            choice?.root ??
                                '${choices.length} saved workspaces',
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: submitted || controller.busy
                              ? null
                              : () => chooseWorkspace(
                                  button,
                                  SavedWorkspacePicker(
                                    controller: controller,
                                    catalog: catalog,
                                    selected: choice,
                                  ),
                                ),
                        ),
                      )
                    else
                      for (final entry in [
                        ...choices,
                        if (choice != null &&
                            !choices.any((entry) => entry.id == choice.id))
                          choice,
                      ])
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.folder_outlined),
                          title: Text(
                            entry.path.isEmpty ? entry.root : entry.path,
                          ),
                          subtitle: entry.path.isEmpty
                              ? null
                              : Text(entry.root),
                          trailing: Icon(
                            choice != null && entry.id == choice.id
                                ? Icons.radio_button_checked
                                : Icons.radio_button_off,
                            color: AppColors.olive,
                          ),
                          onTap: submitted
                              ? null
                              : () => setState(() => workspace = entry),
                        ),
                    if (catalog?.more == true)
                      const Text(
                        'Atem returned its 256 most recently used workspaces. Browse folders to find others.',
                      ),
                    if (scope != null && catalog?.roots.isNotEmpty == true)
                      Builder(
                        builder: (buttonContext) => TextButton.icon(
                          icon: const Icon(Icons.folder_open_outlined),
                          label: const Text('Browse folders'),
                          onPressed: submitted || controller.busy
                              ? null
                              : () => chooseWorkspace(
                                  buttonContext,
                                  WorkspaceBrowser(
                                    controller: controller,
                                    scope: scope,
                                  ),
                                ),
                        ),
                      ),
                    const SizedBox(height: 16),
                  ],
                  if (!submitted)
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed:
                            profile == null ||
                                choice == null ||
                                scope == null ||
                                previousLaunch?.pending == true ||
                                !supportsWorkspaces ||
                                !controller.foreground ||
                                state.access != DeviceAccess.control ||
                                controller.busy
                            ? null
                            : () async {
                                if (submitted) return;
                                launchBeforeSubmit = previousLaunch?.requestId;
                                setState(() {
                                  submitted = true;
                                  launched = profile;
                                });
                                final result = await controller.launch(
                                  profile,
                                  choice,
                                  scope,
                                  auth: auth,
                                  model: model,
                                );
                                if (context.mounted && sameManager()) {
                                  setState(() => receipt = result);
                                }
                              },
                        child: Text(
                          controller.busy ? 'Creating agent…' : 'Create agent',
                        ),
                      ),
                    ),
                  if (submitted && sameManager())
                    Padding(
                      padding: const EdgeInsets.only(top: 14),
                      child: Text(
                        switch (receipt?.status) {
                          _ when refusal != null => launchRefusalMessage(
                            refusal,
                            mode: report?.mode,
                            provider: launched?.provider,
                          ),
                          'started' when !connected => 'Agent started. Reconnect to this host to open its chat.',
                          'started'
                              when session != null &&
                                  (target != session.target ||
                                      session.lifecycle !=
                                          AgentLifecycle.running) =>
                            'The original agent process has ended. Open Agents to see what is running.',
                          'started' when session?.chatAvailable == false => 'Agent started. This session does not support chat.',
                          'started' =>
                            'Agent started. Waiting for its chat on this host.',
                          'failed' => switch (receipt?.detail) {
                            final detail? =>
                              'The agent failed to start: $detail.',
                            null => 'The agent failed to start.',
                          },
                          'refused' => switch (receipt?.refusalCode) {
                            'busy' =>
                              'Atem was busy when it received this launch.',
                            'forbidden' => 'Atem did not allow this profile and workspace for this phone.',
                            'invalid_request' => 'Atem could not accept the launch request as sent.',
                            'request_id_reused' => 'Atem already has a different launch under this request ID. Check the agents on this host.',
                            _ => 'The host refused this launch.',
                          },
                          'outcome_unknown' => 'The host could not confirm the outcome. Check its agents before starting another.',
                          _ when signIn != null && !connected =>
                            'Reconnect to this host to check the sign-in.',
                          _ when signIn != null =>
                            'Sign in to finish starting the agent.',
                          _ when receipt?.pending == true =>
                            'Checking the original launch…',
                          _ when controller.busy => 'Starting agent…',
                          _ => 'Could not confirm this launch. Check the host’s agents before starting another.',
                        },
                        style: const TextStyle(
                          fontSize: 12,
                          height: 1.6,
                          color: AppColors.muted,
                        ),
                      ),
                    ),
                  if (submitted && sameManager() && summary != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        summary,
                        style: const TextStyle(
                          fontSize: 12,
                          height: 1.6,
                          color: AppColors.muted,
                        ),
                      ),
                    ),
                  if (submitted && sameManager() && connected && signIn != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 14),
                      child: SignInCard(
                        key: ValueKey(('sign-in', receipt?.requestId)),
                        signIn: signIn,
                        hostName: machine?.name ?? host.name,
                        enabled: !controller.busy && controller.foreground,
                        onStart: (kind) => step(
                          (saved, trust) => controller.signInStart(
                            reviewed.context,
                            host.id,
                            trust,
                            saved,
                            kind,
                          ),
                        ),
                        onOpen: () {
                          if (signIn.url case final url? when sheetActive()) {
                            unawaited(controller.openSignIn(url));
                          }
                        },
                        onCode: (code) => step(
                          (saved, trust) => controller.signInCode(
                            reviewed.context,
                            host.id,
                            trust,
                            saved,
                            code,
                          ),
                        ),
                        onCancel: () => step(
                          (saved, trust) => controller.signInCancel(
                            reviewed.context,
                            host.id,
                            trust,
                            saved,
                          ),
                        ),
                      ),
                    ),
                  if (refusal != null && scope != null)
                    TextButton(
                      onPressed: controller.busy
                          ? null
                          : () {
                              if (!sheetActive()) return;
                              setState(() {
                                receipt = null;
                                submitted = false;
                                automaticChecks = 0;
                              });
                            },
                      child: const Text('Try again'),
                    ),
                  if (receipt?.status == 'refused' &&
                      const {
                        'busy',
                        'forbidden',
                        'invalid_request',
                      }.contains(receipt?.refusalCode) &&
                      scope != null)
                    TextButton(
                      onPressed: controller.busy || loadingList
                          ? null
                          : () async {
                              if (!sheetActive() || controller.busy) return;
                              setState(() {
                                receipt = null;
                                submitted = false;
                                selected = null;
                                workspace = null;
                                automaticChecks = 0;
                              });
                              await refreshOptions();
                            },
                      child: const Text('Choose profile and workspace again'),
                    ),
                  if (connected &&
                      receipt?.pending == true &&
                      signIn == null &&
                      automaticChecks >= 6)
                    TextButton(
                      onPressed: controller.busy || !controller.foreground
                          ? null
                          : check,
                      child: const Text('Check launch'),
                    ),
                  if (controller.error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(controller.error!),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
  poll?.cancel();
  follow?.cancel();
  scroll.dispose();
  listGeneration++;
  selectionScope = null;
  controller.closeWorkspaceList();
  if (context.mounted && opened != null && ready(opened)) {
    await controller.selectConversation(opened);
  }
}

/// Due manager requests. Only the native reviewer, after the owner enters the
/// code and confirms on the device, can answer one; this card just opens it.
class ManagerRequestNotices extends StatelessWidget {
  const ManagerRequestNotices({super.key, required this.controller});
  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) {
    final state = controller.snapshot!;
    final dates = MaterialLocalizations.of(context);
    final enabled = controller.foreground && !controller.busy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionLabel(
          'Manager requests',
          trailing: Text(
            '${state.managerRequests.length}',
            style: const TextStyle(color: AppColors.amber, fontSize: 12),
          ),
        ),
        for (final request in state.managerRequests)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: QuietCard(
              key: ValueKey('manager-request-${request.id}'),
              color: AppColors.sage,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.admin_panel_settings_outlined, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          request.name,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  SelectableText(
                    request.device,
                    style: const TextStyle(
                      fontFamily: 'PlexMono',
                      fontSize: 11,
                      color: AppColors.muted,
                    ),
                  ),
                  const SizedBox(height: 9),
                  Text(
                    'Asks to manage this account. Code expires at '
                    '${dates.formatTimeOfDay(TimeOfDay.fromDateTime(request.expires.toLocal()))}.',
                    style: const TextStyle(
                      fontSize: 12,
                      height: 1.6,
                      color: AppColors.muted,
                    ),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    key: ValueKey('manager-request-review-${request.id}'),
                    onPressed: enabled
                        ? () => unawaited(
                            controller.reviewManagerRequests(
                              state,
                              request: request.id,
                            ),
                          )
                        : null,
                    child: const Text('Review'),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _RecoveryRequests extends StatelessWidget {
  const _RecoveryRequests({required this.controller});
  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) {
    final state = controller.snapshot!;
    return Card(
      child: ExpansionTile(
        initiallyExpanded: state.recoveryRequests.length == 1,
        leading: const Icon(Icons.phonelink_lock_outlined),
        title: Text(
          state.recoveryRequests.length == 1
              ? 'Device recovery request'
              : 'Device recovery requests (${state.recoveryRequests.length})',
        ),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        children: [
          const Text(
            'Compare the device ID with the one shown on the replacement phone.',
          ),
          for (final row in state.recoveryRequests)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: SelectableText(row.device),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Requested access: ${row.roles.join(', ')}'),
                  Wrap(
                    spacing: 12,
                    children: [
                      TextButton(
                        onPressed: controller.busy
                            ? null
                            : () =>
                                  controller.decideRecovery(state, row, false),
                        child: const Text('Decline'),
                      ),
                      FilledButton(
                        onPressed: controller.busy
                            ? null
                            : () => controller.decideRecovery(state, row, true),
                        child: const Text('Approve'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Opens the offer page: [offering] makes a new offer to that device; without
/// it, the open offer to [device] is shown again.
void _openManagerOffer(
  BuildContext context,
  WorkspaceController controller,
  WorkspaceSnapshot state,
  String device, {
  TrustedDevice? offering,
}) {
  if (offering != null && !controller.canOfferManagerAccess(state, offering)) {
    return;
  }
  unawaited(
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ManagerOfferScreen(
          controller: controller,
          reviewed: state,
          device: device,
          offering: offering,
        ),
      ),
    ),
  );
}

class AccountHome extends StatefulWidget {
  const AccountHome({super.key, required this.controller});
  final WorkspaceController controller;
  @override
  State<AccountHome> createState() => _AccountHomeState();
}

class _AccountHomeState extends State<AccountHome> {
  final _title = GlobalKey();

  /// An in-app confirmation only: no biometric prompt.
  Future<void> _leaveKeyRows(WorkspaceSnapshot reviewed, KeyStatus key) async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Leave ${key.rows} behind?'),
        content: const Text(
          "No host knows the project these rows belong to, so they can't move to the new key. They stay on Station, but no device or host can read them again. The key switch then finishes.",
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Leave behind'),
          ),
        ],
      ),
    );
    if (leave != true || !mounted) return;
    await widget.controller.leaveKeyRowsBehind(reviewed);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final state = controller.snapshot!;
    final landing = ModalRoute.isCurrentOf(context) == true
        ? controller.openTarget
        : null;
    checkOpenTarget(controller, WorkspaceTab.account, state);
    // Built in full, not lazily, so an open target's section far down the
    // page exists to take it.
    return RevealNewContent(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              key: _title,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Flexible(
                  child: Text(
                    'Account',
                    style: TextStyle(fontFamily: 'PlexSerif', fontSize: 32),
                  ),
                ),
                if (state.enrolled)
                  IconButton(
                    tooltip: 'Refresh device list',
                    onPressed: controller.busy ? null : controller.refresh,
                    icon: const Icon(Icons.refresh),
                  ),
              ],
            ),
            const SizedBox(height: 28),
            Text(
              state.account!.displayName,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 21),
            ),
            Row(
              children: [
                Flexible(
                  child: Text(
                    state.account!.id,
                    key: const ValueKey('account-id'),
                    style: const TextStyle(
                      fontFamily: 'PlexMono',
                      fontSize: 12,
                      color: AppColors.muted,
                    ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('copy-account-id'),
                  tooltip: 'Copy account ID',
                  visualDensity: VisualDensity.compact,
                  color: AppColors.muted,
                  icon: const Icon(Icons.copy_outlined, size: 15),
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: state.account!.id),
                    );
                    if (context.mounted) {
                      showNote(context, 'Account ID copied', below: _title);
                    }
                  },
                ),
              ],
            ),
            const SectionLabel('Your account'),
            if (state.recoveryRequests.isNotEmpty)
              _RecoveryRequests(controller: controller),
            if (state.enrolled &&
                state.managesDeviceList &&
                state.recoveryKitAvailable &&
                state.deviceListGenesis != null)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.key_outlined),
                title: const Text('Show Recovery Kit'),
                onTap: controller.busy || !controller.foreground
                    ? null
                    : () => controller.showRecoveryKit(state),
              ),
            if (state.enrolled &&
                state.enrollmentAvailable &&
                !state.preview &&
                state.deviceId.isNotEmpty)
              // Only scrolls: the screen answers verifier requests once open.
              OpenTargetAnchor(
                key: const ValueKey('open-device-compatibility'),
                controller: controller,
                target: OpenTarget.deviceCompatibility,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.verified_user_outlined),
                  title: const Text('Device compatibility'),
                  onTap: () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => DeviceVerifierScreen(
                        controller: controller,
                        reviewed: state,
                      ),
                    ),
                  ),
                ),
              ),
            if (state.enrolled &&
                (state.managerRequestAvailable || state.managerSetupPending))
              OpenTargetAnchor(
                key: const ValueKey('open-manager-access'),
                controller: controller,
                target: OpenTarget.managerSetup,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.admin_panel_settings_outlined),
                  title: Text(
                    state.managerSetupPending
                        ? 'Finish Manager Setup'
                        : state.managerRequestApproved
                        ? 'Manager Request Approved'
                        : 'Manager Access',
                  ),
                  subtitle:
                      state.managerOfferReceived && !state.managerSetupPending
                      ? const Text(
                          'A manager offered this phone manager access.',
                          key: ValueKey('manager-offer-received'),
                        )
                      : null,
                  onTap: controller.busy || !controller.foreground
                      ? null
                      : () => controller.requestManagerAccess(state),
                ),
              ),
            if (state.enrolled && state.managesDeviceList && !state.preview)
              ListTile(
                key: const ValueKey('review-manager-requests'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.admin_panel_settings_outlined),
                title: const Text('Review Manager Requests'),
                trailing: state.managerRequests.isEmpty
                    ? null
                    : Text(
                        '${state.managerRequests.length}',
                        style: const TextStyle(color: AppColors.amber),
                      ),
                onTap: controller.busy || !controller.foreground
                    ? null
                    : () => controller.reviewManagerRequests(state),
              ),
            if (state.deviceInvitationAvailable)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.add_to_home_screen_rounded),
                title: const Text('Add a trusted device'),
                onTap: controller.busy
                    ? null
                    : () => controller.inviteDevice(state),
              ),
            if (state.enrolled && state.managesDeviceList)
              if (state.managerOffer case final offer?)
                ListTile(
                  key: const ValueKey('open-manager-offer'),
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.admin_panel_settings_outlined),
                  title: Text('Manager offer to ${offer.device}'),
                  subtitle: Text(
                    offer.accepted
                        ? 'Accepted. Open to finish.'
                        : 'Waiting for the device to accept.',
                  ),
                  onTap: !controller.foreground
                      ? null
                      : () => _openManagerOffer(
                          context,
                          controller,
                          state,
                          offer.device,
                        ),
                ),
            if (state.enrolled &&
                state.managesDeviceList &&
                state.trustedDevices.isNotEmpty)
              OpenTargetAnchor(
                key: const ValueKey('open-trusted-devices'),
                controller: controller,
                target: OpenTarget.trustedDevices,
                child: ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  initiallyExpanded: landing == OpenTarget.trustedDevices,
                  leading: const Icon(Icons.devices_rounded),
                  title: const Text('Trusted devices'),
                  children: [
                    for (final device in state.trustedDevices) ...[
                      ListTile(title: SelectableText(device.device)),
                      for (final role in TrustedDeviceRole.values)
                        SwitchListTile(
                          title: Text(switch (role) {
                            TrustedDeviceRole.control => 'Control agents',
                            TrustedDeviceRole.manage =>
                              'Manage devices and account access',
                          }),
                          value: device.roles.contains(role.name),
                          // Turning manage on makes an offer the device accepts.
                          onChanged:
                              controller.busy ||
                                  !controller.foreground ||
                                  state.managerOffer != null
                              ? null
                              : (allow) =>
                                    role == TrustedDeviceRole.manage && allow
                                    ? _openManagerOffer(
                                        context,
                                        controller,
                                        state,
                                        device.device,
                                        offering: device,
                                      )
                                    : controller.changeDeviceRole(
                                        state,
                                        device,
                                        role,
                                        allow,
                                      ),
                        ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed:
                              controller.busy ||
                                  !controller.foreground ||
                                  state.managerOffer != null
                              ? null
                              : () => controller.removeTrustedDevice(
                                  state,
                                  device,
                                ),
                          child: const Text('Remove device'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            if (state.enrolled &&
                state.managesDeviceList &&
                state.deviceListHead != null &&
                state.hosts.isNotEmpty)
              OpenTargetAnchor(
                key: const ValueKey('open-paired-hosts'),
                controller: controller,
                target: OpenTarget.pairedHosts,
                child: ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  initiallyExpanded: landing == OpenTarget.pairedHosts,
                  leading: const Icon(Icons.dns_outlined),
                  title: const Text('Paired hosts'),
                  children: [
                    // Children build only while the tile is open.
                    HostListWatch(
                      controller: controller,
                      child: const SizedBox.shrink(),
                    ),
                    for (final host in state.hosts)
                      ListTile(
                        title: Text(host.displayName),
                        subtitle: Row(
                          key: ValueKey('paired-host-status-${host.id}'),
                          children: [
                            HostStatusDot(status: host.status),
                            const SizedBox(width: 6),
                            Text(host.status?.label ?? ''),
                          ],
                        ),
                        onTap:
                            host.status?.canConnect != true ||
                                controller.busy ||
                                !controller.foreground ||
                                host.trustGeneration == null
                            ? null
                            : () => controller.selectHost(
                                host,
                                reviewedContext: state.context,
                              ),
                        trailing: PopupMenuButton<String>(
                          tooltip: 'Options for ${host.displayName}',
                          enabled:
                              !controller.busy &&
                              controller.canReviewPairedHost(state, host),
                          onSelected: (action) {
                            if (action == 'remove') {
                              unawaited(controller.removeHost(state, host));
                            }
                          },
                          itemBuilder: (_) => const [
                            PopupMenuItem(
                              value: 'remove',
                              child: Text('Remove host'),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            _setting(
              'Agora.Build account',
              Icons.open_in_new,
              () => controller.openExternal(
                Uri.parse('${state.environment.portal}/account/'),
              ),
            ),
            if (state.enrolled &&
                state.managesDeviceList &&
                state.integrationReviewAvailable)
              _setting(
                'Integrations',
                Icons.extension_outlined,
                () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => IntegrationsPage(
                      controller: controller,
                      reviewed: state,
                    ),
                  ),
                ),
              ),
            OpenTargetAnchor(
              key: const ValueKey('open-device-setup'),
              controller: controller,
              target:
                  state.access == DeviceAccess.notEnrolled ||
                      state.access == DeviceAccess.pending
                  ? OpenTarget.managerSetup
                  : null,
              open: (context) => showDeviceAccess(context, controller),
              child: _setting(
                'Devices & security',
                Icons.verified_user_outlined,
                () => _info(context, 'Devices & security', [
                  const Text(
                    'Your trusted devices authorize access to your account’s Atem instances.',
                  ),
                  const SizedBox(height: 16),
                  Text(
                    state.access == DeviceAccess.revoked
                        ? '$removedDeviceMessage $lostManagersHelp'
                        : state.enrolled && !state.managesDeviceList
                        ? '$managerOnlyHelp $lostManagersHelp'
                        : 'Create a device list to pair your first Atem. To use an existing list, scan a manager’s invitation or restore from its Recovery Kit.',
                    style: const TextStyle(height: 1.7, color: AppColors.muted),
                  ),
                  if (state.access == DeviceAccess.revoked) ...[
                    const SizedBox(height: 20),
                    SetUpAsNewDeviceButton(controller: controller),
                  ],
                  if (state.access == DeviceAccess.notEnrolled ||
                      state.access == DeviceAccess.pending) ...[
                    const SizedBox(height: 20),
                    DeviceAccessButton(controller: controller),
                  ],
                ]),
              ),
            ),
            _setting(
              'This device',
              Icons.smartphone_rounded,
              () => _info(context, 'This device', [
                DeviceNameRow(controller: controller),
                const SizedBox(height: 12),
                Text(switch (state.access) {
                  DeviceAccess.control => 'Verified · Control access',
                  DeviceAccess.view => 'Verified · View access',
                  DeviceAccess.notEnrolled => 'Not yet enrolled',
                  DeviceAccess.pending => 'Device setup in progress',
                  DeviceAccess.enrolled => 'Device enrollment saved',
                  DeviceAccess.unavailable =>
                    'Device access status unavailable',
                  DeviceAccess.revoked => removedDeviceTitle,
                }),
                const SizedBox(height: 14),
                if (state.deviceId.isNotEmpty)
                  SelectableText(
                    state.deviceId,
                    style: const TextStyle(
                      fontFamily: 'PlexMono',
                      fontSize: 11,
                    ),
                  ),
                if (state.access == DeviceAccess.notEnrolled ||
                    state.access == DeviceAccess.pending) ...[
                  const SizedBox(height: 18),
                  DeviceAccessButton(controller: controller),
                ],
                if (state.access == DeviceAccess.revoked) ...[
                  const SizedBox(height: 18),
                  SetUpAsNewDeviceButton(controller: controller),
                ],
              ]),
            ),
            if (state.keyStatus case final key?)
              ListTile(
                key: const ValueKey('account-key-status'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.lock_outline),
                title: const Text('Account data encryption'),
                subtitle: Text(key.text),
              ),
            if (state.keyStatus case final key?
                when state.managesDeviceList && key.canLeaveRows)
              ListTile(
                key: const ValueKey('leave-key-rows'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.playlist_remove_rounded),
                title: const Text('Leave rows behind'),
                onTap: !controller.foreground || controller.busy
                    ? null
                    : () => _leaveKeyRows(state, key),
              ),
            if (state.managesDeviceList && state.keyStatus?.kid != null)
              ListTile(
                key: const ValueKey('show-encryption-recovery-key'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.key_outlined),
                title: const Text('Show encryption recovery key'),
                subtitle: state.recoveryKeyStale
                    ? const Text(
                        'The key changed. Your saved encryption recovery key is out of date. Show it to save the new one.',
                        key: ValueKey('recovery-key-stale'),
                        style: TextStyle(color: AppColors.amber),
                      )
                    : const Text('Recovers encrypted Atem data'),
                onTap: !controller.foreground || controller.busy
                    ? null
                    : () => controller.showEncryptionRecoveryKey(state),
              ),
            const SectionLabel('Preferences'),
            _setting(
              'Notifications',
              Icons.notifications_none,
              () => _info(context, 'Notifications', const [
                Text(
                  'Pending approvals appear in Chats while you are connected.',
                ),
                SizedBox(height: 16),
                Text(
                  'Offline push setup is not available in this foundation build.',
                  style: TextStyle(color: AppColors.muted, height: 1.7),
                ),
              ]),
            ),
            _setting(
              'Station',
              Icons.hub_outlined,
              () => _info(context, 'Station', [
                Text(
                  state.station == state.environment.station
                      ? 'Built-in Station'
                      : 'Custom Station',
                ),
                const SizedBox(height: 14),
                SelectableText(
                  state.station,
                  style: const TextStyle(fontFamily: 'PlexMono', fontSize: 12),
                ),
                const SizedBox(height: 14),
                const Text(
                  'This device connects to the Station independently of your Mac.',
                  style: TextStyle(color: AppColors.muted, height: 1.7),
                ),
                Builder(
                  builder: (sheet) => TextButton(
                    onPressed: controller.busy
                        ? null
                        : () async {
                            final station = await chooseStation(sheet, state);
                            if (station == null ||
                                station == state.station ||
                                !sheet.mounted ||
                                ModalRoute.of(sheet)?.isCurrent != true) {
                              return;
                            }
                            Navigator.pop(sheet);
                            await controller.selectStation(state, station);
                          },
                    child: const Text('Change Station'),
                  ),
                ),
                if (state.loginAvailable && !state.preview)
                  _StationOwnershipReview(
                    controller: controller,
                    reviewed: state,
                  ),
                if (state.enrolled && state.managesDeviceList && !state.preview)
                  StationServersTile(controller: controller, reviewed: state),
              ]),
            ),
            if (state.canChangeEnvironment) ...[
              const SectionLabel('Development'),
              const Text(
                'Changing servers signs out and closes this device’s connections.',
                style: TextStyle(
                  color: AppColors.muted,
                  fontSize: 11,
                  height: 1.6,
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final environment in ServerEnvironment.values)
                    ChoiceChip(
                      label: Text(environment.label),
                      selected: state.environment == environment,
                      onSelected: controller.busy
                          ? null
                          : (_) async {
                              if (environment != state.environment &&
                                  await _confirm(
                                    context,
                                    'Change servers?',
                                    'Sign out and connect to ${environment.label.toLowerCase()} servers?',
                                    'Change servers',
                                  )) {
                                await controller.selectEnvironment(environment);
                              }
                            },
                    ),
                ],
              ),
            ],
            const SizedBox(height: 28),
            if (state.loginAvailable && !state.preview)
              OutlinedButton.icon(
                onPressed: controller.busy || !controller.foreground
                    ? null
                    : () => controller.signIn(chooseAccount: true),
                icon: const Icon(Icons.switch_account_outlined),
                label: const Text('Switch account'),
              ),
            OutlinedButton(
              onPressed: controller.busy
                  ? null
                  : () async {
                      if (await _confirm(
                        context,
                        'Sign out?',
                        'Close this device’s current connections and sign out of Agora.Build?',
                        'Sign out',
                      )) {
                        await controller.signOut();
                      }
                    },
              child: const Text('Sign out'),
            ),
            const Divider(height: 40),
            _setting(
              'About Astation',
              Icons.info_outline,
              () => _info(context, 'Astation', const [
                Text('Keep building. Anywhere. Your way.'),
                SizedBox(height: 16),
                Text(
                  'Version 0.1.0 · Mobile foundation',
                  style: TextStyle(color: AppColors.muted),
                ),
                SizedBox(height: 8),
                Text(
                  'iOS + Android · phone, tablet and folding displays',
                  style: TextStyle(fontSize: 12, color: AppColors.muted),
                ),
              ]),
            ),
          ],
        ),
      ),
    );
  }

  Widget _setting(String title, IconData icon, VoidCallback onTap) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon, size: 20, color: AppColors.muted),
    title: Text(title, style: const TextStyle(fontSize: 13)),
    trailing: const Icon(Icons.chevron_right, size: 17),
    onTap: onTap,
  );
}

/// Once [tab] is built from a [state] that settles the open target, drops
/// the target after the frame unless its section's anchor took it.
void checkOpenTarget(
  WorkspaceController controller,
  WorkspaceTab tab,
  WorkspaceSnapshot state,
) {
  final target = controller.openTarget;
  if (target == null || !controller.claimOpenTargetCheck(tab, state)) return;
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => controller.openTargetMissed(target),
  );
}

/// Where a development launch's [target] lands when this first appears:
/// [open] shows the screen behind [child], or else the list scrolls to it.
/// Neither happens over another route or sheet.
class OpenTargetAnchor extends StatefulWidget {
  const OpenTargetAnchor({
    super.key,
    required this.controller,
    required this.target,
    required this.child,
    this.open,
  });
  final WorkspaceController controller;
  final OpenTarget? target;
  final void Function(BuildContext context)? open;
  final Widget child;
  @override
  State<OpenTargetAnchor> createState() => _OpenTargetAnchorState();
}

class _OpenTargetAnchorState extends State<OpenTargetAnchor> {
  // Only on first appearance: a later change of state never opens it.
  @override
  void initState() {
    super.initState();
    final target = widget.target;
    if (target == null || widget.controller.openTarget != target) return;
    widget.controller.openTargetShown(target);
    final open = widget.open;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
      if (open != null) {
        open(context);
      } else {
        unawaited(
          Scrollable.ensureVisible(
            context,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutCubic,
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _StationOwnershipReview extends StatefulWidget {
  const _StationOwnershipReview({
    required this.controller,
    required this.reviewed,
  });
  final WorkspaceController controller;
  final WorkspaceSnapshot reviewed;

  @override
  State<_StationOwnershipReview> createState() =>
      _StationOwnershipReviewState();
}

class _StationOwnershipReviewState extends State<_StationOwnershipReview> {
  String? status;
  bool checking = false;
  StationOwnership? ownership;
  StationOwnershipReceipt? reference;

  Future<void> review() async {
    setState(() {
      checking = true;
      status = null;
    });
    final result = await widget.controller.reviewStationOwnership(
      widget.reviewed,
    );
    if (!mounted) return;
    setState(() {
      status = result;
      checking = false;
    });
  }

  Future<void> manage({bool submit = false}) async {
    setState(() {
      checking = true;
      status = null;
    });
    final result = await widget.controller.stationOwnership(
      widget.reviewed,
      change: submit ? ownership : null,
      reference: submit ? reference : null,
    );
    if (!mounted) return;
    setState(() {
      ownership = result;
      reference = null;
      checking = false;
      if (result == null) {
        status =
            widget.controller.error ??
            'An enrolled manager can change Station ownership.';
      }
    });
  }

  Future<void> useReceipt(StationOwnership reviewed) async {
    String input = '';
    String? message;
    final selected = await showDialog<StationOwnershipReceipt>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, change) => AlertDialog(
          title: const Text('Use a manager’s receipt'),
          content: TextField(
            autofocus: true,
            maxLines: 4,
            maxLength: 4096,
            decoration: InputDecoration(
              labelText: 'Ownership receipt',
              errorText: message,
            ),
            onChanged: (value) => input = value,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                try {
                  final receipt = StationOwnershipReceipt(input.trim());
                  if (!receipt.matches(reviewed)) throw const FormatException();
                  Navigator.pop(context, receipt);
                } on FormatException {
                  change(
                    () => message = 'Paste the receipt for this device list.',
                  );
                } on TypeError {
                  change(
                    () => message = 'Paste the receipt for this device list.',
                  );
                }
              },
              child: const Text('Use receipt'),
            ),
          ],
        ),
      ),
    );
    if (mounted && selected != null && ownership == reviewed) {
      setState(() => reference = selected);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (_, _) {
      if (widget.controller.snapshot?.context != widget.reviewed.context ||
          widget.controller.snapshot?.account?.id !=
              widget.reviewed.account?.id) {
        return const SizedBox.shrink();
      }
      final enabled =
          !checking && !widget.controller.busy && widget.controller.foreground;
      final state = widget.controller.snapshot!;
      final view = ownership;
      final receipt = reference ?? view?.receipt;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 16),
          OutlinedButton(
            onPressed: enabled ? review : null,
            child: const Text('Review incoming request'),
          ),
          if (state.enrolled && state.managesDeviceList) ...[
            if (view == null)
              OutlinedButton(
                onPressed: enabled ? () => manage() : null,
                child: const Text('Manage ownership'),
              )
            else ...[
              const SizedBox(height: 12),
              Text(
                view.pending
                    ? 'A signed request is pending. If another owner’s approval is needed, they can review it in Account → Station.'
                    : receipt == null
                    ? 'This phone has no saved ownership receipt.'
                    : receipt.bound
                    ? 'Owner on receipt: ${receipt.owner} · Version ${receipt.version}'
                    : 'Unbound on receipt · Version ${receipt.version}',
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: enabled ? () => manage(submit: true) : null,
                child: Text(switch (view.action(state.account!.id, reference)) {
                  StationOwnershipAction.bind => 'Link to my account',
                  StationOwnershipAction.transfer => 'Transfer to my account',
                  StationOwnershipAction.unbind => 'Unlink from my account',
                  StationOwnershipAction.retry => 'Check previous request',
                }),
              ),
              if (!view.pending)
                TextButton(
                  onPressed: enabled ? () => useReceipt(view) : null,
                  child: const Text('Use a receipt from another manager'),
                ),
              if (view.receipt case final saved?)
                TextButton(
                  onPressed: enabled
                      ? () async {
                          await Clipboard.setData(
                            ClipboardData(text: saved.json),
                          );
                          if (mounted) {
                            setState(
                              () => status = 'Saved ownership receipt copied.',
                            );
                          }
                        }
                      : null,
                  child: const Text('Copy saved receipt'),
                ),
            ],
          ],
          if (checking) const LinearProgressIndicator(),
          if (status != null) Text(status!),
        ],
      );
    },
  );
}

Future<void> _info(BuildContext context, String title, List<Widget> children) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SizedBox(
        width: double.infinity,
        child: RevealNewContent(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 30),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 20),
                ...children,
              ],
            ),
          ),
        ),
      ),
    );

Future<bool> _confirm(
  BuildContext context,
  String title,
  String message,
  String action,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;

class CodeLabel extends StatelessWidget {
  const CodeLabel(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: AppColors.sage,
      borderRadius: BorderRadius.circular(9),
    ),
    child: RevealNewContent(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SelectableText(
          text,
          style: const TextStyle(
            fontFamily: 'PlexMono',
            fontSize: 11,
            height: 1.6,
          ),
        ),
      ),
    ),
  );
}
