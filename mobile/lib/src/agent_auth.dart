import 'package:flutter/material.dart';

import 'account_connection.dart';
import 'account_group.dart';
import 'controller.dart';
import 'models.dart';
import 'theme.dart';
import 'reveal.dart';
import 'scoped_item.dart';

String providerName(String provider) {
  final name = provider.toLowerCase();
  if (name.contains('claude')) return 'Claude';
  if (name.contains('codex')) return 'Codex';
  return provider;
}

/// Whose key Atem Credentials serves the agent: OpenAI's for Codex, otherwise
/// Anthropic's.
String keyName(String? provider) =>
    providerName(provider ?? '') == 'Codex' ? 'OpenAI' : 'Anthropic';

String authModeLabel(String mode, String provider) => switch (mode) {
  'oauth' => '${providerName(provider)} sign-in',
  'env' => 'API key',
  'credentials' => 'Atem Credentials',
  _ => 'Host setup',
};

String authModeLine(String mode, String provider) => switch (mode) {
  'oauth' =>
    'Your ${providerName(provider) == 'Codex' ? 'ChatGPT' : providerName(provider)} account, signed in on the host',
  'env' => 'The API key set for this profile on the host',
  'credentials' =>
    "Your account's ${keyName(provider)} key from Atem Credentials, never given to the agent",
  _ => '${providerName(provider)} as already set up on the host',
};

/// Where a launch with Atem Credentials gets its key: "Uses ANTHROPIC_API_KEY
/// from truck-genie." The first scope that has one, in the host's own order:
/// the workspace's repo, the group, the host, then Global. [groups] are
/// those the host is in, and [group] is the one picked, if any.
String launchKeyLine(
  String provider,
  LaunchWorkspace workspace,
  String hostName,
  String? group,
  List<AccountGroup> groups,
  List<ScopedItem> credentials,
) {
  final name = workspace.repo;
  final repo = name == null ? null : AccountGroup.keyOf(name);
  final holding = groups.where((row) => row.repos.contains(repo));
  final own = group ?? holding.singleOrNull?.id;
  final scopes = [
    if (repo != null && holding.isNotEmpty) ConnectionPlace.repo(repo),
    if (own != null) ConnectionPlace.group(own),
    ConnectionPlace.host(workspace.host),
    ConnectionPlace.global,
  ];
  final names = keyName(provider) == 'OpenAI'
      ? const {'OPENAI_API_KEY', 'OPENAI_BASE_URL'}
      : const {
          'ANTHROPIC_API_KEY',
          'ANTHROPIC_AUTH_TOKEN',
          'ANTHROPIC_BASE_URL',
        };
  for (final scope in scopes) {
    final found = [
      for (final item in credentials)
        if (item.scope == scope && names.contains(item.name.toUpperCase()))
          item.name,
    ];
    if (found.isEmpty) continue;
    final keys = found.where((name) => !name.toUpperCase().endsWith('_URL'));
    // The host refuses a scope with only an address, or with two keys.
    if (keys.length != 1) break;
    final from = scope == ConnectionPlace.global
        ? 'Global'
        : ConnectionRules.placeName(scope, groups, {workspace.host: hostName});
    return 'Uses ${keys.single} from $from. The agent never sees the key.';
  }
  return launchRefusalMessage(
    'no_key',
    mode: 'credentials',
    provider: provider,
  );
}

const _modelFamilies = {'opus', 'sonnet', 'haiku', 'fable'};

/// A model as people read it: `claude-opus-5-5` is "Opus 5.5", the alias
/// `opus` "Opus (latest)", and a `[1m]` suffix adds "1M context". Any other
/// name is shown as given.
String modelLabel(String name) {
  var base = name;
  var extra = '';
  if (name.endsWith('[1m]')) {
    base = name.substring(0, name.length - 4);
    extra = ' · 1M context';
  }
  String family(String f) => '${f[0].toUpperCase()}${f.substring(1)}';
  String version(String major, String? minor) =>
      minor == null ? major : '$major.$minor';
  if (_modelFamilies.contains(base)) return '${family(base)} (latest)$extra';
  final current = RegExp(r'^claude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:-\d{8})?$')
      .firstMatch(base);
  if (current != null && _modelFamilies.contains(current[1])) {
    return '${family(current[1]!)} ${version(current[2]!, current[3])}$extra';
  }
  final older = RegExp(r'^claude-(\d+)(?:-(\d{1,2}))?-([a-z]+)(?:-\d{8})?$')
      .firstMatch(base);
  if (older != null && _modelFamilies.contains(older[3])) {
    return '${family(older[3]!)} ${version(older[1]!, older[2])}$extra';
  }
  return name;
}

