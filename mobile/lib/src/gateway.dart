import 'dart:convert';

import 'package:flutter/services.dart';

import 'account_connection.dart';
import 'account_project.dart';
import 'agent_request.dart';
import 'host_lock.dart';
import 'message_status.dart';
import 'models.dart';
import 'scoped_item.dart';
import 'session_access.dart';

class GatewayFailure implements Exception {
  const GatewayFailure(this.code, this.message);

  /// The code of a save whose `revision` isn't the newest: what it was based
  /// on changed meanwhile, and nothing was written.
  static const stale = 'stale';

  /// The code of a read of the connections on a phone that hasn't been
  /// allowed to use Agora.Build's Portal yet.
  static const needsConsent = 'needs_consent';
  final String code;
  final String message;
  @override
  String toString() => message;
}

class ControllerReference {
  const ControllerReference(
    this.session,
    this.epoch,
    this.label, [
    this.requestId,
  ]);
  final String session;
  final int epoch;
  final String label;
  final String? requestId;
  Map<String, Object?> toJson() => {
    'controllerSession': session,
    'leaseEpoch': epoch,
    if (requestId != null) 'requestId': requestId,
  };
}

class CommandResult {
  const CommandResult({
    required this.requestId,
    required this.status,
    this.detail,
    this.controller,
  });
  final String requestId;
  final String status;
  final String? detail;
  final ControllerReference? controller;

  factory CommandResult.fromJson(Map<String, Object?> json) {
    final holder = json['controller'];
    return CommandResult(
      requestId: json['requestId'] as String,
      status: json['status'] as String,
      detail: json['detail'] as String?,
      controller: holder is Map
          ? ControllerReference(
              holder['controllerSession'] as String,
              holder['leaseEpoch'] as int,
              holder['label'] as String,
              json['requestId'] as String,
            )
          : null,
    );
  }
}

class DeviceVerifierCheck {
  const DeviceVerifierCheck(
    this.id,
    this.member,
    this.slot,
    this.process,
    this.version,
  );
  final String id, member, slot, process;
  final int version;
}

class StationServerReview {
  const StationServerReview(
    this.id,
    this.station,
    this.revision,
    this.servers,
    this.previous,
    this.accepted, {
    this.otherStations = const [],
  });
  final String id, station;
  final int revision;
  final List<String> servers;
  final List<String>? previous;
  final bool accepted;
  final List<String> otherStations;
}

class ProcessMember {
  const ProcessMember(this.id, this.status);
  final String id, status;
}

class MemberProcessReview {
  const MemberProcessReview(
    this.id,
    this.member,
    this.station,
    this.revision,
    this.previous,
    this.localProcess,
    this.incidents,
  );
  final String id, member, station;
  final int revision;
  final List<String> previous, incidents;
  final String? localProcess;
}

typedef MemberProcessReport = ({String slot, String process, bool answered});
typedef HostSender = ({
  String host,
  bool revoked,
  bool removed,
  String? keyId,
  List<String> projects,
  bool hasMessagingPeer,
  String genesis,
  String head,
});

enum HostMessagingSetting { enabled, paused, disabled, advertised, unavailable }

enum SavedHostAction {
  revoke,
  revokeAndInterrupt,
  readmit,
  confirmKey,
  rotateKey,
  rotateAndRetire,
}

typedef SavedHostChange = ({
  String entryHash,
  String host,
  SavedHostAction action,
  String? keyId,
});
typedef HostSendingAccess = ({
  String genesis,
  String head,
  List<HostSender> rows,
  SavedHostChange? pending,
});

enum ProjectChangeKind { create, restrict, remove }

typedef MessagingProject = ({
  String name,
  List<String> hosts,
  List<String> ops,
});
typedef ProjectChange = ({
  ProjectChangeKind kind,
  MessagingProject project,
  String head,
});
typedef MessagingProjects = ({
  String genesis,
  String head,
  String station,
  List<String> hosts,
  List<MessagingProject> projects,
  ProjectChange? pending,
});

int _hostSendingOperation = 0;
int nextHostSendingOperation() => ++_hostSendingOperation;

class HostVerifierReport {
  const HostVerifierReport(this.host, this.version, this.actions);
  final String host;
  final int? version;
  final List<String> actions;
}

abstract class AstationGateway {
  Stream<WorkspaceSnapshot> get changes;
  Future<WorkspaceSnapshot> readState();

  /// A development launch's `OpenTarget` name, answered once; release builds
  /// and later calls answer null.
  Future<String?> takeOpenTarget();
  Future<void> signIn({bool chooseAccount = false});
  Future<void> signOut();
  Future<void> selectEnvironment(ServerEnvironment environment);
  Future<void> selectStation(String context, String station);
  Future<void> refresh();
  Future<void> setForeground(bool foreground);
  Future<String> reviewStationOwnership(String context, String account);
  Future<StationOwnership?> stationOwnership(String context, String account);
  Future<StationOwnership> changeStationOwnership(
    String context,
    String account,
    StationOwnershipAction action,
    String revision,
    String? reference,
  );
  Future<void> enrollDevice();

  /// Once the verified list removed this phone, forgets its enrollment and
  /// device identity so setup starts over as a new device.
  Future<void> forgetRemovedDevice(String context, String account);

  /// Names this phone for Station and new device-list entries; an empty
  /// [name] restores the phone's own.
  Future<void> renameDevice(String context, String name);
  Future<void> pairHost(String context);

  /// Sends [text] as a task to [target] through [route]; answers its ID.
  Future<String> sendTask(
    String context,
    AgentTarget target,
    String text, {
    required Duration deadline,
    required TaskRoute route,
  });
  Future<void> cancelTask(String context, AgentTarget target, String taskId);
  Future<void> stopTask(String context, AgentTarget target, String taskId);
  Future<void> removeTask(String context, AgentTarget target, String taskId);
  Future<void> readTaskResult(
    String context,
    AgentTarget target,
    String taskId,
  );
  Future<HostSendingAccess> hostSenders(String context, String account);
  Future<bool> resumeHostChange(
    String context,
    String account,
    String genesis,
    String entryHash,
    int id,
  );
  Future<HostMessagingSetting> checkHostMessaging(
    String context,
    String account,
    HostSender row,
    int id,
  );
  Future<IntegrationCleanup> readIntegrationRevocation(
    WorkspaceSnapshot state,
    PhoneIntegration removed,
  );
  Future<IntegrationOverview?> reviewIntegrations(
    String context,
    String account,
    String genesis, {
    required bool authorize,
  });

  /// Continue to Agora.Build: asks the owner there to let this phone use the
  /// Portal. It does nothing on a phone that already may.
  Future<void> authorizeIntegrations(
    String context,
    String account,
    String genesis,
  );
  Future<IntegrationAccessReview> reviewIntegrationAccess(
    WorkspaceSnapshot state,
    String integration, {
    required IntegrationChange change,
    String? sdkPublicKey,
    required List<String> hosts,
    required List<String> sessions,
    required List<String> projects,
    required bool markTasks,
  });
  Future<MessagingProjects> messagingProjects(String context, String account);

