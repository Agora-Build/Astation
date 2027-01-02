import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'account_connection.dart';
import 'account_group.dart';
import 'agent_request.dart';
import 'agent_tool.dart';
import 'canvas_session.dart';
import 'commands.dart';
import 'host_lock.dart';
import 'mcp_server.dart';
import 'message_status.dart';
import 'models.dart';
import 'phone_speech.dart';
import 'scoped_item.dart';
import 'session_access.dart';
import 'voice_input.dart';

class GatewayFailure implements Exception {
  const GatewayFailure(this.code, this.message, [this.details]);

  /// The code of a save whose `revision` isn't the newest: what it was based
  /// on changed meanwhile, and nothing was written.
  static const stale = 'stale';

  /// The code of a group that was saved while its credentials weren't
  /// changed. The message says so.
  static const credentialsUnchanged = 'credentials_unchanged';

  /// The code of a read or a save of the credentials that no device can open
  /// any more: only [AstationGateway.startCredentialsOver] helps.
  static const credentialsLost = 'credentials_lost';

  /// The codes of a save that the shared core refuses. [details] say why, and
  /// [message] in words.
  static const toolsRefused = 'tools_refused';
  static const mcpRefused = 'mcp_refused';
  final String code;
  final String message;
  final Object? details;
  @override
  String toString() => message;
}

class CommandResult {
  const CommandResult({
    required this.requestId,
    required this.status,
    this.detail,
  });
  final String requestId;
  final String status;
  final String? detail;

  factory CommandResult.fromJson(Map<String, Object?> json) => CommandResult(
    requestId: json['requestId'] as String,
    status: json['status'] as String,
    detail: json['detail'] as String?,
  );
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

int _integrationOperation = 0;
int nextIntegrationOperation() => ++_integrationOperation;

/// "Reply with AI" and "Explain with AI" under an agent's reply.
enum AiAction { reply, explain, polish, translate }

/// A question about a message, and what the AI answered.
typedef AiAsked = ({String question, String answer});

/// What the Station's AI is asked about [message], as relay-server/README.md
/// describes it.
class AiAsk {
  const AiAsk(
    this.action,
    this.message, {
    required this.language,
    this.before = const [],
    this.asked = const [],
    this.question,
  });
  final AiAction action;
  final String message;
  final String language;

  /// The messages just before it, oldest first.
  final List<({bool agent, String text})> before;
  final List<AiAsked> asked;
  final String? question;

  Map<String, Object?> toJson() => {
    'action': action.name,
    'message': message,
    'language': language,
    if (before.isNotEmpty)
      'before': [
        for (final said in before)
          {'from': said.agent ? 'agent' : 'person', 'text': said.text},
      ],
    if (asked.isNotEmpty)
      'asked': [
        for (final round in asked)
          {'question': round.question, 'answer': round.answer},
      ],
    'question': ?question,
  };
}

/// What the Station's AI says about a task before it is sent: that nothing is
/// missing, that it belongs in the chat, that it doesn't say what to do or what
/// to hand back, or that one that repeats is done after its first run.
enum TaskVerdict { pass, chat, goal, result, once }

class TaskCheck {
  const TaskCheck(this.verdict, {this.question = '', this.texts = const []});
  factory TaskCheck.fromJson(Map<Object?, Object?>? json) {
    final verdict = TaskVerdict.values.asNameMap()[json?['verdict']];
    if (verdict == null) throw const GatewayFailure('invalid_response', '');
    return TaskCheck(
      verdict,
      question: json!['question'] as String? ?? '',
      texts: (json['texts'] as List? ?? const []).cast(),
    );
  }
  final TaskVerdict verdict;

  /// Asks for what is missing. Empty for `pass` and `chat`.
  final String question;

  /// Up to two whole tasks, ready to send.
  final List<String> texts;
}

/// Where the files for a message come from: one of the phone's own windows, the
/// app's canvas, or what was copied.
enum FileSource { photos, camera, files, canvas, paste }

/// A file for a message, or why it can't be sent.
typedef PickedFile = ({ChatFile? file, String? refusal});

/// The canvas of a discussion's chat, as the phone's native side asks for it.
abstract interface class TalkCanvas {
  /// What the voice AI sees of it, in JSON.
  Future<String> see();

  /// Draws the voice AI's changes, a JSON array.
  void draw(String changes);

  /// All of a drawing has come. How many changes were drawn since the last
  /// time, and how many didn't fit.
  ({int drawn, int out}) finish();

  /// Makes the files it goes to the agent as, and gives their IDs. A failure
  /// says why it can't go.
  Future<List<String>> files();
}

/// What the phone's native side asks Flutter for while a discussion runs.
abstract interface class TalkAsks {
  TalkCanvas canvas(AgentTarget target);

  /// Shows the chat of [target] and has read it. Null: the owner hasn't
  /// [allowed] it, and nothing was opened. A failure says why it can't.
  Future<TalkAbout?> open(AgentTarget target, {required bool allowed});
}

/// How far the files of a message are.
typedef FileProgress = ({String requestId, int sent, int total});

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
  Future<void> finishSetup(String context, String account);
  Future<void> enrollDevice();

