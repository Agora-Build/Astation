import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import 'agent_auth.dart';
import 'controller.dart';
import 'gateway.dart';
import 'models.dart';
import 'note.dart';
import 'theme.dart';
import 'workspace.dart';
import 'reveal.dart';

class ConversationPane extends StatefulWidget {
  const ConversationPane({
    super.key,
    required this.controller,
    required this.target,
  });
  final WorkspaceController controller;
  final AgentTarget target;
  @override
  State<ConversationPane> createState() => _ConversationPaneState();
}

class _ConversationPaneState extends State<ConversationPane> {
  // Notes drop in under this row.
  final _title = GlobalKey();
  late final _draft = TextEditingController(
    text: widget.controller.draft(widget.target),
  );
  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final agent = controller.agent(widget.target);
    if (agent == null) {
      final host = controller.host(widget.target.host);
      final connecting = host?.connecting == true;
      return Material(
        color: AppColors.surface,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              IconButton(
                tooltip: 'Back to conversations',
                onPressed: controller.closeConversation,
                icon: const Icon(Icons.chevron_left),
              ),
              Expanded(
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        host?.displayName ?? widget.target.host,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      if (connecting)
                        const Text('Connecting to host…')
                      else
                        OutlinedButton(
                          onPressed: controller.foreground && !controller.busy
                              ? () => controller.reconnectConversation(
                                  widget.target,
                                )
                              : null,
                          child: const Text('Reconnect to chat'),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    final conversation = controller.conversation(widget.target);
    final draft = controller.draft(widget.target);
    if (_draft.text != draft) {
      _draft.value = TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(offset: draft.length),
      );
    }
    return Material(
      color: AppColors.surface,
      child: Column(
        children: [
          Padding(
            key: _title,
            padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Back to conversations',
                  onPressed: controller.closeConversation,
                  icon: const Icon(Icons.chevron_left),
                ),
                ProviderSymbol(provider: agent.provider),
                const SizedBox(width: 10),
                Expanded(
                  child: InkWell(
                    onTap: () => showConversationSwitcher(context, controller),
                    onLongPress: () =>
                        showConversationSwitcher(context, controller),
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            agent.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${agent.provider} on ${controller.host(agent.target.host)?.displayName ?? agent.target.host}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppColors.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (agent.models.length > 1)
                  Container(
                    constraints: const BoxConstraints(maxWidth: 132),
                    padding: const EdgeInsets.only(left: 6),
                    child: ModelChip(
                      controller: controller,
                      agent: agent,
                      onPressed: () => _chooseModel(controller, agent),
                    ),
                  ),
                if (conversation != null &&
                    (conversation.tasks.isNotEmpty ||
                        conversation.taskRoutes.isNotEmpty))
                  IconButton(
                    key: const ValueKey('agent-tasks'),
                    tooltip: 'Tasks',
                    onPressed: () =>
                        showAgentTasks(context, controller, agent.target),
                    icon: Badge(
                      isLabelVisible: conversation.tasks.any(
                        (task) => !task.isFinished,
                      ),
                      label: Text(
                        '${conversation.tasks.where((task) => !task.isFinished).length}',
                      ),
                      child: const Icon(Icons.task_alt),
                    ),
                  ),
                IconButton(
                  tooltip: 'Conversation details',
                  onPressed: () => showAgentDetails(context, controller, agent),
                  icon: const Icon(Icons.more_horiz),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          if (!agent.connected)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text(
                'Reconnecting. Messages will not be replayed.',
                style: TextStyle(fontSize: 12, color: AppColors.muted),
              ),
            ),
          Expanded(
            child: _ChatTimeline(
              children: [
                if (conversation?.canLoadEarlier ?? false)
                  TextButton(
                    onPressed: controller.busy
                        ? null
                        : () => controller.loadEarlier(agent.target),
                    child: const Text('Load earlier messages'),
                  ),
                if (conversation?.notice case final String notice)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      notice,
                      style: const TextStyle(
                        color: AppColors.muted,
                        fontSize: 12,
                        height: 1.7,
                      ),
                    ),
                  ),
                if (conversation?.canRetryChat == true)
                  TextButton(
                    onPressed:
                        agent.connected &&
                            controller.foreground &&
                            !controller.busy
                        ? () => controller.retryChat(agent.target)
                        : null,
                    child: const Text('Retry chat'),
                  ),
                if (conversation?.loading ?? true)
                  const Center(
                    child: Padding(
                      padding: EdgeInsets.all(30),
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                if (conversation != null &&
                    !conversation.loading &&
                    conversation.notice == null &&
                    conversation.messages.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 40),
                    child: Text(
                      'Start a conversation with this agent.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppColors.muted),
                    ),
                  ),
                for (final message in conversation?.messages ?? <ChatMessage>[])
                  MessageView(
                    key: ValueKey(('message', message.id)),
                    message: message,
                    provider: agent.provider,
                    controller: controller,
                  ),
                for (final request
                    in controller.snapshot?.approvals.where(
                          (item) => item.target == agent.target,
                        ) ??
                        <ApprovalRequest>[])
                  Padding(
                    key: ValueKey(('approval', request.id)),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: ApprovalCard(
                      controller: controller,
                      request: request,
                    ),
                  ),
                if (agent.connected && agent.activity == AgentActivity.working)
                  _AgentTyping(
                    key: const ValueKey('agent-working'),
                    provider: agent.provider,
                  ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              12,
              6,
              12,
              10 + MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (agent.signInNeeded)
                  SignInNeededBanner(provider: agent.provider),
                _ComposerMode(
                  controller: controller,
                  target: agent.target,
                  conversation: conversation,
                ),
                // Ready needs no label and Working has its own bubble.
                if (!agent.connected ||
                    agent.lifecycle == AgentLifecycle.stopped ||
                    agent.activity == AgentActivity.waiting ||
                    agent.activity == AgentActivity.unknown)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
                    child: AgentStatus(agent: agent, fontSize: 12),
                  ),
                Container(
                  padding: const EdgeInsets.fromLTRB(16, 4, 4, 4),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    border: Border.all(color: const Color(0xFFD5DDC8)),
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: TextField(
                            key: const ValueKey('message-composer'),
                            controller: _draft,
                            onChanged: (value) =>
                                controller.saveDraft(agent.target, value),
                            enabled: agent.connected && controller.foreground,
                            minLines: 1,
                            maxLines: 6,
                            maxLength: 32768,
                            textCapitalization: TextCapitalization.sentences,
                            decoration: InputDecoration(
                              hintText: controller.composingTask(agent.target)
                                  ? 'Describe a task…'
                                  : 'Message your agent…',
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              disabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              filled: false,
                              isDense: true,
                              contentPadding: EdgeInsets.zero,
                              counterText: '',
                            ),
                            style: const TextStyle(fontSize: 16, height: 1.4),
                          ),
                        ),
                      ),
                      if (conversation?.interruptReview case final review?)
                        IconButton(
                          tooltip: 'Interrupt response',
                          icon: const Icon(Icons.stop_circle_outlined),
                          onPressed: controller.canOperate(agent.target)
                              ? () =>
                                    _interrupt(controller, agent.target, review)
                              : null,
                        ),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _draft,
                        builder: (context, value, _) => IconButton.filled(
                          key: const ValueKey('send-message'),
                          tooltip: controller.composingTask(agent.target)
                              ? 'Send task'
                              : 'Send',
                          onPressed: value.text.trim().isEmpty
                              ? null
                              : controller.composingTask(agent.target)
                              ? controller.canSendTask(agent.target)
                                    ? () => _sendTask(controller, agent.target)
                                    : null
                              : controller.canOperate(agent.target)
                              ? () => _send(controller, agent.target)
                              : null,
                          style: IconButton.styleFrom(
                            backgroundColor: AppColors.deep,
                            foregroundColor: Colors.white,
                            disabledBackgroundColor: AppColors.sage,
                            disabledForegroundColor: AppColors.muted,
                            minimumSize: const Size(40, 40),
                            fixedSize: const Size(40, 40),
                          ),
                          icon: const Icon(Icons.arrow_upward, size: 20),
                        ),
                      ),
                    ],
                  ),
                ),
                if (controller.snapshot?.access == DeviceAccess.view)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text(
                      'View access',
                      style: TextStyle(fontSize: 10, color: AppColors.muted),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _chooseModel(
    WorkspaceController controller,
    AgentSummary agent,
  ) async {
    final target = agent.target;
    final picked = await showModelPicker(context, agent);
    if (!mounted ||
        picked == null ||
        picked == controller.agent(target)?.model ||
        controller.selected != target) {
      return;
    }
    final result = await controller.setModel(target, picked);
    if (!mounted || result == null || controller.selected != target) return;
    final name = modelLabel(picked);
    showNote(
      context,
      switch (result.status) {
        'completed' => 'Switched to $name',
        _ when wentThrough(result.status) => 'Switching to $name…',
        _ => 'Couldn’t switch to $name: ${_reason(result)}',
      },
      problem: !wentThrough(result.status),
      below: _title,
    );
  }

  Future<void> _interrupt(
    WorkspaceController controller,
    AgentTarget target,
    String review,
  ) async {
    final result = await controller.interruptTurn(target, review);
    if (!mounted || result == null || controller.selected != target) return;
    showNote(
      context,
      switch (result.status) {
        'completed' => 'Interrupted',
        _ when wentThrough(result.status) => 'Interrupting…',
        _ => 'Couldn’t interrupt: ${_reason(result)}',
      },
      problem: !wentThrough(result.status),
      below: _title,
    );
  }

  Future<void> _sendTask(
    WorkspaceController controller,
    AgentTarget target,
  ) async {
    final original = _draft.text;
    final id = await controller.sendTask(target);
    if (!mounted || controller.selected != target) return;
    if (id == null) {
      if (controller.error case final problem?) {
        showNote(context, problem, problem: true, below: _title);
        controller.clearError();
      }
      return;
    }
    if (_draft.text == original && controller.draft(target).isEmpty) {
      _draft.clear();
    }
    showNote(context, 'Task sent. Follow it in Tasks.', below: _title);
  }

  Future<void> _send(WorkspaceController controller, AgentTarget target) async {
    final original = _draft.text;
    var result = await controller.send(target);
    if (!mounted || result == null || controller.selected != target) return;
    final holder = result.controller;
    if (holder != null && result.status == 'takeoverRequired') {
      final approved = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Take over and send?'),
          content: Text(
            '${holder.label} currently controls this agent. Take over to send your message?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Take over and send'),
            ),
          ],
        ),
      );
      if (approved != true ||
          !mounted ||
          controller.selected != target ||
          _draft.text != original) {
        return;
      }
      result = await controller.send(target, takeover: holder);
      if (!mounted || result == null || controller.selected != target) return;
    }
    if (_draft.text == original && controller.draft(target).isEmpty) {
      _draft.clear();
    }
    if ([
      'pending',
      'outcome_unknown',
      'rejected',
      'takeoverRequired',
    ].contains(result.status)) {
      final label = ChatRequestStatus(
        result.requestId,
        result.status,
        result.detail,
      ).label;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.status == 'rejected' && result.detail != null
                ? '$label · ${result.detail}'
                : label,
          ),
        ),
      );
    }
  }
}

