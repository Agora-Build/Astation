import 'dart:math';

import 'package:flutter/foundation.dart';

import 'models.dart';

/// A discussion as it is kept: when it was, and the lines of its panel.
@immutable
class KeptTalk {
  KeptTalk(this.startedAt, this.length, this.lines)
    : rounds = _roundsOf(startedAt, length, lines);

  /// What is kept of [state], the discussion with [agent], or null while the
  /// owner said nothing. Not its troubles and questions, nor a message that
  /// wasn't sent.
  static KeptTalk? of(TalkState state, String agent, DateTime now) {
    final startedAt = state.startedAt;
    if (startedAt == null) return null;
    final talk = KeptTalk(startedAt, now.difference(startedAt), [
      for (final entry in state.entries)
        ?switch (entry.kind) {
          TalkEntryKind.user ||
          TalkEntryKind.guest ||
          TalkEntryKind.voice when entry.text.trim().isEmpty => null,
          TalkEntryKind.user ||
          TalkEntryKind.guest ||
          TalkEntryKind.voice ||
          TalkEntryKind.asked ||
          TalkEntryKind.news => entry,
          TalkEntryKind.card =>
            entry.card == TalkCardState.sent
                ? TalkEntry(
                    entry.id,
                    entry.kind,
                    entry.text,
                    card: entry.card,
                    hasCanvas: entry.hasCanvas,
                    agent: entry.agent ?? agent,
                  )
                : null,
          TalkEntryKind.drawing => entry.drawing!.isDone ? entry : null,
          TalkEntryKind.switched => TalkEntry(
            entry.id,
            entry.kind,
            '',
            chat: entry.chat,
          ),
          TalkEntryKind.trouble ||
          TalkEntryKind.allow ||
          TalkEntryKind.wish ||
          TalkEntryKind.invite => null,
        },
    ]);
    return talk.lines.any((line) => line.kind == TalkEntryKind.user)
        ? talk
        : null;
  }

  final DateTime startedAt;
  final Duration length;
  final List<TalkEntry> lines;
  final List<KeptRound> rounds;

  factory KeptTalk.fromJson(Map<String, Object?> json) => KeptTalk(
    DateTime.fromMillisecondsSinceEpoch(json['startedAt']! as int),
    Duration(seconds: json['seconds']! as int),
    [
      for (final line in json['lines']! as List)
        TalkEntry.fromJson(Map<String, Object?>.from(line as Map)),
    ],
  );
  Map<String, Object?> toJson() => {
    'startedAt': startedAt.millisecondsSinceEpoch,
    'seconds': length.inSeconds,
    'lines': [for (final line in lines) line.toJson()],
  };

  /// The words of the owner or a guest begin one, unless the voice AI hasn't
  /// answered yet.
  static List<KeptRound> _roundsOf(
    DateTime startedAt,
    Duration length,
    List<TalkEntry> lines,
  ) {
    final rounds = <List<TalkEntry>>[];
    // What stands before the first of them shows with the first round.
    final before = <TalkEntry>[];
    var isAnswered = true;
    for (final line in lines) {
      if (isAnswered &&
          (line.kind == TalkEntryKind.user ||
              line.kind == TalkEntryKind.guest)) {
        rounds.add([]);
        isAnswered = false;
      }
      if (line.kind == TalkEntryKind.voice) isAnswered = true;
      (rounds.lastOrNull ?? before).add(line);
    }
    return [
      for (final (i, round) in rounds.indexed)
        KeptRound(startedAt, length, round, i == 0 ? before : const []),
    ];
  }
}

/// A round of an earlier discussion.
class KeptRound {
  KeptRound(this.startedAt, this.length, List<TalkEntry> own, this.before)
    : lines = [...before, ...own],
      said = (
        user: [
          for (final line in own)
            if (line.kind == TalkEntryKind.user)
              line.text
            else if (line.kind == TalkEntryKind.guest)
              '${line.name}: ${line.text}',
        ].join('\n'),
        voice: [
          for (final line in own)
            if (line.kind == TalkEntryKind.voice) line.text,
        ].join('\n'),
      );

  /// Those of its discussion.
  final DateTime startedAt;
  final Duration length;

  /// What the voice AI said before anybody's first words.
  final List<TalkEntry> before;
  final List<TalkEntry> lines;

  /// What the voice AI hears of it.
  final TalkRound said;
}

/// The rounds of a chat's earlier discussions, the newest ten first.
class LoadedRounds {
  LoadedRounds(Iterable<KeptTalk> talks)
    : _all = [for (final talk in talks) ...talk.rounds] {
    more();
  }
  final List<KeptRound> _all;
  int _count = 0;

  /// Oldest first.
  List<KeptRound> get rounds => _all.sublist(_all.length - _count);
  bool get isAll => _count == _all.length;

  /// Ten older ones.
  void more() => _count = min(_count + 10, _all.length);
}