  /// The account's projects, from the signed device list, with the
  /// `revision` they were read at.
  Future<AccountProjects> accountProjects(String context, String account);

  /// What the shared core makes of a Git remote as the owner typed it: the
  /// repo key, `<host>/<path>`. Null when it has none, or the key isn't a
  /// project repo's.
  Future<String?> repoKey(String remote);

  /// `project_set`: a new project, or the live one with the same ID replaced.
  /// One signed change, made once the device's check showing [reason] passes.
  /// [revision] is the read the change is based on; when the projects changed
  /// since, the save fails as [GatewayFailure.stale].
  Future<void> setAccountProject(
    String context,
    String account,
    AccountProject project,
    String reason,
    String revision,
  );

  /// `project_remove`, confirmed and based the same way. Its credentials go
  /// with it. Its memory and vaults move to Global first when [moveToGlobal],
  /// else they go too.
  Future<void> removeAccountProject(
    String context,
    String account,
    String project,
    String reason,
    String revision, {
    required bool moveToGlobal,
  });

  /// The account's connections, each with what it brings and what was chosen
  /// for it, with the `revision` they were read at.
  Future<AccountConnections> accountConnections(String context, String account);

  /// Every key row and the list of names in one write, made once the device's
  /// check showing [reason] passes. [connections] are the choices to keep,
  /// each item's ID finding its key; [names] is what hosts read of them, with
  /// one row of a key for each of its scopes. A default in [names] takes the
  /// place of a named value's for the same service. [revision] is the read
  /// the save is based on; when the connections changed since, the save fails
  /// as [GatewayFailure.stale].
  Future<void> saveAccountConnections(
    String context,
    String account,
    List<AccountConnection> connections,
    ConnectionNames names,
    String reason,
    String revision,
  );

  /// Every credential, fact or vault on the account, in every scope.
  Future<List<ScopedItem>> scopedItems(
    String context,
    String account,
    ScopedKind kind,
  );

  /// One change to the scoped lists. A credential's is made once the device's
  /// check showing [reason] passes. A fact's or a vault's has no reason and
  /// is saved at once. A credential made its service's default takes the
  /// place of any other, a connection's item included.
  Future<void> saveScopedItem(
    String context,
    String account,
    ScopedChange change,
    String? reason,
  );

  /// `activity_list {project_id, after}` on [host]'s channel: one page of
  /// the project's messages and tasks as that host lists them. [after] is
  /// the `seq` of the last entry read from that host, 0 at first.
  Future<ActivityAnswer> projectActivity(
    String context,
    String account,
    String host,
    String project,
    int after,
  );

  /// `work_cancel`, `work_resume` or `work_done` for the item [id], on
  /// [host]'s channel.
  Future<void> sendWorkRequest(
    String context,
    String account,
    String host,
    String id,
    WorkRequest request,
  );

  /// What agents on the account's hosts wait for, oldest first: access to a
  /// credential or a connection by name, or something new. A request by name
  /// carries the host's `expires_at`, as `expiresAt`.
  Future<List<AgentRequest>> agentRequests(String context, String account);

  /// The owner's answer to a request by name. An approval writes the
  /// credential where [answer] says, once the device's check showing [reason]
  /// passes, and then tells the host. A denial has no reason and no check.
  Future<AgentAnswerOutcome> answerAgentRequest(
    String context,
    String account,
    AgentRequest request,
    AgentAnswer answer,
    String? reason,
  );

  /// A message to the chat of the agent that said what it needs.
  Future<void> replyToAgentRequest(
    String context,
    String account,
    AgentRequest request,
    String text,
  );

  /// What the running agents on the account's hosts have for their session
  /// alone, from an approval for This session, oldest first.
  Future<List<SessionAccess>> sessionAccesses(String context, String account);

  /// Ends [access] now, as when its agent stops. No check on the device.
  Future<void> removeSessionAccess(
    String context,
    String account,
    SessionAccess access,
  );

  /// [host]'s lock: its own report of Locked or Unlocked, whether it is
  /// unlocked automatically, and the unlock that waits for the owner.
  Future<HostLock> hostLock(String context, String account, String host);

  /// Lock host, with no check on the device. An offline host locks when it
  /// is back.
  Future<void> lockHost(String context, String account, String host);

  /// Unlocks [host] once the device's check showing [reason] passes: for
  /// every agent until it is locked, or for [session] alone, the one that
  /// asks.
  Future<void> unlockHost(
    String context,
    String account,
    String host,
    String? session,
    String reason,
  );

  /// The unlock request [request] ends, and [host] stays locked. No check on
  /// the device.
  Future<void> denyHostUnlock(
    String context,
    String account,
    String host,
    String request,
  );

  /// End now: [host] stops serving the sessions it was unlocked for.
  Future<void> endHostSessions(String context, String account, String host);

  /// Unlock automatically, for [host]. Turning it on is made once the
  /// device's check showing [reason] passes. Turning it off has no reason and
  /// no check.
  Future<void> setAutomaticUnlock(
    String context,
    String account,
    String host,
    bool on,
    String? reason,
  );
  Future<void> removeRevokedIntegration(
    WorkspaceSnapshot state,
    String integration,
    IntegrationRemoval removal,
    int id,
  );
  Future<void> approveIntegrationAccess(
    WorkspaceSnapshot state,
    String integration,
    String approval,
    int id, {
    required bool resume,
  });
  Future<void> changeMessagingProject(
    String context,
    String account,
    String genesis,
    ProjectChange change,
    int id,
  );
  Future<void> confirmHostMessagingKey(
    String context,
    String account,
    HostSender row,
    int id, {
    bool retirePrevious = false,
  });
  Future<void> changeHostSending(
    String context,
    String account,
    HostSender row,
    bool interrupt,
    int id,
  );
  Future<void> cancelHostSendingChange(String context, int id);
  Future<DeviceVerifierCheck> beginVerifierCheck(
    String context,
    String account,
  );
  Future<int> pollVerifierCheck(String context, String account, String id);
  Future<void> endVerifierCheck(String id);
  Future<List<ProcessMember>> processMembers(String context, String account);
  Future<List<MemberProcessReport>> checkMemberProcesses(
    String context,
    String account,
    String member,
    int id,
  );
  Future<void> cancelMemberProcessCheck(String context, int id);
  Future<MemberProcessReview> reviewMemberProcesses(
    String context,
    String account,
    String member,
  );
  Future<void> acceptMemberProcesses(
    String context,
    String account,
    String id,
    List<String> lines,
  );
  Future<List<HostVerifierReport>> inspectHostVerifiers(
    String context,
    String account,
  );
  Future<StationServerReview> reviewStationServers(
    String context,
    String account,
  );
  Future<void> acceptStationServers(String context, String account, String id);
  Future<void> authorizeVerifierStation(
    String context,
    String account,
    String id,
    String station,
  );
  Future<void> requestManagerAccess(String context, String account);