/// Chat or Task for the composer, with a task's deadline and route.
class _ComposerMode extends StatelessWidget {
  const _ComposerMode({
    required this.controller,
    required this.target,
    required this.conversation,
  });
  final WorkspaceController controller;
  final AgentTarget target;
  final Conversation? conversation;

  @override
  Widget build(BuildContext context) {
    final chat = conversation;
    // Only a host that answered about tasks gets the switch.
    if (chat == null ||
        (chat.taskRoutes.isEmpty &&
            chat.taskNotice == null &&
            chat.tasks.isEmpty)) {
      return const SizedBox.shrink();
    }
    final task = controller.composingTask(target);
    final routes = chat.taskRoutes;
    final route = controller.taskRoute(target);
    final deadline = controller.taskDeadline(target);
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SegmentedButton<bool>(
                key: const ValueKey('composer-mode'),
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                segments: const [
                  ButtonSegment(value: false, label: Text('Chat')),
                  ButtonSegment(value: true, label: Text('Task')),
                ],
                selected: {task},
                onSelectionChanged: (value) =>
                    controller.setComposingTask(target, value.first),
              ),
              const Spacer(),
              if (task && routes.length > 1 && route != null)
                Flexible(
                  child: PopupMenuButton<TaskRoute>(
                    key: const ValueKey('task-route'),
                    tooltip: 'Task route',
                    position: PopupMenuPosition.under,
                    onSelected: (value) =>
                        controller.setTaskRoute(target, value),
                    itemBuilder: (_) => [
                      for (final item in routes)
                        PopupMenuItem(value: item, child: Text(item.label)),
                    ],
                    child: _MenuChip(Icons.alt_route, route.label),
                  ),
                ),
              if (task)
                PopupMenuButton<Duration>(
                  key: const ValueKey('task-deadline'),
                  tooltip: 'Task deadline',
                  position: PopupMenuPosition.under,
                  onSelected: (value) =>
                      controller.setTaskDeadline(target, value),
                  itemBuilder: (_) => [
                    for (final item in WorkspaceController.taskDeadlines)
                      PopupMenuItem(
                        value: item,
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(_hours(item)),
                          subtitle: Text(switch (item.inHours) {
                            1 => 'A stuck task frees the agent soon',
                            4 => 'For longer jobs',
                            _ => 'The longest Atem allows; a stalled task holds the agent all day',
                          }),
                        ),
                      ),
                  ],
                  child: _MenuChip(Icons.timer_outlined, _hours(deadline)),
                ),
            ],
          ),
          if (task && chat.taskNotice != null && routes.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
              child: Text(
                chat.taskNotice!,
                key: const ValueKey('task-notice'),
                style: const TextStyle(fontSize: 12, color: AppColors.amber),
              ),
            ),
        ],
      ),
    );
  }
}

