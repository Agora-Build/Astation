import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'canvas.dart';
import 'earlier_talks.dart';
import 'gateway.dart';
import 'models.dart';

enum WrittenBy { you, agent, other }

/// One of the owner's messages, or a link.
class Kept {
  Kept._(this._chat, this.text, this.at, this.by, this._used, [this.about]);
  final _Chat _chat;
  final String text;
  final DateTime at;
  final WrittenBy by;

  /// What the message said a link is.
  String? about;

  /// When the owner last used it, or its time. Of too many, the ones not used
  /// for the longest time go.
  DateTime _used;
  String get chat => _chat.name;
}

/// Astation's own commands. Everything else with a slash is the agent's.
enum ChatCommand {
  history('/history', 'Your messages'),
  links('/links', 'Links in this chat');

  const ChatCommand(this.name, this.about);
  final String name, about;

  /// The command [text] is, and nothing besides. A space before it makes it a
  /// message.
  static ChatCommand? of(String text) =>
      values.where((command) => command.name == text.trimRight()).firstOrNull;

  /// Those that fit what is typed so far.
  static List<ChatCommand> starting(String text) =>
      RegExp(r'^/\w*$').hasMatch(text)
      ? [
          for (final command in values)
            if (command.name.startsWith(text)) command,
        ]
      : const [];

  /// Two slashes are a command of the agent's own: `//links` is its `/links`.
  static String forAgent(String text) =>
      RegExp(r'^//[A-Za-z][\w:-]*(?=\s|$)').hasMatch(text)
      ? text.substring(1)
      : text;

  /// What was sent, as one types it.
  static String asTyped(String sent) => of(sent) == null ? sent : '/$sent';
}

/// The web addresses in [text]. One that may still be half [written] at the
/// end is left out.
List<String> linksIn(String text, {bool written = true}) =>
    describedLinksIn(text, written: written).keys.toList();

/// The same, each with the words that say what it is.
Map<String, String?> describedLinksIn(String text, {bool written = true}) {
  final links = <String, String?>{};
  final matches = _link.allMatches(text).toList();
  for (final (index, match) in matches.indexed) {
    if (!written && match.end == text.length) continue;
    if (_userPart.hasMatch(text.substring(match.end))) continue;
    var url = match[0]!;
    while (_after.hasMatch(url) ||
        url.endsWith(')') &&
            ')'.allMatches(url).length > '('.allMatches(url).length) {
      url = url.substring(0, url.length - 1);
    }
    final about = _aboutLink(
      text,
      match.start,
      match.start + url.length,
      last: index > 0 ? matches[index - 1].end : 0,
      next: index + 1 < matches.length ? matches[index + 1].start : text.length,
    );
    links[url] ??= about;
  }
  return links;
}

/// The link's own text in Markdown, or else the words before it on its line,
/// after it, or on the line above. [last] is where the link before it ends,
/// [next] where the one after it starts. The Mac has the same rules.
String? _aboutLink(
  String text,
  int start,
  int end, {
  required int last,
  required int next,
}) {
  final line = text.lastIndexOf('\n', start) + 1;
  final before = text.substring(max(line, last), start);
  final label = _label.firstMatch(before)?[1];
  if (label != null && !label.contains('://')) {
    if (_checked(label.replaceAll(_signs, '')) case final words?) return words;
  }
  if (_checked(_clean(before)) case final words?) return words;
  final lineEnd = switch (text.indexOf('\n', end)) {
    -1 => text.length,
    final at => at,
  };
  if (next >= lineEnd) {
    final said = _said.firstMatch(text.substring(end, lineEnd))?[1];
    if (said != null) {
      if (_checked(_clean(said, after: true)) case final words?) return words;
    }
  }
  final written = line == 0 ? -1 : text.lastIndexOf(RegExp(r'\S'), line - 1);
  if (written < 0) return null;
  final above = text.substring(
    text.lastIndexOf('\n', written) + 1,
    written + 1,
  );
  return above.length > 100 ||
          above.contains('://') ||
          _sentenceEnd.hasMatch(above)
      ? null
      : _checked(_clean(above));
}