  /// A manager phone without the account keys reads what another manager
  /// sent it and takes the keys. Nothing opens; the next snapshot shows it.
  Future<void> takeManagerKeys(String context, String account);

  /// Opens the native reviewer, where the owner checks the requesting device,
  /// enters its code and approves or denies. [request] selects one first.
  Future<void> reviewManagerRequests(
    String context,
    String account, {
    String? request,
  });
  Future<void> inviteDevice(String context, String account);
  Future<void> showRecoveryKit(String context, String account, String genesis);
  Future<void> showEncryptionRecoveryKey(
    String context,
    String account,
    String genesis,
    String kid,
  );
  Future<void> changeDeviceRole(
    String context,
    String account,
    TrustedDevice device,
    TrustedDeviceRole role,
    bool allow,
  );
  Future<void> removeTrustedDevice(
    String context,
    String account,
    TrustedDevice device,
  );

  /// Offers [device] manager access once the owner confirms on this phone.
  /// The device's role is added only after it accepts.
  Future<ManagerOfferProgress> offerManagerAccess(
    String context,
    String account,
    TrustedDevice device,
  );

  /// Where this phone's offer stands; an accepted one finishes here.
  Future<ManagerOfferProgress> checkManagerOffer(
    String context,
    String account,
  );
  Future<ManagerOfferProgress> withdrawManagerOffer(
    String context,
    String account,
  );
  Future<void> removeHost(
    String context,
    String account,
    String genesis,
    String head,
    String host,
    int trust,
  );
  Future<void> decideRecovery(
    String context,
    String account,
    DeviceRecoveryRequest request,
    bool allow,
  );
  Future<void> connectHost(String context, String host, int trustGeneration);

  /// Whether a host list shows in front, so native asks Station every 15 s
  /// which hosts it reaches.
  Future<void> watchHostPresence(String context, bool visible);

  /// The unlock prompt's answers, for the request at the front.
  Future<void> approveUnlock(String context, String id);
  Future<void> releaseOldKey(String context, String id);
  Future<void> denyUnlock(String context, String id, {bool revoke = false});
  Future<void> retryHostRemoval(String context, String host);
  Future<void> cancelHostRemoval(String context, String host);
  Future<void> dismissHostRemoval(String context, String host);
  Future<void> dismissCustodyNotice(String context, String id);

  /// The owner's own key change: the rotation a removal starts, once they
  /// pass the device's check.
  Future<void> changeAccountKey(String context, String account);

  /// The owner confirmed leaving the rows no host could move behind for
  /// [kid], the current key, so the key switch finishes. False when [kid] is
  /// no longer current.
  Future<bool> leaveKeyRowsBehind(String context, String kid);
  Future<void> openExternal(Uri uri);
  Future<void> openSignIn(Uri uri);
  Future<void> watchConversation(String context, AgentTarget target);
  Future<void> leaveConversation(String context, AgentTarget target);
  Future<bool> requestControl(
    String context,
    AgentTarget target,
    String attachment,
  );
  Future<void> releaseControl(String context, AgentTarget target, String lease);
  Future<CommandResult> stopAgent(
    String context,
    AgentTarget target,
    String lease,
  );
  Future<void> loadEarlier(String context, AgentTarget target);
  Future<CommandResult> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    ControllerReference? takeover,
  });
  Future<CommandResult> interruptTurn(
    String context,
    AgentTarget target,
    String review,
  );
  Future<void> markApprovalSeen(String context, ApprovalRequest request);
  Future<CommandResult> answerApproval(
    String context,
    ApprovalRequest request,
    String decision, {
    String? ruleId,
    String? message,
  });
  Future<CommandResult> revokeRule(String context, SessionRule rule);
  Future<WorkspaceCatalog> listWorkspaces(WorkspaceBrowseScope scope);
  Future<WorkspaceDirectory> browseWorkspace(
    WorkspaceBrowseScope scope,
    String root,
    String path,
  );
  Future<LaunchReceipt> launchAgent(
    WorkspaceBrowseScope scope,
    LaunchProfile profile,
    LaunchWorkspace workspace, {
    String? auth,
    String? model,
  });
  Future<LaunchReceipt> queryLaunch(
    String context,
    String host,
    int trust,
    String requestId,
  );
  Future<LaunchReceipt> signInStart(
    String context,
    String host,
    int trust,
    String requestId,
    String kind,
  );
  Future<LaunchReceipt> signInCode(
    String context,
    String host,
    int trust,
    String requestId,
    String code,
  );
  Future<LaunchReceipt> signInCancel(
    String context,
    String host,
    int trust,
    String requestId,
  );
  Future<CommandResult> setModel(
    String context,
    AgentTarget target,
    String model,
  );
  Future<CommandResult> lookupReceipt(
    String context,
    AgentTarget target,
    String requestId,
  );
}

/// Only presentation data and typed intents cross this boundary. Native code
/// retains tokens, private keys, signed checkpoints and durable request IDs.
class NativeGateway implements AstationGateway {
  @override
  Future<void> removeRevokedIntegration(
    WorkspaceSnapshot state,
    String integration,
    IntegrationRemoval removal,
    int id,
  ) => _invoke<void>('removeRevokedIntegration', {
    'context': state.context,
    'account': state.account!.id,
    'genesis': state.deviceListGenesis!,
    'integration': integration,
    'head': removal.head,
    'service': removal.service,
    'fingerprint': removal.fingerprint,
    'id': id,
  });

  @override
  Future<void> approveIntegrationAccess(
    WorkspaceSnapshot state,
    String integration,
    String approval,
    int id, {
    required bool resume,
  }) => _invoke<void>('approveIntegrationAccess', {
    'context': state.context,
    'account': state.account!.id,
    'genesis': state.deviceListGenesis!,
    'integration': integration,
    'approvalId': approval,
    'id': id,
    'resume': resume,
  });
  @override
  Future<IntegrationAccessReview> reviewIntegrationAccess(
    WorkspaceSnapshot state,
    String integration, {
    required IntegrationChange change,
    String? sdkPublicKey,
    required List<String> hosts,
    required List<String> sessions,
    required List<String> projects,
    required bool markTasks,
  }) async {
    final value = await _invoke<Map>('reviewIntegrationAccess', {
      'context': state.context,
      'account': state.account!.id,
      'genesis': state.deviceListGenesis!,
      'head': state.deviceListHead!,
      'integration': integration,
      'change': change.name,
      'sdkPublicKey': ?sdkPublicKey,
      'hosts': hosts,
      'sessions': sessions,
      'projects': projects,
      'markTasks': markTasks,
    });
    if (value == null || value['needsConsent'] == true) {
      throw const GatewayFailure(
        'changed',
        'Reopen Integrations and allow access to the Portal.',
      );
    }
    return IntegrationAccessReview.fromJson(Map<String, Object?>.from(value));
  }