String _hours(Duration value) => '${value.inHours} h';

class _MenuChip extends StatelessWidget {
  const _MenuChip(this.icon, this.label);
  final IconData icon;
  final String label;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: AppColors.deep),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13, color: AppColors.deep),
          ),
        ),
        const Icon(Icons.arrow_drop_down, size: 18, color: AppColors.deep),
      ],
    ),
  );
}

/// The agent's tasks from this phone, newest first, in Atem's states.
Future<void> showAgentTasks(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target,
) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final tasks = controller.conversation(target)?.tasks ?? const [];
      return RevealNewContent(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(22, 6, 22, 26),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Tasks',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 4),
              Text(
                controller.agent(target)?.name ?? target.session,
                style: const TextStyle(fontSize: 12, color: AppColors.muted),
              ),
              const SizedBox(height: 12),
              if (tasks.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    'No tasks yet. Switch the composer to Task to send one.',
                    style: TextStyle(color: AppColors.muted),
                  ),
                ),
              for (final task in tasks)
                TaskTile(
                  key: ValueKey(('task', task.id)),
                  controller: controller,
                  target: target,
                  task: task,
                ),
            ],
          ),
        ),
      );
    },
  ),
);

class TaskTile extends StatelessWidget {
  const TaskTile({
    super.key,
    required this.controller,
    required this.target,
    required this.task,
  });
  final WorkspaceController controller;
  final AgentTarget target;
  final AgentTask task;