String launchRefusalMessage(
  String refusal, {
  String? mode,
  String? provider,
}) => switch (refusal) {
  'no_key' when mode == 'credentials' =>
    'Atem Credentials has no usable ${keyName(provider)} key for this workspace. Add one in Credentials, or choose another sign-in.',
  'no_key' when mode == 'none' => 'This agent needs a credential that isn’t there for this folder. Add it in Credentials, then launch again.',
  'no_key' when keyName(provider) == 'OpenAI' => "This host has no OpenAI key set. Add one to the profile's env file, or use ChatGPT sign-in.",
  'no_key' => "This host has no Claude key set. Add one to the profile's env file, or use Claude sign-in.",
  'cred_locked' =>
    'Credentials are locked on this host. Unlock the host, then launch again.',
  'cred_no_grant' when mode == 'none' => 'This host doesn’t have a credential this agent needs yet. Open Credentials to see if a change still has to finish, then launch again.',
  'cred_no_grant' =>
    "This host doesn't have the account's ${keyName(provider)} key yet. Open Credentials to see if a change still has to finish, then launch again.",
  'cred_integrity' => "The account's credentials failed a security check, so no key was used. Review Credentials before launching again.",
  'cred_unavailable' =>
    "The account's credentials couldn't be read just now. Try again shortly.",
  'settings_key' when keyName(provider) == 'OpenAI' => "This host's Codex setup routes it elsewhere: an admin config in /etc/codex sets a provider or base URL, or the .env in CODEX_HOME sets a proxy. Choose Host setup, or remove that setting.",
  'settings_key' => "This host's Claude settings choose a key or another platform. Choose Host setup, or remove that setting.",
  'settings_args' => "This host's CLAUDE_CLI_ARGS passes --settings, which Atem reserves for chat and approvals. Remove --settings there, then launch again.",
  'codex_args' => "This host's CODEX_CLI_ARGS passes an option that would take Codex past Atem Credentials, such as -c, --profile or a subcommand. Remove it there, or choose another sign-in.",
  'sign_in_failed' => "Sign-in didn't finish. Try again.",
  'sign_in_expired' => 'Sign-in timed out. Launch again for a new link.',
  'sign_in_link_rejected' => "The host's sign-in link pointed to an unexpected site, so it wasn't shown.",
  'sign_in_canceled' => 'Sign-in stopped: it was canceled, or this phone disconnected while it waited.',
  _ => 'The host refused this launch.',
};

/// How the launch signed in and the model it used, or null with nothing to say.
String? launchReportSummary(LaunchReport report, String? provider) {
  final auth = switch (report.check) {
    'signed_in' when provider != null =>
      'Signed in with ${providerName(provider)}',
    'signed_in' => 'Signed in',
    'key' when report.mode == 'credentials' =>
      'Using your key from Atem Credentials',
    'key' => "Using the host's API key",
    'not_checked' when report.mode == 'oauth' => 'Sign-in not checked',
    _ => null,
  };
  final parts = [
    ?auth,
    if (report.model case final model?) 'Model: ${modelLabel(model)}',
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

const _quiet = TextStyle(fontSize: 12, height: 1.6, color: AppColors.muted);
const _attention = Color(0xFFFBF8EF);

/// Sign-in mode and model for a selected launch profile. A choice appears
/// only when the profile offers more than one.
/// New agent's Group: one of the host's, or the one its folder is in. A host
/// in no group shows nothing.
class LaunchGroup extends StatelessWidget {
  const LaunchGroup({
    super.key,
    required this.groups,
    required this.selected,
    required this.enabled,
    required this.onSelected,
  });
  final Future<List<AccountGroup>?> groups;
  final String? selected;
  final bool enabled;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: groups,
    builder: (context, read) {
      final groups = read.data ?? const [];
      if (groups.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionLabel('Group'),
          Wrap(
            key: const ValueKey('launch-group'),
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (id, name) in [
                (null, 'By folder'),
                for (final group in groups) (group.id, group.name),
              ])
                ChoiceChip(
                  label: Text(name),
                  selected: id == selected,
                  onSelected: enabled ? (_) => onSelected(id) : null,
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              selected == null
                  ? 'Atem uses the group that holds the folder’s repo, if there is one.'
                  : 'Uses this group’s credentials, memory and vaults, and the repo’s own.',
              style: _quiet,
            ),
          ),
        ],
      );
    },
  );
}