  /// Once the verified list removed this phone, forgets its enrollment and
  /// device identity so setup starts over as a new device.
  Future<void> forgetRemovedDevice(String context, String account);

  /// Names this phone for Station and new device-list entries; an empty
  /// [name] restores the phone's own.
  Future<void> renameDevice(String context, String name);

  /// Keeps on this phone whether the groups in Agents are folded.
  Future<void> foldGroups(bool folded);

  /// Pairs a host in a native screen. Answers its ID once it is on the device
  /// list, null when the owner went back.
  Future<String?> pairHost(String context);

  /// Sends [text] as a task to [target]; answers its ID once the host took
  /// it.
  Future<String> sendTask(
    String context,
    AgentTarget target,
    String text, {
    required Duration deadline,
  });

  /// One of [host]'s schedules as it is now. A refusal's code says what to do:
  /// after `stale_target` and `invalid_request` it is read again, and after
  /// `forbidden` it is gone. So with the three below.
  Future<ScheduleDetail> schedule(
    String context,
    String account,
    String host,
    String id,
  );

  /// Repeats a task for [target]. Each run may take [run].
  Future<void> startSchedule(
    String context,
    AgentTarget target,
    String text, {
    required Duration run,
    required ScheduleTiming timing,
  });

  /// Without [timing] its times stay. With it the schedule starts anew.
  Future<void> changeSchedule(
    String context,
    String account,
    String host,
    Schedule schedule,
    String text, {
    required Duration run,
    ScheduleTiming? timing,
  });
  Future<void> actOnSchedule(
    String context,
    String account,
    String host,
    Schedule schedule,
    ScheduleAct act,
  );

  /// What the Station's AI writes about one chat message. A failure's code
  /// says why there is nothing.
  Future<String> askAi(String context, AiAsk ask);

  /// What the Station's AI says about [task] before it is sent, or repeated
  /// every [everyHours]. Fails as [askAi] does.
  Future<TaskCheck> checkTask(
    String context,
    String task, {
    required String language,
    int? everyHours,
  });

  /// Opens the phone's share window with [text].
  Future<void> share(String text);

  /// Says [text] with the phone's own voice for [language], in place of
  /// anything it still says. Answers at its end, false if it was broken off.
  /// `no_voice` is the code when the phone can't speak that language.
  Future<bool> speak(
    String text, {
    required String language,
    required double speed,
  });

  /// Also gives the sound back to what played before.
  Future<void> stopSpeaking();

  /// What writes down the owner's voice.
  Speech get speech;

  /// Shell commands on the hosts.
  CommandLink get commands;

  /// Where the owner's earlier messages and the links are kept, out of
  /// backups.
  Future<String?> earlierFolder();

  /// Lets the owner pick files for a message.
  Future<List<PickedFile>> pickFiles(String context, FileSource source);

  /// Makes a file for a message of [bytes] the app made itself.
  Future<PickedFile> addFile(String context, String name, Uint8List bytes);

  /// Whether what was copied is a picture or a file rather than text.
  Future<bool> canPasteFiles();

  /// Picked files that won't be sent.
  Future<void> dropFiles(List<String> ids);

  /// Shows a file of a chat in the phone's own viewer or another app. The
  /// answer is where a picture is that Astation shows itself. A [GatewayFailure]
  /// says why the file can't be opened.
  Future<String?> openFile(String id);

  /// Gets a sent file from its host if this phone doesn't have it, in place of
  /// the one that is on its way.
  Future<FileOutcome> getFile(AgentTarget target, ChatFile file);

  /// What has come stays for the next try.
  Future<void> stopFile();

  /// Takes back a message with files. Null when the host may have it already.
  Future<({String text, List<ChatFile> files})?> cancelFiles(String requestId);

  /// Goes on with a message that stopped. [takeover] first takes control of the
  /// agent from the other device.
  Future<void> retryFiles(String requestId, {bool takeover = false});

  /// Too often for a new snapshot each time.
  Stream<FileProgress> get fileProgress;

  /// The account's session or discussion that is open, null when none is. A
  /// failure of these says in words why.
  Future<FoundSession?> findSession();
  Future<void> endFoundSession(String session);

  /// What the user called themselves last, as a guest.
  Future<String?> sessionName();

  /// Starts the session [id] in place of any other. What becomes of it is told
  /// by [session].
  Future<void> startSession(int id, SessionDoor door, {required bool muted});
  Stream<SessionState> get session;

  /// Carries out [act] in the session [id], if it is the one that runs.
  Future<void> inSession(int id, SessionAct act);

  /// Somebody's screen, from Agora.
  Widget sessionScreen(int person);

  /// The phone's own window asks where the picture goes.
  Future<void> savePicture(String name, Uint8List picture);

  /// How much of the file has come that [getFile] gets.
  Stream<({String id, int percent})> get comingFile;

  /// The repo in [folder] on [host], null when the host names none.
  Future<String?> talkRepo(String host, String folder);

  /// Whether the Station has a voice. A failure says in words why it couldn't
  /// be asked.
  Future<bool> offersTalk(String context);

  /// Starts the discussion [id] in place of any other. What becomes of it is
  /// told by [talk]. [agents] are those it can be about, [target] too.
  Future<void> startTalk(
    String context,
    int id,
    AgentTarget target,
    TalkAbout about, {
    required List<TalkAgent> agents,
    required TalkAsks asks,
    required String language,
  });

