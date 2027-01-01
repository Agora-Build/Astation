import 'package:astation_mobile/src/models.dart';
import 'package:astation_mobile/src/talk.dart';
import 'package:flutter_test/flutter_test.dart';

import 'preview_gateway.dart';

/// The time of the chat's newest message in [talked], 8:48 AM.
final knownUpTo = DateTime(2026, 12, 30, 8, 48);

/// With its name under it, or behind a long press where the room is low.
Finder roundButton(String name) => find.byWidgetPredicate(
  (widget) => widget is RoundButton && widget.label == name,
  description: 'round button "$name"',
);

/// The words of the design.
const talked = [
  TalkEntry(0, TalkEntryKind.voice, '早。想聊什么？'),
  TalkEntry(1, TalkEntryKind.user, 'CI 为什么每次都这么慢？'),
  TalkEntry(
    2,
    TalkEntryKind.voice,
    '每次都从头下载 Rust 的依赖，要一分多钟。Claude 建议先按 Cargo.lock 缓存。',
  ),
  TalkEntry(3, TalkEntryKind.user, 'Did it ever test a restore from backup?'),
  TalkEntry(
    4,
    TalkEntryKind.asked,
    'Asked Claude: “Was a restore from backup ever tested?”',
  ),
  TalkEntry(
    5,
    TalkEntryKind.news,
    'Claude answered: Not yet. The backup works, a restore was never tried.',
  ),
  TalkEntry(
    6,
    TalkEntryKind.voice,
    'Not yet. The backup works, but a restore was never tried.',
  ),
  TalkEntry(7, TalkEntryKind.user, '那先测恢复，缓存放到后面。'),
];

const work =
    'Before the CI cache, test a full restore from the pgbackrest backup into '
    'a scratch database. Report how long it takes. Don’t touch production.';

TalkEntry card(
  TalkCardState state, {
  int id = 8,
  String text = work,
  String? note,
  String? problem,
  String? agent,
}) => TalkEntry(
  id,
  TalkEntryKind.card,
  text,
  card: state,
  note: note,
  problem: problem,
  agent: agent,
);

const mina = (id: 1401, name: 'Mina'), tom = (id: 1301, name: 'Tom');
const link = 'https://agora.build/stoa/j/q8ZtV4mKx7pR2wYb';
const invite = TalkEntry(2, TalkEntryKind.invite, '', link: link);

/// The words of the design with Mina and Tom.
final together = [
  const TalkEntry(0, TalkEntryKind.news, 'Mina and Tom joined'),
  const TalkEntry(
    1,
    TalkEntryKind.guest,
    'Why does the sign-in page show a red message on the Xiaomi?',
    name: 'Mina',
  ),
  const TalkEntry(
    2,
    TalkEntryKind.voice,
    'It asks for a permission that Portal doesn’t give to phones yet. Claude '
    'found that this morning.',
  ),
  const TalkEntry(
    3,
    TalkEntryKind.guest,
    'Can Claude move that message under the button? It’s easy to miss.',
    name: 'Tom',
  ),
  const TalkEntry(
    4,
    TalkEntryKind.voice,
    'I wrote it down. You decide whether it goes to Claude.',
  ),
  card(
    TalkCardState.open,
    id: 5,
    text:
        'Move the red message on the sign-in page under the button. Tell me '
        'when it is done.',
    note: 'Tom asked for it. Only you can send it.',
  ),
];

extension NativeTalk on PreviewGateway {
  /// What the phone's native side says of the newest discussion.
  void tell({
    TalkPhase phase = TalkPhase.on,
    TalkActivity activity = TalkActivity.listening,
    String why = '',
    List<TalkEntry> entries = talked,
    List<TalkGuest> people = const [],
    bool? inRoom,
    TalkVoiceAI voiceAI = TalkVoiceAI.here,
    String voiceAIWhy = '',
    int? hears,
    bool isChanging = false,
    bool sharesScreen = false,
    String? screenTrouble,
    CanvasPlace? canvas,
    bool startsCanvas = false,
    String? canvasTrouble,
    DateTime? startedAt,
    AgentTarget? target,
    String? firstAgent,
    int remembers = 0,
  }) => talkStates.add(
    TalkState(
      id: talks.last.id,
      phase: phase,
      activity: activity,
      why: why,
      muted: activity == TalkActivity.muted,
      people: people,
      inRoom: inRoom ?? people.isNotEmpty,
      voiceAI: voiceAI,
      voiceAIWhy: voiceAIWhy,
      hears: hears,
      isChanging: isChanging,
      sharesScreen: sharesScreen,
      screenTrouble: screenTrouble,
      canvas: canvas,
      startsCanvas: startsCanvas,
      canvasTrouble: canvasTrouble,
      startedAt: phase == TalkPhase.starting
          ? null
          : startedAt ?? DateTime.now(),
      knownUpTo: knownUpTo,
      entries: entries,
      target: target,
      firstAgent: firstAgent,
      remembers: remembers,
    ),
  );
}