class LaunchOptions extends StatelessWidget {
  const LaunchOptions({
    super.key,
    required this.profile,
    required this.auth,
    required this.model,
    this.keyLine,
    required this.enabled,
    required this.onAuth,
    required this.onModel,
  });
  final LaunchProfile profile;
  final String? auth;
  final String? model;

  /// Where Atem Credentials' key comes from, once that is known.
  final String? keyLine;
  final bool enabled;
  final ValueChanged<String> onAuth;
  final ValueChanged<String?> onModel;

  String _line(String mode) =>
      (mode == 'credentials' ? keyLine : null) ??
      authModeLine(mode, profile.provider);

  @override
  Widget build(BuildContext context) {
    final modes = profile.auth;
    final models = profile.modelChoices;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (modes.length > 1) ...[
          const SectionLabel('Sign in'),
          Column(
            key: const ValueKey('launch-auth'),
            children: [
              for (final mode in modes)
                ListTile(
                  key: ValueKey('launch-auth-$mode'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(authModeLabel(mode, profile.provider)),
                  subtitle: Text(_line(mode)),
                  trailing: Icon(
                    mode == (auth ?? modes.first)
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                    color: AppColors.olive,
                  ),
                  onTap: enabled ? () => onAuth(mode) : null,
                ),
            ],
          ),
        ] else if (modes.length == 1)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(_line(modes.single), style: _quiet),
          ),
        if (models.length > 1) ...[
          const SectionLabel('Model'),
          Wrap(
            key: const ValueKey('launch-model'),
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final name in models)
                ChoiceChip(
                  label: Text(modelLabel(name)),
                  selected: name == model,
                  onSelected: enabled
                      ? (chosen) => onModel(chosen ? name : null)
                      : null,
                ),
            ],
          ),
          if (model case final name? when modelLabel(name) != name)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(name, style: _quiet),
            ),
        ] else if (models.length == 1)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Model: ${modelLabel(models.single)}', style: _quiet),
          ),
      ],
    );
  }
}

/// The host's provider sign-in for a launch that is waiting on it.
class SignInCard extends StatefulWidget {
  const SignInCard({
    super.key,
    required this.signIn,
    required this.hostName,
    required this.enabled,
    required this.onStart,
    required this.onOpen,
    required this.onCode,
    required this.onCancel,
  });
  final LaunchSignIn signIn;
  final String hostName;
  final bool enabled;
  final ValueChanged<String> onStart;
  final VoidCallback onOpen;
  final ValueChanged<String> onCode;
  final VoidCallback onCancel;

  @override
  State<SignInCard> createState() => _SignInCardState();
}

class _SignInCardState extends State<SignInCard> {
  final _code = TextEditingController();

  @override
  void didUpdateWidget(SignInCard old) {
    super.didUpdateWidget(old);
    if (old.signIn.state == 'open' && widget.signIn.state != 'open') {
      _code.clear();
    }
  }

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  void _submit() {
    final code = _code.text.trim();
    if (code.isNotEmpty && widget.enabled) widget.onCode(code);
  }

