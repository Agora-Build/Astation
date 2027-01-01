import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Closes the keyboard, whatever has it.
void closeKeyboard() {
  FocusManager.instance.primaryFocus?.unfocus();
  SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
}

/// Closes a keyboard no text field has any more. Flutter hides it once its
/// field is gone, but iOS can put it back when the app becomes active again,
/// as after Face ID.
void closeStrayKeyboard() {
  final focused = FocusManager.instance.primaryFocus?.context;
  if (focused?.mounted == true &&
      focused!.findAncestorWidgetOfExactType<EditableText>() != null) {
    return;
  }
  SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
}