  @override
  Future<IntegrationCleanup> readIntegrationRevocation(
    WorkspaceSnapshot state,
    PhoneIntegration removed,
  ) async {
    final row = await _invoke<Map>('readIntegrationRevocation', {
      'context': state.context,
      'account': state.account!.id,
      'genesis': state.deviceListGenesis!,
      'head': removed.changeHead!,
      'integration': removed.id,
      'fingerprint': removed.removedServiceKey!,
    });
    return IntegrationCleanup.fromJson(row);
  }

  @override
  Future<IntegrationOverview?> reviewIntegrations(
    String context,
    String account,
    String genesis, {
    required bool authorize,
  }) async {
    final args = {'context': context, 'account': account, 'genesis': genesis};
    if (authorize) await _invoke<void>('authorizeIntegrations', args);
    final result = await _invoke<Map>('reviewIntegrations', args);
    if (result?['needsConsent'] == true) return null;
    return IntegrationOverview.fromJson(Map<String, Object?>.from(result!));
  }

  @override
  Future<void> authorizeIntegrations(
    String context,
    String account,
    String genesis,
  ) => _invoke<void>('authorizeIntegrations', {
    'context': context,
    'account': account,
    'genesis': genesis,
  });

  @override
  Future<MessagingProjects> messagingProjects(
    String context,
    String account,
  ) async {
    final data = await _invoke<Map>('messagingProjects', {
      'context': context,
      'account': account,
    });
    if (data == null) {
      throw const GatewayFailure(
        'context_changed',
        'Refresh messaging projects.',
      );
    }
    MessagingProject project(Map row) => (
      name: row['name'] as String,
      hosts: (row['hosts'] as List).cast<String>(),
      ops: (row['ops'] as List).cast<String>(),
    );
    final pending = data['pending'] as Map?;
    return (
      genesis: data['genesis'] as String,
      head: data['head'] as String,
      station: data['station'] as String,
      hosts: (data['hosts'] as List).cast<String>(),
      projects: (data['projects'] as List).cast<Map>().map(project).toList(),
      pending: pending == null
          ? null
          : (
              kind: ProjectChangeKind.values.byName(pending['kind'] as String),
              project: project(pending),
              head: pending['head'] as String,
            ),
    );
  }

