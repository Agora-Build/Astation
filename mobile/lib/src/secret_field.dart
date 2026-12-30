import 'package:flutter/material.dart';

import 'account_widgets.dart';
import 'scoped_item.dart';

/// A credential's value. It is drawn as dots until it has a line break, and
/// in full from then on, with a sentence that says so. An obscured field
/// takes one line and drops the line breaks of what is pasted into it, so
/// this one draws the dots itself.
class SecretField extends StatefulWidget {
  const SecretField({
    super.key,
    this.field = const ValueKey('scoped-value'),
    this.initial = '',
    this.saved = false,
    this.hint = 'Value',
    this.autofocus = false,
    required this.onChanged,
  });

  /// The text field's own key.
  final Key field;
  final String initial;

  /// A value is stored, which typing replaces. It is never read, so the dots
  /// don't tell its length.
  final bool saved;
  final String hint;
  final bool autofocus;
  final ValueChanged<String> onChanged;

  @override
  State<SecretField> createState() => _SecretFieldState();
}

class _SecretFieldState extends State<SecretField> {
  late final _value = _SecretController(widget.initial);

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lines = _value.hasLines, empty = _value.text.isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: widget.field,
          controller: _value,
          autofocus: widget.autofocus,
          minLines: 1,
          maxLines: 6,
          keyboardType: lines
              ? TextInputType.multiline
              : TextInputType.visiblePassword,
          textInputAction: lines
              ? TextInputAction.newline
              : TextInputAction.done,
          // As an obscured field has them: a secret is never completed,
          // corrected or learnt.
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          decoration: InputDecoration(
            hintText: widget.saved ? '•' * 10 : widget.hint,
            suffixIcon: widget.saved && empty
                ? const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 14),
                    child: Text('Saved', style: smallText),
                  )
                : null,
            suffixIconConstraints: const BoxConstraints(),
          ),
          onChanged: (text) {
            widget.onChanged(text);
            if (_value.hasLines != lines || text.isEmpty != empty) {
              setState(() {});
            }
          },
        ),
        if (lines)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              ScopePick.valueShown,
              key: ValueKey('scoped-value-shown'),
              style: smallText,
            ),
          ),
      ],
    );
  }
}

class _SecretController extends TextEditingController {
  _SecretController(String text) : super(text: text);

  bool get hasLines => text.contains(RegExp('[\n\r]'));

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) => hasLines
      ? super.buildTextSpan(
          context: context,
          style: style,
          withComposing: withComposing,
        )
      : TextSpan(style: style, text: '•' * text.length);
}
