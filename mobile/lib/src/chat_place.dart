import 'package:flutter/material.dart';

import 'models.dart';
import 'theme.dart';

/// Where one reads in an open chat. Whoever is at its newest message stays
/// there. Whoever reads further up keeps what they had, also when the phone
/// lets go of its oldest messages, or has only the newest after a reconnect.
class ChatPlace extends ChangeNotifier {
  /// So close to the newest message still counts as there.
  static const near = 48.0;

  List<ChatMessage> _shown = const [];
  Set<String> _cards = const {};

  /// What was there when one was last at the newest message.
  String? _seen;
  Set<String> _seenCards = const {};
  bool _isAway = false;

  /// What came doesn't join on to what is shown.
  bool _isApart = false;

  /// Brings the chat to its newest message. Set while the chat shows.
  VoidCallback? goToNewest;

  /// What the chat shows of [now]. [cards]: what the agent waits for.
  /// [isLoading]: there is more of [now] to come.
  List<ChatMessage> follow(
    List<ChatMessage> now,
    Iterable<String> cards, {
    bool isLoading = false,
  }) {
    _cards = cards.toSet();
    if (!_isAway || _shown.isEmpty) {
      _isApart = false;
      return _shown = now;
    }
    // The chat loads anew.
    if (isLoading || now.isEmpty) return _shown;
    if (now.any((message) => message.id == _shown.first.id)) {
      _isApart = false;
      return _shown = now;
    }
    final joins = _shown.indexWhere((message) => message.id == now.first.id);
    _isApart = joins < 0;
    return _isApart ? _shown : _shown = [..._shown.take(joins), ...now];
  }

  /// The chat stands [fromEnd] above its newest message.
  void stands(double fromEnd) {
    final isAway = fromEnd > near;
    if (!isAway && _isApart) return goToNewest?.call();
    if (!isAway) {
      _seen = _shown.lastOrNull?.id;
      _seenCards = _cards;
    }
    if (isAway == _isAway) return;
    _isAway = isAway;
    notifyListeners();
  }

  /// The chat doesn't show any more. It opens again at its newest message.
  void closes() {
    goToNewest = null;
    _isAway = false;
  }

  /// It is on its way to the newest message.
  void comesBack() {
    if (!_isAway) return;
    _isAway = false;
    notifyListeners();
  }

  /// What came while one reads further up.
  String? get news {
    if (!_isAway) return null;
    if (_isApart) return 'New messages';
    final seen = _shown.indexWhere((message) => message.id == _seen);
    if (seen < 0 && _seen != null) return null;
    final count =
        _shown
            .skip(seen + 1)
            .where((it) => it.words.trim().isNotEmpty || it.files.isNotEmpty)
            .length +
        _cards.difference(_seenCards).length;
    return switch (count) {
      0 => null,
      1 => '1 new message',
      _ => '$count new messages',
    };
  }
}

/// Over the end of a chat while one reads further up.
class NewMessagesButton extends StatelessWidget {
  const NewMessagesButton(this.label, {super.key, required this.onPressed});
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Material(
    color: AppColors.deep,
    elevation: 3,
    shape: const StadiumBorder(),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onPressed,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(13, 10, 17, 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.arrow_downward_rounded,
              size: 17,
              color: Colors.white,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