  @override
  Future<AccountProjects> accountProjects(
    String context,
    String account,
  ) async {
    final data = await _invoke<Map>('accountProjects', {
      'context': context,
      'account': account,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', 'Open Projects again.');
    }
    return (
      projects: [
        for (final row in (data['projects'] as List).cast<Map>())
          AccountProject.fromJson(Map<String, Object?>.from(row)),
      ],
      keys: (data['keys'] as List).cast<String>().toSet(),
      repos: (data['repos'] as List).cast<String>(),
      revision: data['revision'] as String,
    );
  }

  @override
  Future<String?> repoKey(String remote) =>
      _invoke<String>('repoKey', {'remote': remote});

  @override
  Future<void> setAccountProject(
    String context,
    String account,
    AccountProject project,
    String reason,
    String revision,
  ) => _invoke<void>('setAccountProject', {
    'context': context,
    'account': account,
    'project': project.toJson(),
    'reason': reason,
    'revision': revision,
  });

  @override
  Future<void> removeAccountProject(
    String context,
    String account,
    String project,
    String reason,
    String revision, {
    required bool moveToGlobal,
  }) => _invoke<void>('removeAccountProject', {
    'context': context,
    'account': account,
    'id': project,
    'reason': reason,
    'revision': revision,
    'moveToGlobal': moveToGlobal,
  });

  @override
  Future<AccountConnections> accountConnections(
    String context,
    String account,
  ) async {
    final data = await _invoke<Map>('accountConnections', {
      'context': context,
      'account': account,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', 'Open Connections again.');
    }
    return (
      connections: [
        for (final row in (data['connections'] as List).cast<Map>())
          AccountConnection.fromJson(Map<String, Object?>.from(row)),
      ],
      revision: data['revision'] as String,
    );
  }

  @override
  Future<void> saveAccountConnections(
    String context,
    String account,
    List<AccountConnection> connections,
    ConnectionNames names,
    String reason,
    String revision,
  ) => _invoke<void>('saveAccountConnections', {
    'context': context,
    'account': account,
    'connections': [for (final connection in connections) connection.toJson()],
    'names': names.toJson(),
    'reason': reason,
    'revision': revision,
  });

  @override
  Future<List<ScopedItem>> scopedItems(
    String context,
    String account,
    ScopedKind kind,
  ) async {
    final data = await _invoke<Map>('scopedItems', {
      'context': context,
      'account': account,
      'kind': kind.name,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', 'Open the page again.');
    }
    return [
      for (final row in (data['items'] as List).cast<Map>())
        ScopedItem.fromJson(Map<String, Object?>.from(row)),
    ];
  }

  @override
  Future<void> saveScopedItem(
    String context,
    String account,
    ScopedChange change,
    String? reason,
  ) => _invoke<void>('saveScopedItem', {
    'context': context,
    'account': account,
    'change': change.toJson(),
    'reason': ?reason,
  });

  @override
  Future<ActivityAnswer> projectActivity(
    String context,
    String account,
    String host,
    String project,
    int after,
  ) async {
    final data = await _invoke<Map>('projectActivity', {
      'context': context,
      'account': account,
      'host': host,
      'project': project,
      'after': after,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', 'Open the page again.');
    }
    return (
      entries: [
        for (final row in (data['entries'] as List).cast<Map>())
          ActivityEntry.fromJson(Map<String, Object?>.from(row)),
      ],
      next: data['next'] as int,
      more: data['more'] as bool,
    );
  }

  @override
  Future<void> sendWorkRequest(
    String context,
    String account,
    String host,
    String id,
    WorkRequest request,
  ) => _invoke<void>('sendWorkRequest', {
    'context': context,
    'account': account,
    'host': host,
    'id': id,
    'request': request.name,
  });

  @override
  Future<List<AgentRequest>> agentRequests(
    String context,
    String account,
  ) async {
    final data = await _invoke<Map>('agentRequests', {
      'context': context,
      'account': account,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', AgentRequestReview.stale);
    }
    return [
      for (final row in (data['requests'] as List).cast<Map>())
        AgentRequest.fromJson(Map<String, Object?>.from(row)),
    ];
  }

  @override
  Future<AgentAnswerOutcome> answerAgentRequest(
    String context,
    String account,
    AgentRequest request,
    AgentAnswer answer,
    String? reason,
  ) async {
    final outcome = await _invoke<String>('answerAgentRequest', {
      'context': context,
      'account': account,
      'request': request.toJson(),
      'answer': answer.name,
      'reason': ?reason,
    });
    return switch (outcome) {
      'recorded' => AgentAnswerOutcome.recorded,
      'ended' => AgentAnswerOutcome.ended,
      _ => throw const GatewayFailure(
        'context_changed',
        AgentRequestReview.stale,
      ),
    };
  }

  @override
  Future<void> replyToAgentRequest(
    String context,
    String account,
    AgentRequest request,
    String text,
  ) => _invoke<void>('replyToAgentRequest', {
    'context': context,
    'account': account,
    'request': request.toJson(),
    'text': text,
  });

  @override
  Future<List<SessionAccess>> sessionAccesses(
    String context,
    String account,
  ) async {
    final data = await _invoke<Map>('sessionAccesses', {
      'context': context,
      'account': account,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', SessionAccess.stale);
    }
    return [
      for (final row in (data['accesses'] as List).cast<Map>())
        SessionAccess.fromJson(Map<String, Object?>.from(row)),
    ];
  }

  @override
  Future<void> removeSessionAccess(
    String context,
    String account,
    SessionAccess access,
  ) => _invoke<void>('removeSessionAccess', {
    'context': context,
    'account': account,
    'access': access.toJson(),
  });

  @override
  Future<HostLock> hostLock(String context, String account, String host) async {
    final data = await _invoke<Map>('hostLock', {
      'context': context,
      'account': account,
      'host': host,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', HostLockPage.stale);
    }
    return HostLock.fromJson(Map<String, Object?>.from(data));
  }

  @override
  Future<void> lockHost(String context, String account, String host) =>
      _invoke<void>('lockHost', {
        'context': context,
        'account': account,
        'host': host,
      });

  @override
  Future<void> unlockHost(
    String context,
    String account,
    String host,
    String? session,
    String reason,
  ) => _invoke<void>('unlockHost', {
    'context': context,
    'account': account,
    'host': host,
    'session': ?session,
    'reason': reason,
  });

  @override
  Future<void> denyHostUnlock(
    String context,
    String account,
    String host,
    String request,
  ) => _invoke<void>('denyHostUnlock', {
    'context': context,
    'account': account,
    'host': host,
    'request': request,
  });

  @override
  Future<void> endHostSessions(String context, String account, String host) =>
      _invoke<void>('endHostSessions', {
        'context': context,
        'account': account,
        'host': host,
      });

  @override
  Future<void> setAutomaticUnlock(
    String context,
    String account,
    String host,
    bool on,
    String? reason,
  ) => _invoke<void>('setAutomaticUnlock', {
    'context': context,
    'account': account,
    'host': host,
    'on': on,
    'reason': ?reason,
  });

  @override
  Future<void> changeMessagingProject(
    String context,
    String account,
    String genesis,
    ProjectChange change,
    int id,
  ) => _invoke<void>('changeMessagingProject', {
    'context': context,
    'account': account,
    'genesis': genesis,
    'head': change.head,
    'id': id,
    'kind': change.kind.name,
    'name': change.project.name,
    'hosts': change.project.hosts,
    'ops': change.project.ops,
  });

  @override
  Future<HostSendingAccess> hostSenders(String context, String account) async {
    final list = await _invoke<Map>('hostSenders', {
      'context': context,
      'account': account,
    });
    final rows = list?['rows'];
    if (list == null || rows is! List || rows.length > 8192) {
      throw const GatewayFailure(
        'context_changed',
        'Refresh host sending access.',
      );
    }
    final genesis = list['genesis'] as String;
    final head = list['head'] as String;
    final saved = list['pending'] as Map?;
    return (
      genesis: genesis,
      head: head,
      pending: saved == null
          ? null
          : (
              entryHash: saved['entryHash'] as String,
              host: saved['host'] as String,
              action: SavedHostAction.values.byName(saved['action'] as String),
              keyId: saved['keyId'] as String?,
            ),
      rows: rows
          .cast<Map>()
          .map(
            (row) => (
              host: row['host'] as String,
              revoked: row['revoked'] as bool,
              removed: row['removed'] as bool,
              keyId: row['keyId'] as String?,
              projects: List<String>.from(row['projects'] as List),
              hasMessagingPeer: row['hasMessagingPeer'] as bool,
              genesis: genesis,
              head: head,
            ),
          )
          .toList(),
    );
  }

  @override
  Future<bool> resumeHostChange(
    String context,
    String account,
    String genesis,
    String entryHash,
    int id,
  ) async {
    final result = await _invoke<bool>('resumeHostChange', {
      'context': context,
      'account': account,
      'genesis': genesis,
      'entryHash': entryHash,
      'id': id,
    });
    if (result == null) {
      throw const GatewayFailure(
        'context_changed',
        'Refresh to check the saved change.',
      );
    }
    return result;
  }

  @override
  Future<HostMessagingSetting> checkHostMessaging(
    String context,
    String account,
    HostSender row,
    int id,
  ) async {
    final setting = await _invoke<String>('checkHostMessaging', {
      'context': context,
      'account': account,
      'host': row.host,
      'genesis': row.genesis,
      'head': row.head,
      'id': id,
    });
    return HostMessagingSetting.values.byName(setting!);
  }

  @override
  Future<void> confirmHostMessagingKey(
    String context,
    String account,
    HostSender row,
    int id, {
    bool retirePrevious = false,
  }) => _invoke<void>('confirmHostMessagingKey', {
    'context': context,
    'account': account,
    'host': row.host,
    'genesis': row.genesis,
    'head': row.head,
    if (row.keyId != null) 'previousKey': row.keyId,
    if (retirePrevious) 'retirePrevious': true,
    'id': id,
  });

  @override
  Future<void> changeHostSending(
    String context,
    String account,
    HostSender row,
    bool interrupt,
    int id,
  ) => _invoke<void>('changeHostSending', {
    'context': context,
    'account': account,
    'host': row.host,
    'genesis': row.genesis,
    'head': row.head,
    'allow': row.revoked,
    'interrupt': interrupt,
    'id': id,
  });
  @override
  Future<void> cancelHostSendingChange(String context, int id) =>
      _invoke<void>('cancelHostSendingChange', {'context': context, 'id': id});
  const NativeGateway();
  static const _methods = MethodChannel('build.agora.astation/mobile.v1');
  static const _events = EventChannel('build.agora.astation/workspace.v1');

  Future<T?> _invoke<T>(String method, [Map<String, Object?>? args]) async {
    try {
      return await _methods.invokeMethod<T>(method, args);
    } on MissingPluginException {
      throw const GatewayFailure(
        'native_unavailable',
        'Open Astation on an iPhone, iPad or Android device.',
      );
    } on PlatformException catch (error) {
      throw GatewayFailure(
        error.code,
        error.message ?? 'The operation could not be completed.',
      );
    }
  }

  @override
  Stream<WorkspaceSnapshot> get changes => _events.receiveBroadcastStream().map(
    (event) =>
        WorkspaceSnapshot.fromJson(Map<String, Object?>.from(event as Map)),
  );
  @override
  Future<WorkspaceSnapshot> readState() async => WorkspaceSnapshot.fromJson(
    Map<String, Object?>.from((await _invoke<Map>('readState'))!),
  );
  @override
  Future<String?> takeOpenTarget() => _invoke<String>('takeOpenTarget');
  @override
  Future<void> signIn({bool chooseAccount = false}) =>
      _invoke<void>(chooseAccount ? 'switchAccount' : 'signIn');
  @override
  Future<void> signOut() => _invoke<void>('signOut');
  @override
  Future<void> selectEnvironment(ServerEnvironment environment) =>
      _invoke<void>('selectEnvironment', {'environment': environment.name});
  @override
  Future<void> selectStation(String context, String station) =>
      _invoke<void>('selectStation', {'context': context, 'station': station});
  @override
  Future<void> refresh() => _invoke<void>('refresh');
  @override
  Future<String> reviewStationOwnership(String context, String account) async =>
      (await _invoke<String>('reviewStationOwnership', {
        'context': context,
        'account': account,
      }))!;
  @override
  Future<StationOwnership?> stationOwnership(
    String context,
    String account,
  ) async {
    final reply = await _invoke<Map>('stationOwnership', {
      'context': context,
      'account': account,
    });
    return reply == null
        ? null
        : StationOwnership.fromJson(Map<String, Object?>.from(reply));
  }

  @override
  Future<StationOwnership> changeStationOwnership(
    String context,
    String account,
    StationOwnershipAction action,
    String revision,
    String? reference,
  ) async {
    final reply = await _invoke<Map>('changeStationOwnership', {
      'context': context,
      'account': account,
      'action': action.name,
      'revision': revision,
      'reference': ?reference,
    });
    return StationOwnership.fromJson(Map<String, Object?>.from(reply!));
  }

  @override
  Future<void> setForeground(bool foreground) =>
      _invoke<void>('setForeground', {'foreground': foreground});
  @override
  Future<void> enrollDevice() => _invoke<void>('enrollDevice');
  @override
  Future<void> forgetRemovedDevice(String context, String account) =>
      _invoke<void>('forgetRemovedDevice', {
        'context': context,
        'account': account,
      });
  @override
  Future<void> renameDevice(String context, String name) =>
      _invoke<void>('renameDevice', {'context': context, 'name': name});
  @override
  Future<String> sendTask(
    String context,
    AgentTarget target,
    String text, {
    required Duration deadline,
    required TaskRoute route,
  }) async {
    final reply = await _invoke<Map<Object?, Object?>>('sendTask', {
      'context': context,
      'target': target.toJson(),
      'text': text,
      'deadline': deadline.inMilliseconds,
      'routeId': route.id,
      'routeRevision': route.revision,
    });
    final id = reply?['taskId'];
    if (id is! String || id.isEmpty) {
      throw const GatewayFailure(
        'invalid_response',
        'The host sent no task ID.',
      );
    }
    return id;
  }

  @override
  Future<void> cancelTask(String context, AgentTarget target, String taskId) =>
      _task('cancelTask', context, target, taskId);
  @override
  Future<void> stopTask(String context, AgentTarget target, String taskId) =>
      _task('stopTask', context, target, taskId);
  @override
  Future<void> removeTask(String context, AgentTarget target, String taskId) =>
      _task('removeTask', context, target, taskId);
  @override
  Future<void> readTaskResult(
    String context,
    AgentTarget target,
    String taskId,
  ) => _task('readTaskResult', context, target, taskId);
  Future<void> _task(
    String method,
    String context,
    AgentTarget target,
    String taskId,
  ) => _invoke<void>(method, {
    'context': context,
    'target': target.toJson(),
    'taskId': taskId,
  });
  @override
  Future<void> pairHost(String context) =>
      _invoke<void>('pairHost', {'context': context});
  @override
  Future<DeviceVerifierCheck> beginVerifierCheck(
    String context,
    String account,
  ) async {
    final row = await _invoke<Map>('beginVerifierCheck', {
      'context': context,
      'account': account,
    });
    if (row == null) {
      throw const GatewayFailure(
        'verifier_unavailable',
        'Could not open the compatibility check.',
      );
    }
    return DeviceVerifierCheck(
      row['id'] as String,
      row['member'] as String,
      row['slot'] as String,
      row['process'] as String,
      row['version'] as int,
    );
  }

  @override
  Future<int> pollVerifierCheck(
    String context,
    String account,
    String id,
  ) async => (await _invoke<int>('pollVerifierCheck', {
    'context': context,
    'account': account,
    'id': id,
  }))!;
  @override
  Future<void> endVerifierCheck(String id) =>
      _invoke<void>('endVerifierCheck', {'id': id});
  @override
  Future<List<ProcessMember>> processMembers(
    String context,
    String account,
  ) async {
    final rows = await _invoke<List>('processMembers', {
      'context': context,
      'account': account,
    });
    if (rows == null) {
      throw const GatewayFailure(
        'context_changed',
        'Reopen the device process review.',
      );
    }
    return rows
        .cast<Map>()
        .map(
          (row) =>
              ProcessMember(row['member'] as String, row['status'] as String),
        )
        .toList();
  }

  @override
  Future<List<MemberProcessReport>> checkMemberProcesses(
    String context,
    String account,
    String member,
    int id,
  ) async {
    final rows = await _invoke<List>('checkMemberProcesses', {
      'context': context,
      'account': account,
      'member': member,
      'id': id,
    });
    if (rows == null || rows.isEmpty) {
      throw const GatewayFailure(
        'check_unavailable',
        'Reopen the device process review.',
      );
    }
    return rows
        .cast<Map>()
        .map(
          (row) => (
            slot: row['slot'] as String,
            process: row['process'] as String,
            answered: row['answered'] as bool,
          ),
        )
        .toList();
  }

  @override
  Future<void> cancelMemberProcessCheck(String context, int id) =>
      _invoke<void>('cancelMemberProcessCheck', {'context': context, 'id': id});

  @override
  Future<MemberProcessReview> reviewMemberProcesses(
    String context,
    String account,
    String member,
  ) async {
    final row = await _invoke<Map>('reviewMemberProcesses', {
      'context': context,
      'account': account,
      'member': member,
    });
    if (row == null || row['member'] != member) {
      throw const GatewayFailure(
        'context_changed',
        'Reopen the device process review.',
      );
    }
    return MemberProcessReview(
      row['id'] as String,
      member,
      row['station'] as String,
      row['revision'] as int,
      List<String>.from(row['previous'] as List),
      row['localProcess'] as String?,
      List<String>.from(row['incidents'] as List),
    );
  }

  @override
  Future<void> acceptMemberProcesses(
    String context,
    String account,
    String id,
    List<String> lines,
  ) => _invoke<void>('acceptMemberProcesses', {
    'context': context,
    'account': account,
    'id': id,
    'lines': lines,
  });

  @override
  Future<List<HostVerifierReport>> inspectHostVerifiers(
    String context,
    String account,
  ) async {
    final rows = await _invoke<List>('inspectHostVerifiers', {
      'context': context,
      'account': account,
    });
    if (rows == null) {
      throw const GatewayFailure('host_check', 'Reopen the paired host check.');
    }
    return rows
        .cast<Map>()
        .map(
          (row) => HostVerifierReport(
            row['host'] as String,
            row['version'] as int?,
            List<String>.from(row['actions'] as List),
          ),
        )
        .toList();
  }

  @override
  Future<StationServerReview> reviewStationServers(
    String context,
    String account,
  ) async {
    final row = await _invoke<Map>('reviewStationServers', {
      'context': context,
      'account': account,
    });
    if (row == null) {
      throw const GatewayFailure(
        'context_changed',
        'Reopen the Station server review.',
      );
    }
    return StationServerReview(
      row['id'] as String,
      row['station'] as String,
      row['revision'] as int,
      List<String>.from(row['servers'] as List),
      (row['previous'] as List?)?.cast<String>(),
      row['accepted'] as bool,
      otherStations: List<String>.from(
        row['otherStations'] as List? ?? const [],
      ),
    );
  }

  @override
  Future<void> acceptStationServers(
    String context,
    String account,
    String id,
  ) => _invoke<void>('acceptStationServers', {
    'context': context,
    'account': account,
    'id': id,
  });
  @override
  Future<void> authorizeVerifierStation(
    String context,
    String account,
    String id,
    String station,
  ) => _invoke<void>('authorizeVerifierStation', {
    'context': context,
    'account': account,
    'id': id,
    'station': station,
  });
  @override
  Future<void> requestManagerAccess(String context, String account) =>
      _invoke<void>('requestManagerAccess', {
        'context': context,
        'account': account,
      });
  @override
  Future<void> takeManagerKeys(String context, String account) => _invoke<void>(
    'takeManagerKeys',
    {'context': context, 'account': account},
  );

  @override
  Future<void> reviewManagerRequests(
    String context,
    String account, {
    String? request,
  }) => _invoke<void>('reviewManagerRequests', {
    'context': context,
    'account': account,
    'request': ?request,
  });

  @override
  Future<void> inviteDevice(String context, String account) =>
      _invoke<void>('inviteDevice', {'context': context, 'account': account});
  @override
  Future<void> showRecoveryKit(
    String context,
    String account,
    String genesis,
  ) => _invoke<void>('showRecoveryKit', {
    'context': context,
    'account': account,
    'genesis': genesis,
  });
  @override
  Future<void> showEncryptionRecoveryKey(
    String context,
    String account,
    String genesis,
    String kid,
  ) => _invoke<void>('showEncryptionRecoveryKey', {
    'context': context,
    'account': account,
    'genesis': genesis,
    'kid': kid,
  });
  @override
  Future<void> changeDeviceRole(
    String context,
    String account,
    TrustedDevice device,
    TrustedDeviceRole role,
    bool allow,
  ) => _invoke<void>('changeDeviceRole', {
    'context': context,
    'account': account,
    'genesis': device.genesis,
    'head': device.head,
    'device': device.device,
    'role': role.name,
    'allow': allow,
  });
  @override
  Future<ManagerOfferProgress> offerManagerAccess(
    String context,
    String account,
    TrustedDevice device,
  ) => _managerOffer('offerManagerAccess', {
    'context': context,
    'account': account,
    'genesis': device.genesis,
    'head': device.head,
    'device': device.device,
  });
  @override
  Future<ManagerOfferProgress> checkManagerOffer(
    String context,
    String account,
  ) => _managerOffer('checkManagerOffer', {
    'context': context,
    'account': account,
  });
  @override
  Future<ManagerOfferProgress> withdrawManagerOffer(
    String context,
    String account,
  ) => _managerOffer('withdrawManagerOffer', {
    'context': context,
    'account': account,
  });

  Future<ManagerOfferProgress> _managerOffer(
    String method,
    Map<String, Object?> args,
  ) async {
    final row = await _invoke<Map>(method, args);
    try {
      return ManagerOfferProgress.fromJson(Map<String, Object?>.from(row!));
    } on Object {
      throw const GatewayFailure(
        'manager_offer_failed',
        'Open Account again to review manager access.',
      );
    }
  }

  @override
  Future<void> removeTrustedDevice(
    String context,
    String account,
    TrustedDevice device,
  ) => _invoke<void>('removeTrustedDevice', {
    'context': context,
    'account': account,
    'genesis': device.genesis,
    'head': device.head,
    'device': device.device,
  });
  @override
  Future<void> removeHost(
    String context,
    String account,
    String genesis,
    String head,
    String host,
    int trust,
  ) => _invoke<void>('removeHost', {
    'context': context,
    'account': account,
    'genesis': genesis,
    'head': head,
    'host': host,
    'trustGeneration': trust,
  });
  @override
  Future<void> decideRecovery(
    String context,
    String account,
    DeviceRecoveryRequest request,
    bool allow,
  ) => _invoke<void>('decideRecovery', {
    'context': context,
    'account': account,
    'genesis': request.genesis,
    'head': request.head,
    'target': request.target,
    'allow': allow,
  });
  @override
  Future<void> approveUnlock(String context, String id) =>
      _invoke<void>('approveUnlock', {'context': context, 'id': id});
  @override
  Future<void> releaseOldKey(String context, String id) =>
      _invoke<void>('releaseOldKey', {'context': context, 'id': id});
  @override
  Future<void> denyUnlock(String context, String id, {bool revoke = false}) =>
      _invoke<void>('denyUnlock', {
        'context': context,
        'id': id,
        'revoke': revoke,
      });
  @override
  Future<void> retryHostRemoval(String context, String host) =>
      _invoke<void>('retryHostRemoval', {'context': context, 'host': host});
  @override
  Future<void> cancelHostRemoval(String context, String host) =>
      _invoke<void>('cancelHostRemoval', {'context': context, 'host': host});
  @override
  Future<void> changeAccountKey(String context, String account) =>
      _invoke<void>('changeAccountKey', {
        'context': context,
        'account': account,
      });
  @override
  Future<bool> leaveKeyRowsBehind(String context, String kid) async =>
      await _invoke<bool>('leaveKeyRowsBehind', {
        'context': context,
        'kid': kid,
      }) ==
      true;
  @override
  Future<void> dismissHostRemoval(String context, String host) =>
      _invoke<void>('dismissHostRemoval', {'context': context, 'host': host});
  @override
  Future<void> dismissCustodyNotice(String context, String id) =>
      _invoke<void>('dismissCustodyNotice', {'context': context, 'id': id});
  @override
  Future<void> connectHost(String context, String host, int trustGeneration) =>
      _invoke<void>('connectHost', {
        'context': context,
        'host': host,
        'trustGeneration': trustGeneration,
      });
  @override
  Future<void> watchHostPresence(String context, bool visible) => _invoke<void>(
    'watchHostPresence',
    {'context': context, 'visible': visible},
  );
  @override
  Future<void> openExternal(Uri uri) =>
      _invoke<void>('openExternal', {'url': uri.toString()});
  @override
  Future<void> openSignIn(Uri uri) =>
      _invoke<void>('openSignIn', {'url': uri.toString()});
  Map<String, Object?> _target(String context, AgentTarget target) => {
    'context': context,
    'target': target.toJson(),
  };
  @override
  Future<void> watchConversation(String context, AgentTarget target) =>
      _invoke<void>('watchConversation', _target(context, target));
  @override
  Future<void> leaveConversation(String context, AgentTarget target) =>
      _invoke<void>('leaveConversation', _target(context, target));
  @override
  Future<void> loadEarlier(String context, AgentTarget target) =>
      _invoke<void>('loadEarlier', _target(context, target));
  Future<CommandResult> _command(
    String method,
    Map<String, Object?> args,
  ) async => CommandResult.fromJson(
    Map<String, Object?>.from((await _invoke<Map>(method, args))!),
  );
  @override
  Future<CommandResult> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    ControllerReference? takeover,
  }) => _command('sendPrompt', {
    ..._target(context, target),
    'text': text,
    if (takeover != null) 'expectedController': takeover.toJson(),
  });
  @override
  Future<bool> requestControl(
    String context,
    AgentTarget target,
    String attachment,
  ) async =>
      await _invoke<bool>('requestControl', {
        ..._target(context, target),
        'attachment': attachment,
      }) ==
      true;
  @override
  Future<void> releaseControl(
    String context,
    AgentTarget target,
    String lease,
  ) => _invoke<void>('releaseControl', {
    ..._target(context, target),
    'lease': lease,
  });
  @override
  Future<CommandResult> stopAgent(
    String context,
    AgentTarget target,
    String lease,
  ) => _command('stopAgent', {..._target(context, target), 'lease': lease});
  @override
  Future<CommandResult> interruptTurn(
    String context,
    AgentTarget target,
    String review,
  ) => _command('interruptTurn', {
    ..._target(context, target),
    'review': review,
  });
  @override
  Future<void> markApprovalSeen(String context, ApprovalRequest request) =>
      _invoke<void>('markApprovalSeen', {
        ..._target(context, request.target),
        'approvalId': request.id,
        'reviewId': request.reviewId,
      });
  @override
  Future<CommandResult> answerApproval(
    String context,
    ApprovalRequest request,
    String decision, {
    String? ruleId,
    String? message,
  }) => _command('answerApproval', {
    ..._target(context, request.target),
    'approvalId': request.id,
    'reviewId': request.reviewId,
    'decision': decision,
    'ruleId': ?ruleId,
    'message': ?message,
  });
  @override
  Future<CommandResult> revokeRule(String context, SessionRule rule) =>
      _command('revokeRule', {
        ..._target(context, rule.target),
        'ruleId': rule.rule.id,
        'reviewId': rule.reviewId,
      });
  Future<Map<String, Object?>> _workspaceRead(
    WorkspaceBrowseScope scope, {
    String? root,
    String? path,
  }) async {
    final page = await _invoke<String>(
      root == null ? 'listWorkspaces' : 'browseWorkspace',
      {
        'context': scope.context,
        'host': scope.host,
        'trustGeneration': scope.trust,
        'attachment': scope.attachment,
        'deviceListHead': scope.head,
        'root': ?root,
        'path': ?path,
      },
    );
    if (page == null) {
      throw const GatewayFailure(
        'browse_failed',
        'The host did not return this folder.',
      );
    }
    return jsonDecode(page) as Map<String, Object?>;
  }

  @override
  Future<WorkspaceCatalog> listWorkspaces(WorkspaceBrowseScope scope) async =>
      WorkspaceCatalog.fromJson(scope, await _workspaceRead(scope));
  @override
  Future<WorkspaceDirectory> browseWorkspace(
    WorkspaceBrowseScope scope,
    String root,
    String path,
  ) async => WorkspaceDirectory.fromJson(
    scope,
    await _workspaceRead(scope, root: root, path: path),
  );

  @override
  Future<LaunchReceipt> launchAgent(
    WorkspaceBrowseScope scope,
    LaunchProfile profile,
    LaunchWorkspace workspace, {
    String? auth,
    String? model,
  }) => _launchReceipt('launchAgent', {
    'context': scope.context,
    'host': scope.host,
    'trustGeneration': scope.trust,
    'profileId': profile.id,
    'profileRevision': profile.revision,
    'attachment': scope.attachment,
    'deviceListHead': scope.head,
    'workspace': workspace.selection,
    'auth': ?auth,
    'model': ?model,
  });
  Map<String, Object?> _launch(
    String context,
    String host,
    int trust,
    String requestId,
  ) => {
    'context': context,
    'host': host,
    'trustGeneration': trust,
    'requestId': requestId,
  };
  @override
  Future<LaunchReceipt> queryLaunch(
    String context,
    String host,
    int trust,
    String requestId,
  ) => _launchReceipt('queryLaunch', _launch(context, host, trust, requestId));
  @override
  Future<LaunchReceipt> signInStart(
    String context,
    String host,
    int trust,
    String requestId,
    String kind,
  ) => _launchReceipt('signInStart', {
    ..._launch(context, host, trust, requestId),
    'kind': kind,
  });
  @override
  Future<LaunchReceipt> signInCode(
    String context,
    String host,
    int trust,
    String requestId,
    String code,
  ) => _launchReceipt('signInCode', {
    ..._launch(context, host, trust, requestId),
    'code': code,
  });
  @override
  Future<LaunchReceipt> signInCancel(
    String context,
    String host,
    int trust,
    String requestId,
  ) => _launchReceipt('signInCancel', _launch(context, host, trust, requestId));
  @override
  Future<CommandResult> setModel(
    String context,
    AgentTarget target,
    String model,
  ) => _command('setModel', {..._target(context, target), 'model': model});

  Future<LaunchReceipt> _launchReceipt(
    String method,
    Map<String, Object?> args,
  ) async => LaunchReceipt.fromJson(
    Map<String, Object?>.from((await _invoke<Map>(method, args))!),
  );
  @override
  Future<CommandResult> lookupReceipt(
    String context,
    AgentTarget target,
    String requestId,
  ) => _command('lookupReceipt', {
    ..._target(context, target),
    'requestId': requestId,
  });
}