  /// The discussion as it is now, whenever something of it changes. Words come
  /// too often for a snapshot.
  Stream<TalkState> get talk;
  Future<void> tellTalkAgents(List<TalkAgent> agents);
  Future<void> switchTalk(AgentTarget target);

  /// Whether the voice AI may read the chat it asks for.
  Future<void> allowTalkChat(bool allowed);

  /// All the [rounds] of earlier discussions that the owner loaded, oldest
  /// first.
  Future<void> rememberTalk(List<TalkRound> rounds);
  Future<void> muteTalk(bool muted);
  Future<void> endTalk();
  Future<void> sendTalkCard();

  /// The owner changes the card. Without [text] they only began to.
  Future<void> editTalkCard([String? text]);
  Future<void> dropTalkCard();

  /// The owner opened the canvas, or drew on it.
  Future<void> useTalkCanvas();

  /// The card's message goes without the canvas.
  Future<void> leaveOutTalkCanvas();

  /// "Add people": the link comes as an entry of the discussion's.
  Future<void> addTalkPeople();
  Future<void> turnTalkLinkOff();
  Future<void> takeOutOfTalk(int person);

  /// The voice AI hears this guest, null for the owner.
  Future<void> hearInTalk(int? person);

  /// "Not Now" to a guest who asks for it.
  Future<void> refuseTalkWish(int person);
  Future<void> bringVoiceAIBack();

  /// The system asks the owner once more before the others see the screen.
  Future<void> shareTalkScreen();
  Future<void> stopTalkScreen();

  /// Everybody in it draws on the canvas of its chat, or only the owner again.
  Future<void> drawTogether();
  Future<void> drawAlone();

  /// A line for a canvas that several people draw on.
  CanvasWire canvasWire();

  /// Keeps the screen on while [use] needs it. Each use has its own say.
  Future<void> keepAwake(Object use, bool on);