  @override
  Widget build(BuildContext context) {
    final color = switch (task.state) {
      'submitting' || 'submitted' || 'running' => AppColors.live,
      'completed' => AppColors.deep,
      'failed' || 'outcome_unknown' => AppColors.amber,
      _ => AppColors.muted,
    };
    final running = !task.notStarted && !task.isFinished;
    final reply = task.reply;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 6, 6),
      decoration: BoxDecoration(
        border: Border.all(color: AppColors.line),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Text(
              task.prompt ?? 'Task ${task.id.substring(0, 8)}',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                height: 1.4,
                color: task.prompt == null ? AppColors.muted : AppColors.ink,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text.rich(
            key: const ValueKey('task-state'),
            TextSpan(
              children: [
                TextSpan(
                  text: task.label,
                  style: TextStyle(color: color, fontWeight: FontWeight.w600),
                ),
                if (task.detail case final detail?
                    when detail.isNotEmpty && detail != task.state)
                  TextSpan(text: ' · $detail'),
                if (task.deadline case final deadline?)
                  TextSpan(text: ' · ${_hours(deadline)} deadline'),
              ],
            ),
            style: const TextStyle(fontSize: 12, color: AppColors.muted),
          ),
          if (task.cancelRefusal case final refusal?)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                refusal == 'busy'
                    ? 'It had already started, so it wasn’t deleted.'
                    : 'Atem wouldn’t delete it ($refusal).',
                style: const TextStyle(fontSize: 12, color: AppColors.amber),
              ),
            ),
          if (reply != null)
            Padding(
              padding: const EdgeInsets.only(top: 8, right: 8),
              child: switch (reply.state) {
                'reading' => const LinearProgressIndicator(minHeight: 2),
                'answered' => SelectableText(
                  reply.text ?? '',
                  key: const ValueKey('task-result'),
                  style: const TextStyle(fontSize: 14, height: 1.5),
                ),
                'none' => const Text(
                  'The agent left no result.',
                  style: TextStyle(fontSize: 13, color: AppColors.muted),
                ),
                _ => Text(
                  reply.text ?? 'Couldn’t read the result.',
                  style: const TextStyle(fontSize: 13, color: AppColors.amber),
                ),
              },
            ),
          Row(
            children: [
              if (running)
                const Expanded(
                  child: Text(
                    'Deleting a running task needs Atem’s rollback.',
                    style: TextStyle(fontSize: 11, color: AppColors.muted),
                  ),
                )
              else
                const Spacer(),
              if (task.hasResult)
                TextButton(
                  onPressed: reply?.state == 'reading'
                      ? null
                      : () => controller.readTaskResult(target, task),
                  child: Text(reply == null ? 'Read result' : 'Read again'),
                ),
              TextButton(
                key: const ValueKey('task-delete'),
                onPressed: task.cancelling
                    ? null
                    : task.notStarted
                    ? () => controller.cancelTask(target, task)
                    : task.isFinished
                    ? () => controller.removeTask(target, task)
                    : null,
                child: Text(task.cancelling ? 'Deleting…' : 'Delete'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class EmptyConversation extends StatelessWidget {
  const EmptyConversation({super.key});
  @override
  Widget build(BuildContext context) => const ColoredBox(
    color: AppColors.surface,
    child: Center(
      child: Padding(
        padding: EdgeInsets.all(30),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.chat_bubble_outline_rounded,
              size: 36,
              color: AppColors.olive,
            ),
            SizedBox(height: 24),
            Text(
              'Your next conversation',
              textAlign: TextAlign.center,
              style: TextStyle(fontFamily: 'PlexSerif', fontSize: 28),
            ),
            SizedBox(height: 12),
            Text(
              'Choose an agent to see messages, tool activity and approvals.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: AppColors.muted,
                fontSize: 13,
                height: 1.7,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _ChatTimeline extends StatefulWidget {
  const _ChatTimeline({required this.children});
  final List<Widget> children;

  @override
  State<_ChatTimeline> createState() => _ChatTimelineState();
}

class _ChatTimelineState extends State<_ChatTimeline> {
  static const center = ValueKey('newer-chat-messages');
  final scroll = ScrollController(keepScrollOffset: false);
  Key? anchor;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
      }
    });
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.children;
    var index = anchor == null
        ? -1
        : rows.indexWhere((row) => row.key == anchor);
    if (index < 0) {
      index = rows.lastIndexWhere((row) => row is MessageView);
      if (index < 0) index = rows.indexWhere((row) => row.key != null);
      anchor = index < 0 ? null : rows[index].key;
    }
    // Keep one message at the scroll origin. Older pages grow upward and
    // new replies grow downward without moving a reader between them.
    final split = index < 0 ? rows.length : index;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: CustomScrollView(
          primary: false,
          controller: scroll,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          anchor: 1,
          center: center,
          semanticChildCount: rows.length,
          physics: const _ChatScrollPhysics(),
          slivers: [
            SliverList(
              delegate: SliverChildListDelegate(
                [
                  ...rows.sublist(0, split).reversed,
                  const SizedBox(height: 18),
                ],
                semanticIndexCallback: (_, i) =>
                    i < split ? split - 1 - i : null,
              ),
            ),
            SliverList(
              key: center,
              delegate: SliverChildListDelegate(
                rows.sublist(split),
                semanticIndexOffset: split,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatScrollPhysics extends ScrollPhysics {
  const _ChatScrollPhysics({super.parent});

  @override
  _ChatScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _ChatScrollPhysics(parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    if (!isScrolling && oldPosition.extentAfter == 0) {
      return newPosition.maxScrollExtent;
    }
    return super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
  }
}

class MessageView extends StatelessWidget {
  const MessageView({
    super.key,
    required this.message,
    required this.provider,
    required this.controller,
  });
  final ChatMessage message;
  final String provider;
  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) {
    final user = message.role == MessageRole.user;
    final body = MarkdownBody(
      data: message.markdown,
      selectable: true,
      imageBuilder: (_, _, alt) => Text(
        alt?.isNotEmpty == true ? '[Image: $alt]' : '[Image]',
        style: const TextStyle(
          color: AppColors.muted,
          fontStyle: FontStyle.italic,
        ),
      ),
      onTapLink: (_, href, _) => _openLink(context, controller, href),
      styleSheet: MarkdownStyleSheet(
        p: const TextStyle(fontSize: 16, height: 1.5, color: AppColors.ink),
        listBullet: const TextStyle(fontSize: 16, color: AppColors.ink),
        code: const TextStyle(
          fontFamily: 'PlexMono',
          fontSize: 13,
          height: 1.5,
        ),
        codeblockDecoration: BoxDecoration(
          color: AppColors.sage,
          borderRadius: BorderRadius.circular(10),
        ),
        h1: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
        h2: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
        h3: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        a: const TextStyle(
          color: AppColors.deep,
          decoration: TextDecoration.underline,
        ),
      ),
    );
    if (user) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: LayoutBuilder(
          builder: (context, constraints) => Align(
            alignment: Alignment.centerRight,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.8),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: const BoxDecoration(
                  color: AppColors.sage,
                  borderRadius: BorderRadius.only(
                    topLeft: Radius.circular(18),
                    topRight: Radius.circular(18),
                    bottomLeft: Radius.circular(18),
                    bottomRight: Radius.circular(6),
                  ),
                ),
                child: body,
              ),
            ),
          ),
        ),
      );
    }
    final assistant = message.role == MessageRole.assistant;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: LayoutBuilder(
        builder: (context, constraints) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                assistant
                    ? ProviderSymbol(provider: provider, size: 28)
                    : const SizedBox(width: 28),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (constraints.maxWidth - 36) * 0.88,
                  ),
                  child: Material(
                    color: assistant ? Colors.white : AppColors.paper,
                    shape: const RoundedRectangleBorder(
                      side: BorderSide(color: AppColors.line),
                      borderRadius: BorderRadius.only(
                        topLeft: Radius.circular(18),
                        topRight: Radius.circular(18),
                        bottomLeft: Radius.circular(6),
                        bottomRight: Radius.circular(18),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (!assistant)
                            const Padding(
                              padding: EdgeInsets.only(bottom: 4),
                              child: Text(
                                'Activity',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: AppColors.muted,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          body,
                          for (final tool in message.tools)
                            ExpansionTile(
                              tilePadding: EdgeInsets.zero,
                              dense: true,
                              title: Text(
                                tool.title,
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: AppColors.muted,
                                ),
                              ),
                              children: [
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: SelectableText(
                                    tool.detail,
                                    style: const TextStyle(
                                      fontFamily: 'PlexMono',
                                      fontSize: 12,
                                      height: 1.5,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (assistant)
              Padding(
                padding: const EdgeInsets.only(left: 36),
                child: IconButton(
                  tooltip: 'Copy reply',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 32,
                    height: 28,
                  ),
                  color: AppColors.muted,
                  icon: const Icon(Icons.copy_outlined, size: 15),
                  onPressed: () =>
                      Clipboard.setData(ClipboardData(text: message.markdown)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _AgentTyping extends StatelessWidget {
  const _AgentTyping({super.key, required this.provider});
  final String provider;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        ProviderSymbol(provider: provider, size: 28),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: AppColors.line),
            borderRadius: BorderRadius.circular(18),
          ),
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 1.5),
              ),
              SizedBox(width: 8),
              Text(
                'Working…',
                style: TextStyle(fontSize: 14, color: AppColors.muted),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

Future<void> _openLink(
  BuildContext context,
  WorkspaceController controller,
  String? href,
) async {
  final uri = Uri.tryParse(href ?? '');
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return;
  }
  final open = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Open in browser?'),
      content: SelectableText(uri.toString()),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Open link'),
        ),
      ],
    ),
  );
  if (open == true) await controller.openExternal(uri);
}

class ApprovalCard extends StatelessWidget {
  const ApprovalCard({
    super.key,
    required this.controller,
    required this.request,
  });
  final WorkspaceController controller;
  final ApprovalRequest request;
  @override
  Widget build(BuildContext context) {
    final pending = request.isPending(controller.now());
    final enabled =
        pending && request.canAnswer && controller.canReview(request.target);
    final card = QuietCard(
      color: pending ? const Color(0xFFFBF8EF) : AppColors.sage,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                pending
                    ? Icons.verified_user_outlined
                    : Icons.check_circle_outline,
                size: 18,
                color: pending ? AppColors.amber : AppColors.olive,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  pending
                      ? request.receipt?.label ?? 'Needs your approval'
                      : request.state == ApprovalState.autoAllowed
                      ? 'Allowed by a session rule'
                      : request.closeReason ??
                            (request.state == ApprovalState.pending
                                ? 'Expired'
                                : 'Already answered'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            request.summary,
            style: const TextStyle(fontSize: 12, height: 1.6),
          ),
          if (request.command.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: CodeLabel(request.command),
            ),
          if (pending)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: enabled
                      ? () => controller.answer(request, 'allowOnce')
                      : null,
                  child: const Text('Allow once'),
                ),
                if (request.rules.isNotEmpty)
                  OutlinedButton(
                    onPressed: enabled ? () => _always(context) : null,
                    child: const Text('Always allow'),
                  ),
                TextButton(
                  onPressed: enabled ? () => _deny(context) : null,
                  child: const Text('Deny'),
                ),
              ],
            ),
        ],
      ),
    );
    if (!pending) return card;
    return GestureDetector(
      key: ValueKey(request.reviewId),
      excludeFromSemantics: true,
      onTap: () => unawaited(controller.markApprovalSeen(request)),
      child: card,
    );
  }

  Future<void> _always(BuildContext context) async {
    unawaited(controller.markApprovalSeen(request));
    final rule = await showDialog<ApprovalRule>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Always allow this rule?'),
        content: RevealNewContent(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Choose the exact rule offered by this agent.'),
                for (final rule in request.rules)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      rule.label,
                      style: const TextStyle(
                        fontFamily: 'PlexMono',
                        fontSize: 12,
                      ),
                    ),
                    subtitle: Text('Scope: ${rule.scope}'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.pop(context, rule),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    if (rule != null) {
      await controller.answer(request, 'allowAlways', rule: rule);
    }
  }

  Future<void> _deny(BuildContext context) async {
    unawaited(controller.markApprovalSeen(request));
    final message = TextEditingController();
    final deny = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Deny this request?'),
        content: TextField(
          controller: message,
          minLines: 2,
          maxLines: 4,
          maxLength: 512,
          decoration: const InputDecoration(
            labelText: 'Message to the agent (optional)',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Deny'),
          ),
        ],
      ),
    );
    final text = message.text;
    message.dispose();
    if (deny == true) {
      await controller.answer(
        request,
        'deny',
        message: text.isEmpty ? null : text,
      );
    }
  }
}

Future<void> showConversationSwitcher(
  BuildContext context,
  WorkspaceController controller,
) async {
  final box = context.findRenderObject() as RenderBox?;
  final anchor = box?.localToGlobal(Offset.zero) ?? Offset.zero;
  await showDialog<void>(
    context: context,
    anchorPoint: anchor,
    builder: (context) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 520),
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(22, 22, 22, 14),
                child: Text(
                  'Switch conversation',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w500),
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: RevealNewContent(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final chat in controller.recentChats)
                        ListTile(
                          leading: ProviderSymbol(provider: chat.provider),
                          title: Text(
                            chat.name,
                            style: const TextStyle(fontSize: 13),
                          ),
                          subtitle: Text(
                            [
                              if (chat.provider.isNotEmpty) chat.provider,
                              controller.host(chat.target.host)?.displayName ??
                                  chat.target.host,
                            ].join(' · '),
                            style: const TextStyle(fontSize: 10),
                          ),
                          trailing: chat.target == controller.selected
                              ? const Icon(Icons.check, size: 18)
                              : null,
                          onTap: () {
                            Navigator.pop(context);
                            if (chat.agent != null) {
                              controller.selectConversation(chat.target);
                            } else {
                              controller.reopenChat(chat.target);
                            }
                          },
                        ),
                    ],
                  ),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.dns_outlined),
                title: const Text('Show all agents'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.pop(context);
                  controller.selectTab(WorkspaceTab.agents);
                },
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Future<void> showAgentDetails(
  BuildContext context,
  WorkspaceController controller,
  AgentSummary agent,
) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (sheetContext) => ListenableBuilder(
    listenable: controller,
    builder: (_, _) => RevealNewContent(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 6, 22, 26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              agent.chatAvailable ? 'Conversation' : 'Agent access',
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w500),
            ),
            const SizedBox(height: 20),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: ProviderSymbol(provider: agent.provider),
              title: Text(agent.name),
              subtitle: Text(
                controller.host(agent.target.host)?.displayName ??
                    agent.target.host,
              ),
              trailing: const Icon(Icons.swap_horiz),
              onTap: () {
                Navigator.pop(sheetContext);
                showConversationSwitcher(context, controller);
              },
              onLongPress: () {
                Navigator.pop(sheetContext);
                showConversationSwitcher(context, controller);
              },
            ),
            const Text(
              'Touch and hold to switch conversations',
              style: TextStyle(fontSize: 10, color: AppColors.muted),
            ),
            if (!agent.chatAvailable)
              for (final request in controller.pendingApprovals.where(
                (row) => row.target == agent.target,
              ))
                ApprovalCard(request: request, controller: controller),
            const SectionLabel('Approval rules'),
            for (final item
                in controller.snapshot?.rules.where(
                      (item) => item.target == agent.target,
                    ) ??
                    <SessionRule>[])
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  item.rule.label,
                  style: const TextStyle(fontFamily: 'PlexMono', fontSize: 11),
                ),
                subtitle: Text('Scope: ${item.rule.scope}'),
                trailing: TextButton(
                  onPressed:
                      item.canRevoke && controller.canReview(agent.target)
                      ? () => controller.revokeRule(item)
                      : null,
                  child: const Text('Revoke'),
                ),
              ),
            if (!(controller.snapshot?.rules.any(
                  (item) => item.target == agent.target,
                ) ??
                false))
              const Text(
                'No always-allow rules are active.',
                style: TextStyle(fontSize: 12, color: AppColors.muted),
              ),
            const SizedBox(height: 14),
            if (controller.conversation(agent.target)?.requestControlAttachment
                case final attachment?)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.pan_tool_outlined, size: 20),
                title: const Text('Request control'),
                onTap:
                    controller.selected == agent.target &&
                        controller.canReview(agent.target)
                    ? () async {
                        final granted = await controller.requestControl(
                          agent.target,
                          attachment,
                        );
                        if (granted == false &&
                            sheetContext.mounted &&
                            ModalRoute.of(sheetContext)?.isCurrent == true &&
                            controller.selected == agent.target &&
                            controller.host(agent.target.host)?.attachment ==
                                attachment) {
                          await showDialog<void>(
                            context: sheetContext,
                            builder: (context) => AlertDialog(
                              title: const Text('Control unavailable'),
                              content: const Text(
                                'The phone could not confirm control. If another device holds it, release control there and try again.',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(context),
                                  child: const Text('OK'),
                                ),
                              ],
                            ),
                          );
                        }
                      }
                    : null,
              ),
            if (controller.conversation(agent.target)?.controlLease
                case final lease?) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.pan_tool_outlined, size: 20),
                title: const Text('Release control'),
                subtitle: const Text(
                  'Let another device control this agent while you keep reading.',
                ),
                onTap:
                    controller.selected == agent.target &&
                        controller.canOperate(agent.target)
                    ? () => controller.releaseControl(agent.target, lease)
                    : null,
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.stop_circle_outlined, size: 20),
                title: const Text('Stop agent'),
                onTap:
                    controller.selected == agent.target &&
                        controller.canOperate(agent.target)
                    ? () => _confirmStop(sheetContext, controller, agent, lease)
                    : null,
              ),
            ],
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.history, size: 20),
              title: const Text(
                'Activity & request status',
                style: TextStyle(fontSize: 13),
              ),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () {
                Navigator.pop(sheetContext);
                _activity(context, controller, agent);
              },
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text(
                'Connection details',
                style: TextStyle(fontSize: 12),
              ),
              children: [
                SelectableText(
                  '${agent.target.host}\nSession: ${agent.target.session}\nProcess: ${agent.target.processGeneration}',
                  style: const TextStyle(fontFamily: 'PlexMono', fontSize: 10),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  ),
);