/// Without Markdown's signs, of a table only the nearest cell, and of several
/// sentences only the nearest.
String _clean(String text, {bool after = false}) {
  final cells = text
      .replaceAll(_signs, '')
      .split('|')
      .where((cell) => cell.trim().isNotEmpty);
  if (cells.isEmpty) return '';
  var words = _trimmed(
    (after ? cells.first : cells.last).replaceFirst(_marker, ''),
  );
  words = _trimmed(words.replaceFirst(after ? _afterFirst : _untilLast, ''));
  while (true) {
    final short = _trimmed(words.replaceFirst(_filler, ''));
    if (short == words) return words;
    words = short;
  }
}

String _trimmed(String text) {
  var words = text
      .replaceFirst(RegExp(r'^[\s)\]}>,.;:·、，：–—-]+'), '')
      .replaceFirst(RegExp(r'[\s(\[{<,.;:·、，：（–—-]+$'), '');
  while (words.endsWith(')') && !words.contains('(')) {
    words = words.substring(0, words.length - 1);
  }
  return words;
}

String? _checked(String words) => _written.hasMatch(words)
    ? String.fromCharCodes(
        words.replaceAll(RegExp(r'\s+'), ' ').trim().runes.take(200),
      )
    : null;

final _signs = RegExp(r'\*+|`+|__|~~');
final _label = RegExp(r'\[([^\[\]]+)\]\(<?$');
final _said = RegExp(r'^[)>\]*_`]*\s*[-–—:(|（：]\s*(.+)');
final _sentenceEnd = RegExp(r'[.!?。！？]$');
final _untilLast = RegExp(r'^.*(?:[.!?]\s+|[。！？]\s*)');
final _afterFirst = RegExp(r'(?:[.!?](?:\s|$)|[。！？]).*$');
final _marker = RegExp(r'^\s*(?:(?:[-+•>]|#{1,6}|\d+[.)]|\[[ xX]\])\s+)*');
final _filler = RegExp(
  r'(?:^|\s)(?:see|look|check|open|visit|here|this|is|are|at|via|on|and|or|link|url)$',
  caseSensitive: false,
);
final _written = RegExp(r'[\p{L}\p{N}]', unicode: true);

final _link = RegExp(
  r'https?://[A-Za-z0-9][A-Za-z0-9.-]*(?::\d+)?'
  r"(?:[/?#][A-Za-z0-9\-._~:/?#@!$&'()*+,;=%]*)?",
);
final _userPart = RegExp(r'^:?[^\s/]*@');
final _after = RegExp(r"[.,;:!?'*_~]$");

/// Going through one's last messages in the box.
class EarlierWalk {
  EarlierWalk(this.messages);

  /// Newest first.
  final List<Kept> messages;
  int at = -1;
  bool get isAtEnd => at + 1 == messages.length;
  String get text => ChatCommand.asTyped(messages[at].text);
}

/// The owner's messages, the links, what is typed in the box, the canvas and
/// the discussions of every chat, kept only on this phone.
class Earlier extends ChangeNotifier {
  Earlier(this._folder, {this.now = DateTime.now});
  final DateTime Function() now;

  /// Where they are kept, out of backups. Null keeps them only in memory.
  final Future<String?> Function() _folder;

  static const kept = 500, keptTalks = 50;
  // The box takes no more.
  static const _longest = 32768;

  Directory? _account;
  String? _owner;
  bool _disposed = false;
  Future<void> _ready = Future.value();
  final _chats = <String, _Chat>{};

  /// By the name of the chat's file. Empty where the box was emptied.
  final _typed = <String, String>{};

  /// The repos the voice AI may hear of, as the owner allowed on this phone.
  final _talkRepos = <String>{};

  /// The language the owner last translated into, for every chat.
  String? _translateTo;

  /// What the owner wants above the message box, in every chat.
  final _rewrites = {AiAction.polish};

  /// Switched since the start: newer than what was saved.
  final _switched = <AiAction>{};

  /// Null until the owner switched it. Not one of [_rewrites]: a list saved
  /// before this was there would switch it off.
  bool? _checksTasks;

  /// The ended schedules deleted on this phone, by host: it still lists them.
  final _deletedSchedules = <String, Set<String>>{};