  Widget _progress(String label) => Row(
    children: [
      const SizedBox.square(
        dimension: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
      const SizedBox(width: 10),
      Expanded(child: Text(label, style: const TextStyle(fontSize: 13))),
    ],
  );

  Widget _option(String title, String subtitle, String kind) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: SizedBox(
      width: double.infinity,
      child: FilledButton(
        onPressed: widget.enabled ? () => widget.onStart(kind) : null,
        style: FilledButton.styleFrom(
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              title,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 2),
            Text(subtitle, style: const TextStyle(fontSize: 12)),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final signIn = widget.signIn;
    final enabled = widget.enabled;
    final sso = signIn.state == 'choose' && signIn.kinds.contains('sso');
    return QuietCard(
      color: _attention,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Sign in to ${providerName(signIn.provider)} on ${widget.hostName}',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 14),
          // Each step fades into the next; the one leaving takes no taps.
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            layoutBuilder: (current, previous) => Stack(
              alignment: Alignment.topLeft,
              children: [...previous, ?current],
            ),
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: animation,
              child: IgnorePointer(
                ignoring: child.key != ValueKey(signIn.state),
                child: child,
              ),
            ),
            child: Column(
              key: ValueKey(signIn.state),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ...switch (signIn.state) {
                  'choose' => [
                    if (signIn.kinds.contains('claudeai'))
                      _option(
                        'Claude subscription',
                        'Individual, Team or Enterprise',
                        'claudeai',
                      ),
                    if (signIn.kinds.contains('console'))
                      _option(
                        'Anthropic Console',
                        'API usage billing',
                        'console',
                      ),
                  ],
                  'opening' => [_progress('Getting the sign-in link…')],
                  'open' => [
                    Text(
                      'Opens ${signIn.domain}',
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w600,
                        color: AppColors.deep,
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        icon: const Icon(Icons.open_in_new, size: 18),
                        label: const Text('Open sign-in page'),
                        onPressed: enabled ? widget.onOpen : null,
                      ),
                    ),
                    const SizedBox(height: 16),
                    if (signIn.code == 'required') ...[
                      TextField(
                        key: const ValueKey('sign-in-code'),
                        controller: _code,
                        autocorrect: false,
                        enableSuggestions: false,
                        // A typed code must arrive as typed: no -- to dash.
                        smartDashesType: SmartDashesType.disabled,
                        smartQuotesType: SmartQuotesType.disabled,
                        textCapitalization: TextCapitalization.none,
                        maxLength: 4096,
                        decoration: const InputDecoration(
                          labelText: 'Paste the code from the page',
                          counterText: '',
                        ),
                        onSubmitted: (_) => _submit(),
                      ),
                      const SizedBox(height: 10),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _code,
                        builder: (context, value, _) => SizedBox(
                          width: double.infinity,
                          child: FilledButton(
                            onPressed: enabled && value.text.trim().isNotEmpty
                                ? _submit
                                : null,
                            child: const Text('Continue'),
                          ),
                        ),
                      ),
                    ] else ...[
                      SelectableText(
                        signIn.userCode ?? '',
                        style: const TextStyle(
                          fontFamily: 'PlexMono',
                          fontSize: 28,
                          letterSpacing: 2,
                        ),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'Confirm this code on the page',
                        style: _quiet,
                      ),
                    ],
                  ],
                  _ => [_progress('Checking sign-in…')],
                },
              ],
            ),
          ),
          const SizedBox(height: 6),
          OverflowBar(
            alignment: sso
                ? MainAxisAlignment.spaceBetween
                : MainAxisAlignment.end,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              if (sso)
                TextButton(
                  onPressed: enabled ? () => widget.onStart('sso') : null,
                  child: const Text('Use SSO'),
                ),
              TextButton(
                onPressed: enabled ? widget.onCancel : null,
                child: const Text('Cancel'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The session's current model; opens the switcher when it offers others.
class ModelChip extends StatelessWidget {
  const ModelChip({
    super.key,
    required this.controller,
    required this.agent,
    required this.onPressed,
  });
  final WorkspaceController controller;
  final AgentSummary agent;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: agent.activity == AgentActivity.working ? 'Busy' : 'Change model',
    child: ActionChip(
      key: const ValueKey('model-chip'),
      label: Text(
        agent.model == null ? 'Model' : modelLabel(agent.model!),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      labelStyle: const TextStyle(fontSize: 12),
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      side: const BorderSide(color: AppColors.line),
      onPressed: controller.canSetModel(agent.target) ? onPressed : null,
    ),
  );
}

Future<String?> showModelPicker(BuildContext context, AgentSummary agent) =>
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
                'Model',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 8),
              for (final name in agent.models)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(modelLabel(name)),
                  subtitle: modelLabel(name) == name ? null : Text(name),
                  trailing: name == agent.model
                      ? const Icon(Icons.check, color: AppColors.olive)
                      : null,
                  onTap: () => Navigator.pop(context, name),
                ),
            ],
          ),
        ),
      ),
    );

class SignInNeededBanner extends StatelessWidget {
  const SignInNeededBanner({super.key, required this.provider});
  final String provider;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    margin: const EdgeInsets.only(bottom: 8),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: _attention,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: AppColors.line),
    ),
    child: Row(
      children: [
        const Icon(Icons.key_off_outlined, size: 16, color: AppColors.amber),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            "${providerName(provider)} isn't signed in on this host.",
            style: const TextStyle(fontSize: 12, height: 1.4),
          ),
        ),
      ],
    ),
  );
}