Future<void> _confirmStop(
  BuildContext sheet,
  WorkspaceController controller,
  AgentSummary agent,
  String lease,
) async {
  final scope = controller.snapshot?.context;
  if (scope == null) return;
  final host =
      controller.host(agent.target.host)?.displayName ?? agent.target.host;
  final confirmed = await showDialog<bool>(
    context: sheet,
    builder: (context) => AlertDialog(
      title: Text('Stop ${agent.name}?'),
      content: Text(
        'This ends the running agent process on $host and any work it is doing.',
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Stop agent'),
        ),
      ],
    ),
  );
  if (confirmed != true ||
      !sheet.mounted ||
      ModalRoute.of(sheet)?.isCurrent != true) {
    return;
  }
  final answer = await controller.stopAgent(scope, agent.target, lease);
  if (!sheet.mounted ||
      controller.snapshot?.context != scope ||
      ModalRoute.of(sheet)?.isCurrent != true) {
    return;
  }
  // Shown from the root overlay, so it stays as the sheet closes.
  showNote(sheet, switch (answer?.status) {
    null => controller.error ?? 'Control changed. Review the agent again.',
    'completed' => 'Agent stopped',
    final status when wentThrough(status) => 'Stopping the agent…',
    _ => 'Couldn’t stop the agent: ${_reason(answer!)}',
  }, problem: answer == null || !wentThrough(answer.status));
  Navigator.pop(sheet);
}