  /// This phone stops showing a Completed or Cancelled task.
  Future<void> removeTask(String context, AgentTarget target, String taskId);
  Future<IntegrationCleanup> readIntegrationRevocation(
    WorkspaceSnapshot state,
    PhoneIntegration removed,
  );
  Future<IntegrationOverview> reviewIntegrations(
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
    required List<String> groups,
    required bool markTasks,
  });

  /// The account's groups, from the signed device list, with the
  /// `revision` they were read at.
  Future<AccountGroups> accountGroups(String context, String account);

  /// What the shared core makes of a Git remote as the owner typed it: the
  /// repo key, `<host>/<path>`. Null when it has none, or the key isn't a
  /// group repo's.
  Future<String?> repoKey(String remote);

  /// `group_set`: a new group, or the live one with the same ID replaced.
  /// One signed change, made once the device's check showing [reason] passes.
  /// [revision] is the read the change is based on; when the groups changed
  /// since, the save fails as [GatewayFailure.stale]. When the group was
  /// saved but the credentials that follow it weren't changed, it fails as
  /// [GatewayFailure.credentialsUnchanged].
  Future<void> setAccountGroup(
    String context,
    String account,
    AccountGroup group,
    String reason,
    String revision,
  );

  /// `group_remove`, confirmed and based the same way. Its credentials go
  /// with it. Its memory and vaults move to Global first when [moveToGlobal],
  /// else they go too.
  Future<void> removeAccountGroup(
    String context,
    String account,
    String group,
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

  /// Every credential, fact or vault on the account, in every scope. For
  /// credentials, `unfinished` says a change to the hosts or groups hasn't
  /// fully reached them.
  Future<ScopedItemsAnswer> scopedItems(
    String context,
    String account,
    ScopedKind kind,
  );

  /// Finishes what `unfinished` says: new keys, and hosts' access. The
  /// device's check may come first.
  Future<void> finishCredentials(String context, String account);

  /// Deletes the credentials that no device can open any more, and gives the
  /// hosts new keys, once the device's check passes. Fails as
  /// [GatewayFailure.stale] when they can be opened after all.
  Future<void> startCredentialsOver(String context, String account);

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

  /// What agents are told at their start, and what the connected hosts say of
  /// it.
  Future<AgentTools> agentTools(String context, String account);

  /// The whole list in its order, based on the read [revision]. The device's
  /// check comes first when the shared core asks for it: for new words, a new
  /// entry and a new command, not for a tick, a place or a removal.
  Future<void> saveAgentTools(
    String context,
    String account,
    List<AgentTool> entries,
    String revision,
  );

  /// The MCP servers with their keys' names, never a value.
  Future<McpServers> mcpServers(String context, String account);

  /// Adds [server], or changes the one with its reference. [keys] are the ones
  /// it has from now on, each with its new value or the one it has; without
  /// them all stay. Only a tick needs no check on the device.
  Future<void> saveMcpServer(
    String context,
    String account,
    McpServer server,
    String revision, {
    List<McpKeyEdit>? keys,
  });
  Future<void> changeMcpKey(
    String context,
    String account,
    McpServer server,
    McpKeyEdit key,
    String revision,
  );
  Future<void> deleteMcpServer(
    String context,
    String account,
    McpServer server,
    String revision,
  );

  /// The servers in the JSON that a server's own instructions print, for the
  /// form. Its values stay in memory.
  Future<PastedServers> readMcpSettings(String text);

  /// `activity_list {group_id, after}` on [host]'s channel: one page of
  /// the group's messages and tasks as that host lists them. [after] is
  /// the `seq` of the last entry read from that host, 0 at first.
  Future<ActivityAnswer> groupActivity(
    String context,
    String account,
    String host,
    String group,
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

  /// Unlock automatically, for [host]. The device's check showing [reason]
  /// comes first when the shared core asks for one: always to turn it on, and
  /// rarely to turn it off.
  Future<void> setAutomaticUnlock(
    String context,
    String account,
    String host,
    bool on,
    String reason,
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
  Future<void> cancelIntegrationChange(String context, int id);
  Future<DeviceVerifierCheck> beginVerifierCheck(
    String context,
    String account,
  );
  Future<int> pollVerifierCheck(String context, String account, String id);
  Future<void> endVerifierCheck(String id);
  Future<void> requestManagerAccess(String context, String account);

  /// A manager phone without the account keys reads what another manager
  /// sent it and takes the keys. Nothing opens; the next snapshot shows it.
  Future<void> takeManagerKeys(String context, String account);

  /// Opens the native reviewer, where the owner checks the requesting device,
  /// enters its code and approves or denies. It opens on [request].
  Future<void> reviewManagerRequests(
    String context,
    String account, {
    required String request,
  });
  Future<void> inviteDevice(String context, String account);
  Future<void> showRecoveryKit(String context, String account, String genesis);
  Future<void> showEncryptionRecoveryKey(
    String context,
    String account,
    String genesis,
    String kid,
  );

  /// Leaves [device] viewing agents, and controlling them with [control]:
  /// one signed change, which takes manager access away.
  Future<void> changeDeviceRole(
    String context,
    String account,
    TrustedDevice device, {
    required bool control,
  });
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

  Future<void> retryHostRemoval(String context, String host);
  Future<void> cancelHostRemoval(String context, String host);
  Future<void> dismissHostRemoval(String context, String host);
  Future<void> dismissCustodyNotice(String context, String id);

  /// The owner's own key change: the rotation a removal starts, once they
  /// pass the device's check.
  Future<void> changeAccountKey(String context, String account);

  /// The owner confirmed deleting the [count] rows nobody can seal under
  /// [kid], the current key. Fails when more are found, or some are left.
  Future<void> deleteUnreadableRows(String context, String kid, int count);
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

  /// Every message that waits goes in spite of the text typed in the terminal.
  /// Null when the host didn't answer.
  Future<AnywayResult?> sendAnyway(String context, AgentTarget target);
  Future<CommandResult> stopAgent(
    String context,
    AgentTarget target,
    String lease,
  );
  Future<void> loadEarlier(String context, AgentTarget target);

  /// It answers at once, and the message shows in the conversation's `sending`.
  Future<void> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    List<String> files = const [],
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
    List<AskAnswer>? answers,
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
    String? group,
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
    required List<String> groups,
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
      'groups': groups,
      'markTasks': markTasks,
    });
    return IntegrationAccessReview.fromJson(Map<String, Object?>.from(value!));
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
  Future<IntegrationOverview> reviewIntegrations(
    String context,
    String account,
    String genesis,
  ) async {
    final result = await _invoke<Map>('reviewIntegrations', {
      'context': context,
      'account': account,
      'genesis': genesis,
    });
    return IntegrationOverview.fromJson(Map<String, Object?>.from(result!));
  }

  @override
  Future<AccountGroups> accountGroups(String context, String account) async {
    final data = await _invoke<Map>('accountGroups', {
      'context': context,
      'account': account,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', 'Open the page again.');
    }
    AccountGroup.repoLabels = (data['names'] as Map).cast<String, String>();
    return (
      groups: [
        for (final row in (data['groups'] as List).cast<Map>())
          AccountGroup.fromJson(Map<String, Object?>.from(row)),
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
  Future<void> setAccountGroup(
    String context,
    String account,
    AccountGroup group,
    String reason,
    String revision,
  ) => _invoke<void>('setAccountGroup', {
    'context': context,
    'account': account,
    // The repos go as Git spells them, which is how the group keeps them.
    'group': {
      ...group.toJson(),
      'repos': group.repos.map(AccountGroup.label).toList(),
    },
    'reason': reason,
    'revision': revision,
  });

  @override
  Future<void> removeAccountGroup(
    String context,
    String account,
    String group,
    String reason,
    String revision, {
    required bool moveToGlobal,
  }) => _invoke<void>('removeAccountGroup', {
    'context': context,
    'account': account,
    'id': group,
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
          AccountConnection.fromJson(Map<String, Object?>.from(row))
              .withHostDefaults(data['hostDefaults'] as List? ?? const []),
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
  Future<ScopedItemsAnswer> scopedItems(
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
    return (
      items: [
        for (final row in (data['items'] as List).cast<Map>())
          ScopedItem.fromJson(Map<String, Object?>.from(row)),
      ],
      unfinished: data['unfinished'] == true,
    );
  }

  @override
  Future<void> finishCredentials(String context, String account) =>
      _invoke<void>('finishCredentials', {
        'context': context,
        'account': account,
      });

  @override
  Future<void> startCredentialsOver(String context, String account) =>
      _invoke<void>('startCredentialsOver', {
        'context': context,
        'account': account,
      });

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
  Future<AgentTools> agentTools(String context, String account) async {
    final data = await _invoke<Map>('agentTools', {
      'context': context,
      'account': account,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', ToolRules.reopen);
    }
    return AgentTools.fromJson(Map<String, Object?>.from(data));
  }

  @override
  Future<void> saveAgentTools(
    String context,
    String account,
    List<AgentTool> entries,
    String revision,
  ) => _worded(
    GatewayFailure.toolsRefused,
    (details) => ToolRules.refusal((
      code: '${details['code']}',
      kind: ToolKind.values.asNameMap()[details['kind']],
      index: details['index'] as int?,
    ), entries),
    () => _invoke<void>('saveAgentTools', {
      'context': context,
      'account': account,
      'revision': revision,
      'entries': [for (final entry in entries) entry.toJson()],
    }),
  );

  @override
  Future<McpServers> mcpServers(String context, String account) async {
    final data = await _invoke<Map>('mcpServers', {
      'context': context,
      'account': account,
    });
    if (data == null) {
      throw const GatewayFailure('context_changed', McpRules.reopen);
    }
    return (
      servers: [
        for (final row in (data['servers'] as List).cast<Map>())
          McpServer.fromJson(Map<String, Object?>.from(row)),
      ],
      revision: data['revision'] as String,
    );
  }

  @override
  Future<void> saveMcpServer(
    String context,
    String account,
    McpServer server,
    String revision, {
    List<McpKeyEdit>? keys,
  }) => _mcp('saveMcpServer', {
    'context': context,
    'account': account,
    'revision': revision,
    'server': server.toJson(keys),
  });

  @override
  Future<void> changeMcpKey(
    String context,
    String account,
    McpServer server,
    McpKeyEdit key,
    String revision,
  ) => _mcp('changeMcpKey', {
    'context': context,
    'account': account,
    'revision': revision,
    'ref': server.ref,
    ...key.toJson(),
  });

  @override
  Future<void> deleteMcpServer(
    String context,
    String account,
    McpServer server,
    String revision,
  ) => _mcp('deleteMcpServer', {
    'context': context,
    'account': account,
    'revision': revision,
    'ref': server.ref,
  });

  Future<void> _mcp(String method, Map<String, Object?> args) => _worded(
    GatewayFailure.mcpRefused,
    (details) => McpRules.refusal(mcpRefusal(details)!),
    () => _invoke<void>(method, args),
  );

  /// A refusal by the shared core, in this app's words.
  Future<void> _worded(
    String code,
    String Function(Map details) words,
    Future<void> Function() save,
  ) async {
    try {
      await save();
    } on GatewayFailure catch (failure) {
      if (failure.code != code || failure.details is! Map) rethrow;
      throw GatewayFailure(code, words(failure.details! as Map));
    }
  }

  @override
  Future<PastedServers> readMcpSettings(String text) async {
    final data = (await _invoke<Map>('readMcpSettings', {'text': text}))!;
    return (
      servers: [
        for (final row in (data['servers'] as List).cast<Map>())
          PastedServer.fromJson(Map<String, Object?>.from(row)),
      ],
      refusal: mcpRefusal(data['refusal']),
    );
  }

  @override
  Future<ActivityAnswer> groupActivity(
    String context,
    String account,
    String host,
    String group,
    int after,
  ) async {
    final data = await _invoke<Map>('groupActivity', {
      'context': context,
      'account': account,
      'host': host,
      'group': group,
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
    String reason,
  ) => _invoke<void>('setAutomaticUnlock', {
    'context': context,
    'account': account,
    'host': host,
    'on': on,
    'reason': reason,
  });

  @override
  Future<void> cancelIntegrationChange(String context, int id) =>
      _invoke<void>('cancelIntegrationChange', {'context': context, 'id': id});
  const NativeGateway();
  static const _methods = MethodChannel('build.agora.astation/mobile.v1');
  static const _events = EventChannel('build.agora.astation/workspace.v1');
  static const _progress = EventChannel('build.agora.astation/files.v1');
  static const _talk = EventChannel('build.agora.astation/talk.v1');
  static const _talkAsks = MethodChannel('build.agora.astation/talk-asks.v1');
  static const _session = EventChannel('build.agora.astation/session.v1');
  static const _screen = 'build.agora.astation/screen';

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
        error.details,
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
  Future<void> finishSetup(String context, String account) =>
      _invoke<void>('finishSetup', {'context': context, 'account': account});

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
  Future<void> foldGroups(bool folded) =>
      _invoke<void>('foldGroups', {'folded': folded});
  @override
  Future<String> askAi(String context, AiAsk ask) async =>
      (await _invoke<String>('askAI', {
        'context': context,
        'ask': ask.toJson(),
      }))!;

  @override
  Future<ScheduleDetail> schedule(
    String context,
    String account,
    String host,
    String id,
  ) async => ScheduleDetail.fromJson(
    Map<String, Object?>.from(
      await _invoke<Map<Object?, Object?>>('schedule', {
            'context': context,
            'account': account,
            'host': host,
            'id': id,
          }) ??
          const {},
    ),
  );

  static Map<String, Object?> _times(ScheduleTiming timing) => {
    'every': timing.every.inMilliseconds,
    'length': timing.length.inMilliseconds,
    'firstAt': ?timing.firstAt?.millisecondsSinceEpoch,
  };

  @override
  Future<void> startSchedule(
    String context,
    AgentTarget target,
    String text, {
    required Duration run,
    required ScheduleTiming timing,
  }) => _invoke<void>('saveSchedule', {
    'context': context,
    'account': target.account,
    'host': target.host,
    'target': target.toJson(),
    'text': text,
    'run': run.inMilliseconds,
    'timing': _times(timing),
  });

  @override
  Future<void> changeSchedule(
    String context,
    String account,
    String host,
    Schedule schedule,
    String text, {
    required Duration run,
    ScheduleTiming? timing,
  }) => _invoke<void>('saveSchedule', {
    'context': context,
    'account': account,
    'host': host,
    'id': schedule.id,
    'rev': schedule.rev,
    'text': text,
    'run': run.inMilliseconds,
    if (timing != null) 'timing': _times(timing),
  });

  @override
  Future<void> actOnSchedule(
    String context,
    String account,
    String host,
    Schedule schedule,
    ScheduleAct act,
  ) => _invoke<void>('actOnSchedule', {
    'context': context,
    'account': account,
    'host': host,
    'id': schedule.id,
    'rev': schedule.rev,
    'act': act.wire,
  });

  @override
  Future<TaskCheck> checkTask(
    String context,
    String task, {
    required String language,
    int? everyHours,
  }) async => TaskCheck.fromJson(
    await _invoke<Map<Object?, Object?>>('checkTask', {
      'context': context,
      'task': task,
      'language': language,
      'everyHours': ?everyHours,
    }),
  );
  @override
  Future<void> share(String text) => _invoke<void>('share', {'text': text});
  @override
  Future<bool> speak(
    String text, {
    required String language,
    required double speed,
  }) async => (await _invoke<bool>('speak', {
    'text': text,
    'language': language,
    'speed': speed,
  }))!;
  @override
  Future<void> stopSpeaking() => _invoke<void>('stopSpeaking');
  @override
  Speech get speech => _speech;
  @override
  CommandLink get commands => const NativeCommandLink();
  @override
  Future<String?> earlierFolder() => _folder('earlier');
  static Future<String?> _folder(String name) =>
      _methods.invokeMethod<String>('folder', {'name': name});
  static final _speech = PhoneSpeech(
    folder: () async => (await _folder('speech'))!,
    keepAwake: _keepAwake,
  );
  static final _awakeFor = <Object>{};
  static Future<void> _keepAwake(Object use, bool on) async {
    final before = _awakeFor.isNotEmpty;
    on ? _awakeFor.add(use) : _awakeFor.remove(use);
    if (_awakeFor.isNotEmpty == before) return;
    await _methods.invokeMethod<void>('keepAwake', {'on': !before});
  }

  @override
  Future<void> keepAwake(Object use, bool on) => _keepAwake(use, on);
  @override
  Future<FoundSession?> findSession() async {
    final found = await _invoke<Map>('findSession');
    return found == null
        ? null
        : (
            session: found['session'] as String,
            voiceAI: found['voiceAI'] as bool,
            people: found['people'] as int,
          );
  }

  @override
  Future<void> endFoundSession(String session) =>
      _invoke<void>('endFoundSession', {'session': session});
  @override
  Future<String?> sessionName() => _invoke<String>('sessionName');
  @override
  Future<void> startSession(int id, SessionDoor door, {required bool muted}) =>
      _invoke<void>('startSession', {
        'id': id,
        'door': door.toJson(),
        'muted': muted,
      });
  @override
  Stream<SessionState> get session => _session.receiveBroadcastStream().map(
    (event) => SessionState.fromJson(_row(event)),
  );
  @override
  Future<void> inSession(int id, SessionAct act) =>
      _invoke<void>(act.method, {'id': id, ...act.fields});
  @override
  Widget sessionScreen(int person) => switch (defaultTargetPlatform) {
    TargetPlatform.iOS => UiKitView(
      key: ValueKey(person),
      viewType: _screen,
      creationParams: person,
      creationParamsCodec: const StandardMessageCodec(),
    ),
    _ => AndroidView(
      key: ValueKey(person),
      viewType: _screen,
      creationParams: person,
      creationParamsCodec: const StandardMessageCodec(),
    ),
  };
  @override
  Future<void> savePicture(String name, Uint8List picture) =>
      _invoke<void>('savePicture', {'name': name, 'bytes': picture});

  @override
  Future<String?> talkRepo(String host, String folder) =>
      _invoke<String>('talkRepo', {'host': host, 'folder': folder});
  @override
  Future<bool> offersTalk(String context) async =>
      await _invoke<bool>('offersTalk', {'context': context}) == true;
  @override
  Future<void> startTalk(
    String context,
    int id,
    AgentTarget target,
    TalkAbout about, {
    required List<TalkAgent> agents,
    required TalkAsks asks,
    required String language,
  }) {
    _talkAsks.setMethodCallHandler((call) async {
      final asked = _row(call.arguments);
      final target = AgentTarget.fromJson(_row(asked['target']));
      try {
        switch (call.method) {
          case 'see':
            return await asks.canvas(target).see();
          case 'draw':
            asks.canvas(target).draw(asked['changes']! as String);
          case 'finish':
            final (:drawn, :out) = asks.canvas(target).finish();
            return [drawn, out];
          case 'files':
            return await asks.canvas(target).files();
          case 'open':
            final about = await asks.open(
              target,
              allowed: asked['allowed'] == true,
            );
            return about == null ? null : _about(about);
        }
      } on GatewayFailure catch (failure) {
        throw PlatformException(code: failure.code, message: failure.message);
      }
    });
    return _invoke<void>('startTalk', {
      'context': context,
      'id': id,
      'target': target.toJson(),
      'about': _about(about),
      'agents': _agents(agents),
      'language': language,
    });
  }

  static Map<String, String> _about(TalkAbout about) => {
    'agent': about.agent,
    'chat': about.chat,
    'repo': about.repo,
    'host': about.host,
  };
  static List<Map<String, Object?>> _agents(List<TalkAgent> agents) => [
    for (final agent in agents)
      {
        'target': agent.target.toJson(),
        'chat': agent.chat,
        'about': agent.about,
      },
  ];

  @override
  Stream<TalkState> get talk => _talk.receiveBroadcastStream().map(
    (event) => TalkState.fromJson(_row(event)),
  );
  @override
  Future<void> tellTalkAgents(List<TalkAgent> agents) =>
      _invoke<void>('tellTalkAgents', {'agents': _agents(agents)});
  @override
  Future<void> switchTalk(AgentTarget target) =>
      _invoke<void>('switchTalk', {'target': target.toJson()});
  @override
  Future<void> allowTalkChat(bool allowed) =>
      _invoke<void>('allowTalkChat', {'allowed': allowed});
  @override
  Future<void> rememberTalk(List<TalkRound> rounds) => _invoke<void>(
    'rememberTalk',
    {
      'rounds': [
        for (final round in rounds) {'user': round.user, 'voice': round.voice},
      ],
    },
  );
  @override
  Future<void> muteTalk(bool muted) =>
      _invoke<void>('muteTalk', {'muted': muted});
  @override
  Future<void> endTalk() => _invoke<void>('endTalk');
  @override
  Future<void> sendTalkCard() => _invoke<void>('sendTalkCard');
  @override
  Future<void> editTalkCard([String? text]) =>
      _invoke<void>('editTalkCard', {'text': ?text});
  @override
  Future<void> dropTalkCard() => _invoke<void>('dropTalkCard');
  @override
  Future<void> useTalkCanvas() => _invoke<void>('useTalkCanvas');
  @override
  Future<void> leaveOutTalkCanvas() => _invoke<void>('leaveOutTalkCanvas');
  @override
  Future<void> addTalkPeople() => _invoke<void>('addTalkPeople');
  @override
  Future<void> turnTalkLinkOff() => _invoke<void>('turnTalkLinkOff');
  @override
  Future<void> takeOutOfTalk(int person) =>
      _invoke<void>('takeOutOfTalk', {'person': person});
  @override
  Future<void> hearInTalk(int? person) =>
      _invoke<void>('hearInTalk', {'person': person});
  @override
  Future<void> refuseTalkWish(int person) =>
      _invoke<void>('refuseTalkWish', {'person': person});
  @override
  Future<void> shareTalkScreen() => _invoke<void>('shareTalkScreen');
  @override
  Future<void> stopTalkScreen() => _invoke<void>('stopTalkScreen');
  @override
  Future<void> drawTogether() => _invoke<void>('drawTogether');
  @override
  Future<void> drawAlone() => _invoke<void>('drawAlone');
  @override
  Future<void> bringVoiceAIBack() => _invoke<void>('bringVoiceAIBack');
  @override
  CanvasWire canvasWire() => _CanvasLine();
  static Map<String, Object?> _row(Object? row) =>
      Map<String, Object?>.from(row! as Map);
  @override
  Future<List<PickedFile>> pickFiles(String context, FileSource source) =>
      _files('pickFiles', {'context': context, 'source': source.name});

  @override
  Future<PickedFile> addFile(
    String context,
    String name,
    Uint8List bytes,
  ) async =>
      (await _files('addFile', {
        'context': context,
        'name': name,
        'bytes': bytes,
      })).firstOrNull ??
      (throw const GatewayFailure('context_changed', 'Open the chat again.'));

  Future<List<PickedFile>> _files(
    String method,
    Map<String, Object?> arguments,
  ) async => [
    for (final row in (await _invoke<List>(method, arguments))!.map(_row))
      if (row['refusal'] case final String refusal)
        (file: null, refusal: refusal)
      else
        (file: ChatFile.fromJson(row), refusal: null),
  ];
  @override
  Future<bool> canPasteFiles() async =>
      await _invoke<bool>('canPasteFiles') == true;
  @override
  Future<void> dropFiles(List<String> ids) =>
      _invoke<void>('dropFiles', {'ids': ids});
  @override
  Future<String?> openFile(String id) =>
      _invoke<String>('openFile', {'id': id});
  @override
  Future<FileOutcome> getFile(AgentTarget target, ChatFile file) async {
    final outcome = await _invoke<String>('getFile', {
      'target': target.toJson(),
      'file': file.toJson(),
    });
    return FileOutcome.values.byName(outcome!);
  }

  @override
  Future<void> stopFile() => _invoke<void>('stopFile');
  @override
  Future<({String text, List<ChatFile> files})?> cancelFiles(
    String requestId,
  ) async {
    final back = await _invoke<Map>('cancelFiles', {'requestId': requestId});
    return back == null
        ? null
        : (
            text: back['text'] as String,
            files: [
              for (final row in back['files'] as List)
                ChatFile.fromJson(_row(row)),
            ],
          );
  }

  @override
  Future<void> retryFiles(String requestId, {bool takeover = false}) =>
      _invoke<void>('retryFiles', {
        'requestId': requestId,
        'takeover': takeover,
      });
  static final _fileRows = _progress.receiveBroadcastStream().map(_row);
  @override
  Stream<FileProgress> get fileProgress => _fileRows
      .where((row) => row.containsKey('requestId'))
      .map(
        (row) => (
          requestId: row['requestId'] as String,
          sent: row['sent'] as int,
          total: row['total'] as int,
        ),
      );
  @override
  Stream<({String id, int percent})> get comingFile => _fileRows
      .where((row) => row.containsKey('fileId'))
      .map(
        (row) => (id: row['fileId'] as String, percent: row['percent'] as int),
      );
  @override
  Future<String> sendTask(
    String context,
    AgentTarget target,
    String text, {
    required Duration deadline,
  }) async {
    final reply = await _invoke<Map<Object?, Object?>>('sendTask', {
      'context': context,
      'target': target.toJson(),
      'text': text,
      'deadline': deadline.inMilliseconds,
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
  Future<void> removeTask(String context, AgentTarget target, String taskId) =>
      _invoke<void>('removeTask', {
        'context': context,
        'target': target.toJson(),
        'taskId': taskId,
      });
  @override
  Future<String?> pairHost(String context) =>
      _invoke<String>('pairHost', {'context': context});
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
    required String request,
  }) => _invoke<void>('reviewManagerRequests', {
    'context': context,
    'account': account,
    'request': request,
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
    TrustedDevice device, {
    required bool control,
  }) => _invoke<void>('changeDeviceRole', {
    'context': context,
    'account': account,
    'genesis': device.genesis,
    'head': device.head,
    'device': device.device,
    'allow': control,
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
  Future<void> deleteUnreadableRows(String context, String kid, int count) =>
      _invoke<void>('deleteUnreadableRows', {
        'context': context,
        'kid': kid,
        'count': count,
      });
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
  Future<void> sendPrompt(
    String context,
    AgentTarget target,
    String text, {
    List<String> files = const [],
  }) => _invoke<void>('sendPrompt', {
    ..._target(context, target),
    'text': text,
    if (files.isNotEmpty) 'files': files,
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
  Future<AnywayResult?> sendAnyway(String context, AgentTarget target) async =>
      switch (await _invoke<String>('sendAnyway', {
        'context': context,
        'target': target.toJson(),
      })) {
        final result? => AnywayResult.values.byName(result),
        null => null,
      };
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
    List<AskAnswer>? answers,
  }) => _command('answerApproval', {
    ..._target(context, request.target),
    'approvalId': request.id,
    'reviewId': request.reviewId,
    'decision': decision,
    'ruleId': ?ruleId,
    'message': ?message,
    if (answers != null)
      'answers': [
        for (final (:options, :words) in answers)
          {'options': options, if (words.isNotEmpty) 'text': words},
      ],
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
    String? group,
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
    'group': ?group,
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
}

/// The phone's native side logs in to Agora's Signaling and encrypts.
class _CanvasLine extends CanvasWire {
  _CanvasLine() {
    _channel.setMethodCallHandler((call) async {
      final told = call.arguments as Map;
      // An old line may still hear something.
      if (told['id'] != _id) return;
      switch (call.method) {
        case 'heard':
          heard(told['uid'] as int, told['message'] as Uint8List);
        case 'isIn':
          isIn();
        case 'failed':
          failed();
        case 'refused':
          refused(told['refused'] == true);
      }
    });
  }

  static const _channel = MethodChannel('build.agora.astation/canvas.v1');
  static int _newest = 0;
  final int _id = ++_newest;

  void _tell(String what, [Map<String, Object?> more = const {}]) => unawaited(
    _channel.invokeMethod<void>(what, {...more, 'id': _id}).catchError((_) {}),
  );

  @override
  void join(CanvasPlace place) => _tell('join', {
    'appId': place.appId,
    'uid': place.uid,
    'channel': place.channel,
    'key': place.key,
    'token': place.token,
  });
  @override
  void renew(String token) => _tell('renew', {'token': token});
  @override
  void send(Uint8List message) => _tell('send', {'message': message});
  @override
  void leave() => _tell('leave');
}