  /// The messages no host has yet, as [_typed].
  Map<String, String> _underway = const {};
  Timer? _typing;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    saveTyped();
    _disposed = true;
    super.dispose();
  }

  static String _hash(String text) =>
      sha256.convert(utf8.encode(text)).toString().substring(0, 32);
  static String _key(AgentTarget target) =>
      _hash('${target.host}\n${target.session}');

  _Chat _chat(AgentTarget target) => _at(_key(target));
  _Chat _at(String key) =>
      _chats.putIfAbsent(key, () => _Chat(key, _saveSoon, now));

  /// Another account's are deleted.
  void open(String owner) {
    if (owner == _owner) return;
    _owner = owner;
    _forget();
    _ready = _ready.then((_) => _open(owner));
    notifyListeners();
  }

  Future<void> _open(String owner) async {
    try {
      final folder = await _folder();
      if (folder == null || owner != _owner) return;
      final own = Directory('$folder/${_hash(owner)}');
      await for (final other in Directory(folder).list()) {
        if (other.path != own.path) await other.delete(recursive: true);
      }
      _account = await own.create();
      if (await _saved(_talks) case final List repos when owner == _owner) {
        _talkRepos.addAll(repos.whereType());
      }
      if (await _saved(_translation) case final String tag
          when owner == _owner) {
        _translateTo ??= tag;
      }
      if (await _saved(_shown) case final List names when owner == _owner) {
        for (final it in AiAction.values) {
          if (_switched.contains(it)) continue;
          names.contains(it.name) ? _rewrites.add(it) : _rewrites.remove(it);
        }
        notifyListeners();
      }
      if (await _saved(_checked) case final bool on when owner == _owner) {
        _checksTasks ??= on;
        notifyListeners();
      }
      if (await _saved(_deleted) case final Map hosts when owner == _owner) {
        for (final MapEntry(:key, :value) in hosts.entries) {
          if (value is! List) continue;
          (_deletedSchedules['$key'] ??= {}).addAll(value.whereType());
        }
        notifyListeners();
      }
      if (await _saved(_drafts) case final Map drafts when owner == _owner) {
        for (final MapEntry(:key, :value) in drafts.entries) {
          // What was typed meanwhile is newer.
          if (value is String) _typed.putIfAbsent('$key', () => value);
        }
      }
    } on Exception catch (_) {}
  }

  Future<Object?> _saved(String name) async {
    final file = File('${_account?.path}/$name');
    return await file.exists() ? jsonDecode(await file.readAsString()) : null;
  }

  void _forget() {
    _account = null;
    _chats.clear();
    _typed.clear();
    _talkRepos.clear();
    _translateTo = null;
    _rewrites
      ..clear()
      ..add(AiAction.polish);
    _switched.clear();
    _checksTasks = null;
    _deletedSchedules.clear();
    _underway = const {};
    _typing?.cancel();
    _typing = null;
  }

  /// Signing out leaves nothing behind.
  Future<void> clear() {
    _owner = null;
    _forget();
    notifyListeners();
    return _ready = _ready.then((_) async {
      try {
        final folder = await _folder();
        if (folder == null) return;
        await for (final old in Directory(folder).list()) {
          await old.delete(recursive: true);
        }
      } on Exception catch (_) {}
    });
  }

  static const _drafts = 'drafts', _talks = 'talks', _translation = 'translate';
  static const _shown = 'rewrites',
      _checked = 'task-check',
      _drawn = 'canvas',
      _said = 'discussions',
      _deleted = 'deleted-schedules';

  Future<bool> mayTalkAbout(String repo) async {
    await _ready;
    return _talkRepos.contains(repo);
  }

  void allowTalkAbout(String repo) {
    if (!_talkRepos.add(repo)) return;
    _keep(_talks, () => _talkRepos.toList());
  }

  String? get translateTo => _translateTo;
  set translateTo(String? tag) {
    _translateTo = tag;
    _keep(_translation, () => _translateTo);
  }

  bool shows(AiAction rewrite) => _rewrites.contains(rewrite);
  void show(AiAction rewrite, bool on) {
    on ? _rewrites.add(rewrite) : _rewrites.remove(rewrite);
    _switched.add(rewrite);
    _keep(_shown, () => [for (final shown in _rewrites) shown.name]);
    notifyListeners();
  }

  /// Whether the Station's AI reads a task before it is sent.
  bool get checksTasks => _checksTasks ?? true;
  set checksTasks(bool on) {
    _checksTasks = on;
    _keep(_checked, () => _checksTasks);
    notifyListeners();
  }

  void _keep(String name, Object? Function() content) {
    _ready = _ready.then((_) async {
      final account = _account;
      if (account == null) return;
      try {
        await _write('${account.path}/$name', content());
      } on Exception catch (_) {}
    });
  }

  static String _scheduleKey(String host, String id) =>
      _hash('$host\nschedule\n$id');

  /// What the owner typed in the form of a schedule and didn't send.
  String typedSchedule(String host, String id) =>
      _typed[_scheduleKey(host, id)] ?? '';
  void typeSchedule(String host, String id, String text) {
    final key = _scheduleKey(host, id);
    if ((_typed[key] ?? '') == text) return;
    _typed[key] = text;
    _saveSoon();
  }

  bool deletedSchedule(String host, String id) =>
      _deletedSchedules[host]?.contains(id) ?? false;
  void deleteSchedule(String host, String id) {
    if (!(_deletedSchedules[host] ??= {}).add(id)) return;
    _keepDeletedSchedules();
  }

  /// [host] lists only these [ids]: of any other, nothing needs to be kept.
  void listedSchedules(String host, Set<String> ids) {
    final deleted = _deletedSchedules[host];
    if (deleted == null || ids.containsAll(deleted)) return;
    deleted.retainAll(ids);
    _keepDeletedSchedules();
  }

  void _keepDeletedSchedules() => _keep(
    _deleted,
    () => {
      for (final MapEntry(:key, :value) in _deletedSchedules.entries)
        if (value.isNotEmpty) key: value.toList(),
    },
  );

  /// What the owner typed in the chat's box and didn't send.
  String typed(AgentTarget target) => _typed[_key(target)] ?? '';

  /// It is written half a second after the last change.
  void type(AgentTarget target, String text) {
    final key = _key(target);
    if (_typed[key] == text) return;
    _typed[key] = text;
    _saveSoon();
  }

  /// The chat's canvas, once the chat is [read]. It is written with what is
  /// typed.
  ChatCanvas canvas(AgentTarget target) => _chat(target).canvas;

  /// The chat's discussions, oldest first, once the chat is [read].
  List<KeptTalk> talks(AgentTarget target) => [..._chat(target).talks];

  /// Keeps [talk] as it is now, under each of the [chats] it was about.
  void keepTalk(Iterable<AgentTarget> chats, KeptTalk talk) {
    for (final chat in chats.map(_chat)) {
      chat.keepTalk(talk);
      _ready = _ready.then((_) async {
        await _read(chat);
        final file = _file(chat, _said);
        if (file == null) return;
        try {
          await _write(file.path, [
            for (final talk in chat.talks) talk.toJson(),
          ]);
        } on Exception catch (_) {}
      });
    }
  }

  /// The host no longer has the chat.
  void ended(AgentTarget target) {
    final chat = _chat(target);
    if (_typed[chat.key] == '' && chat.canvas.isBlank) return;
    type(target, '');
    chat.canvas.reset();
    _ready = _ready.then((_) => _delete(_file(chat, _drawn)));
  }

  /// The messages no host has yet. After a crash they are in the box again,
  /// before what was typed since.
  set underway(Map<AgentTarget, String> texts) {
    final next = {
      for (final MapEntry(:key, :value) in texts.entries) _key(key): value,
    };
    if (mapEquals(next, _underway)) return;
    _underway = next;
    _saveSoon();
  }

  void _saveSoon() {
    _typing?.cancel();
    _typing = Timer(const Duration(milliseconds: 500), saveTyped);
  }

  /// Writes it now, if anything changed.
  void saveTyped() {
    if (_typing == null) return;
    _typing!.cancel();
    _typing = null;
    _ready = _ready.then((_) async {
      final account = _account;
      if (account == null) return;
      try {
        await _write('${account.path}/$_drafts', {
          for (final MapEntry(:key, :value) in _typed.entries)
            if (value.trim().isNotEmpty) key: value,
          for (final MapEntry(:key, :value) in _underway.entries)
            key: [
              value,
              ?_typed[key],
            ].where((text) => text.isNotEmpty).join('\n'),
        });
      } on Exception catch (_) {}
      for (final chat in _chats.values.toList()) {
        await _saveCanvas(chat);
      }
    });
  }

  Future<void> _saveCanvas(_Chat chat) async {
    if (!chat.drew) return;
    await _read(chat);
    final file = _file(chat, _drawn);
    if (file == null) return;
    chat.drew = false;
    if (chat.canvas.isBlank) return _delete(file);
    try {
      await _write(file.path, chat.canvas.toSave());
    } on Exception catch (_) {
      chat.drew = true;
    }
  }

  static Future<void> _delete(File? file) async {
    try {
      if (await file?.exists() ?? false) await file!.delete();
    } on Exception catch (_) {}
  }

  static Future<void> _write(String path, Object? content) async {
    final next = File('$path.new');
    await next.writeAsString(jsonEncode(content), flush: true);
    await next.rename(path);
  }

  /// Takes what is new in a chat as it stands now.
  void see(Conversation conversation, AgentSummary? agent) {
    final chat = _chat(conversation.target);
    final working = agent?.activity == AgentActivity.working;
    chat.canvas.follow(
      conversation,
      working: working && agent?.connected == true,
    );
    var changed = false;
    if (agent != null && agent.name != chat.name) {
      chat.name = agent.name;
      changed = true;
    }
    final last = conversation.messages.lastOrNull;
    for (final message in conversation.messages) {
      final written =
          !working ||
          message.role != MessageRole.assistant ||
          !identical(message, last);
      final seen = (message.id, message.markdown.length);
      if (chat.seen.contains(seen)) continue;
      if (written) chat.seen.add(seen);
      final (text, by) = _words(message);
      if (text == null) continue;
      changed |= chat.add(text, message.createdAt, by, written: written);
    }
    if (changed) _changed(chat);
  }

  static final _atemTag = RegExp(r'^\[atem [0-9A-Z]{4}(-[0-9A-Z]{4}){2}\]');

  static (String?, WrittenBy) _words(ChatMessage message) {
    if (message.role == MessageRole.assistant) {
      return (message.words, WrittenBy.agent);
    }
    if (message.role != MessageRole.user || message.isShell) {
      return (null, WrittenBy.other);
    }
    final framed = FramedPrompt.parse(message.markdown);
    if (framed == null) {
      // Atem's own words, such as a task's result, start with its tag too.
      final atem = _atemTag.hasMatch(message.markdown);
      return (message.markdown, atem ? WrittenBy.other : WrittenBy.you);
    }
    final own = framed.isTask && framed.sender.startsWith('member:');
    return (framed.text, own ? WrittenBy.you : WrittenBy.other);
  }

  /// The owner just sent it.
  void sent(AgentTarget target, String? name, String text, DateTime at) {
    final chat = _chat(target);
    if (name != null) chat.name = name;
    if (chat.add(text, at, WrittenBy.you)) _changed(chat);
  }

  /// The owner opened the link, or put it or the message in the box.
  void use(Kept kept, DateTime now) {
    kept._used = now;
    _changed(kept._chat);
  }

  void _changed(_Chat chat) {
    notifyListeners();
    chat.changed = true;
    _ready = _ready.then((_) async {
      await _read(chat);
      await _save(chat);
    });
  }

  /// Null once the account is another one.
  File? _file(_Chat chat, [String kind = 'json']) => switch (_account) {
    final account? when _chats[chat.key] == chat => File(
      '${account.path}/${chat.key}.$kind',
    ),
    _ => null,
  };

  Future<void> _read(_Chat chat) async {
    if (chat.read || _file(chat) == null) return chat.canvas.load(null);
    chat.read = true;
    for (final (kind, add) in [
      ('json', chat.addSaved),
      (_drawn, chat.canvas.load),
      (_said, chat.addSavedTalks),
    ]) {
      final file = _file(chat, kind);
      Object? saved;
      try {
        if (file != null && await file.exists()) {
          saved = jsonDecode(await file.readAsString());
        }
      } on Exception catch (_) {}
      add(saved);
      if (saved != null) notifyListeners();
    }
  }

  Future<void> _save(_Chat chat) async {
    final file = _file(chat);
    if (!chat.changed || file == null) return;
    chat.changed = false;
    try {
      await _write(file.path, chat.toSave());
    } on Exception catch (_) {
      chat.changed = true;
    }
  }

  /// Reads what is kept of [target]'s chat, or of every chat.
  Future<void> read([AgentTarget? target]) => _ready = _ready.then((_) async {
    if (target != null) return _read(_chat(target));
    try {
      final account = _account;
      if (account == null) return;
      await for (final file in account.list()) {
        final name = file.uri.pathSegments.last;
        if (!name.endsWith('.json')) continue;
        await _read(_at(name.substring(0, name.length - 5)));
      }
    } on Exception catch (_) {}
  });

  /// Newest first; of every chat without a [target].
  List<Kept> messages([AgentTarget? target]) => _newest([
    for (final chat in target == null ? _chats.values : [_chat(target)])
      ...chat.messages.values,
  ]);

  List<Kept> links(AgentTarget target) =>
      _newest(_chat(target).links.values.toList());

  /// Of two at one time the later one is the newer.
  static List<Kept> _newest(List<Kept> all) {
    final rows = all.reversed.toList();
    mergeSort(rows, compare: (a, b) => b.at.compareTo(a.at));
    return rows;
  }
}