/// A request the host took, or is still taking.
bool wentThrough(String status) =>
    const {'pending', 'accepted', 'executing', 'completed'}.contains(status);

String _reason(CommandResult result) =>
    result.detail ??
    ChatRequestStatus(result.requestId, result.status, null).label;

Future<void> _activity(
  BuildContext context,
  WorkspaceController controller,
  AgentSummary agent,
) async {
  final request = TextEditingController();
  CommandResult? result;
  final contextID = controller.snapshot?.context;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final current = controller.agent(agent.target);
          if (current == null || controller.snapshot?.context != contextID) {
            return const Padding(
              padding: EdgeInsets.all(22),
              child: Text('Reconnect to view this activity.'),
            );
          }
          final conversation = controller.conversation(current.target);
          return RevealNewContent(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                22,
                6,
                22,
                24 + MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Activity & request status',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 18),
                  AgentStatus(agent: current),
                  const SizedBox(height: 20),
                  for (final message
                      in conversation?.messages ?? <ChatMessage>[])
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        message.markdown,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, height: 1.6),
                      ),
                    ),
                  if (conversation?.requests.isNotEmpty == true) ...[
                    const SectionLabel('Recent requests'),
                    for (final item in conversation!.requests)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(switch (item.kind) {
                          'interrupt' => 'Interrupt · ${item.label}',
                          'stop' => 'Stop agent · ${item.label}',
                          'model' => 'Switch model · ${item.label}',
                          _ => item.label,
                        }),
                        subtitle: Text(
                          item.id,
                          style: const TextStyle(
                            fontFamily: 'PlexMono',
                            fontSize: 10,
                          ),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: controller.busy
                            ? null
                            : () async {
                                final value = await controller.lookup(
                                  current.target,
                                  item.id,
                                );
                                if (context.mounted &&
                                    controller.snapshot?.context == contextID) {
                                  setState(() => result = value);
                                }
                              },
                      ),
                  ],
                  const SectionLabel('Receipt lookup'),
                  const Text(
                    'Check the outcome of an existing request. A lookup never sends it again.',
                    style: TextStyle(
                      color: AppColors.muted,
                      fontSize: 12,
                      height: 1.7,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: request,
                    decoration: const InputDecoration(labelText: 'Request ID'),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton(
                    onPressed: controller.busy
                        ? null
                        : () async {
                            if (request.text.trim().isEmpty) return;
                            final value = await controller.lookup(
                              agent.target,
                              request.text,
                            );
                            if (context.mounted &&
                                controller.snapshot?.context == contextID) {
                              setState(() => result = value);
                            }
                          },
                    child: const Text('Check receipt'),
                  ),
                  if (result != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        '${result!.status}\n${result!.detail ?? ''}',
                        style: const TextStyle(fontSize: 12, height: 1.7),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
  request.dispose();
}