class _Chat {
  _Chat(this.key, this._saveSoon, this._now);
  final VoidCallback _saveSoon;
  final DateTime Function() _now;

  /// Its file's name.
  final String key;
  String name = '';
  final messages = <String, Kept>{}, links = <String, Kept>{};

  /// Oldest first.
  final talks = <KeptTalk>[];

  /// The messages looked at, each with its length, which grows while the
  /// agent writes.
  final seen = <(String, int)>{};
  bool read = false, changed = false;

  late final canvas = ChatCanvas(
    now: _now,
    changed: () {
      drew = true;
      _saveSoon();
    },
  );

  /// [canvas] isn't as its file has it.
  bool drew = false;

  /// Whether anything in it is new.
  bool add(String words, DateTime at, WrittenBy by, {bool written = true}) {
    final text = words.trim();
    var changed =
        by == WrittenBy.you &&
        text.isNotEmpty &&
        text.length <= Earlier._longest &&
        _keep(messages, text, at, by, at);
    for (final MapEntry(key: url, value: about) in describedLinksIn(
      words,
      written: written,
    ).entries) {
      changed |= _keep(links, url, at, by, at, about);
    }
    return changed;
  }

  /// Each stands once, with its newest time.
  bool _keep(
    Map<String, Kept> all,
    String text,
    DateTime at,
    WrittenBy by,
    DateTime used, [
    String? about,
  ]) {
    final had = all[text];
    if (had != null && had._used.isAfter(used)) used = had._used;
    if (had != null && !at.isAfter(had.at)) {
      final newer =
          used.isAfter(had._used) || had.about == null && about != null;
      had._used = used;
      had.about ??= about;
      return newer;
    }
    all.remove(text);
    all[text] = Kept._(this, text, at, by, used, about ?? had?.about);
    return true;
  }

  /// In place of what was kept of it before.
  void keepTalk(KeptTalk talk) {
    talks
      ..removeWhere((kept) => kept.startedAt == talk.startedAt)
      ..add(talk)
      ..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    if (talks.length > Earlier.keptTalks) talks.removeAt(0);
  }

  void addSavedTalks(Object? saved) {
    if (saved is! List) return;
    final now = [...talks];
    for (final row in saved) {
      try {
        keepTalk(KeptTalk.fromJson(Map<String, Object?>.from(row as Map)));
        // A file from a crash may have anything in it.
        // ignore: avoid_catches_without_on_clauses
      } catch (_) {}
    }
    now.forEach(keepTalk);
  }

  void addSaved(Object? saved) {
    if (saved case {
      'name': final String name,
      'messages': final List own,
      'links': final List found,
    }) {
      if (this.name.isEmpty) this.name = name;
      for (final (all, rows) in [(messages, own), (links, found)]) {
        for (final row in rows) {
          if (row case [
            final String text,
            final int at,
            final String by,
            final int used,
            ...final more,
          ]) {
            _keep(
              all,
              text,
              DateTime.fromMillisecondsSinceEpoch(at),
              WrittenBy.values.asNameMap()[by] ?? WrittenBy.other,
              DateTime.fromMillisecondsSinceEpoch(used),
              more.whereType<String>().firstOrNull,
            );
          }
        }
      }
    }
  }

  Map<String, Object> toSave() => {
    'name': name,
    'messages': _rows(messages),
    'links': _rows(links),
  };

  static List<Object> _rows(Map<String, Kept> all) {
    final rows = all.values.toList()
      ..sort((a, b) => b._used.compareTo(a._used));
    return [
      for (final kept in rows.take(Earlier.kept))
        [
          kept.text,
          kept.at.millisecondsSinceEpoch,
          kept.by.name,
          kept._used.millisecondsSinceEpoch,
          ?kept.about,
        ],
    ];
  }
}
