/// The files the canvas goes to the agent as.
const canvasPicture = 'Canvas.png', canvasList = 'Canvas.json';

/// A piece of a message: its text, or what a block for the canvas has in it.
typedef MessagePart = ({String text, bool isCanvas, bool closed});

// The \r of a Windows line has to fit too.
final _fence = RegExp(r'^\s*(`{3,}|~{3,})([^]*)$');

/// [markdown] cut at its code blocks of the language `canvas`. One without its
/// closing fence isn't [MessagePart.closed]: the agent still writes it.
List<MessagePart> canvasParts(String markdown) {
  final parts = <MessagePart>[], lines = <String>[];
  void end({required bool isCanvas, bool closed = true}) {
    final text = lines.join('\n');
    if (isCanvas || text.trim().isNotEmpty) {
      parts.add((text: text, isCanvas: isCanvas, closed: closed));
    }
    lines.clear();
  }

  String? open;
  var inCanvas = false;
  for (final line in markdown.split('\n')) {
    final fence = _fence.firstMatch(line);
    final marks = fence?[1], after = fence?[2]!.trim() ?? '';
    if (marks == null) {
      lines.add(line);
    } else if (open == null) {
      if (after.contains('`')) {
        // Code within a line.
        lines.add(line);
        continue;
      }
      open = marks;
      inCanvas = after.split(RegExp(r'\s')).first == 'canvas';
      inCanvas ? end(isCanvas: false) : lines.add(line);
    } else if (marks.startsWith(open) && after.isEmpty) {
      open = null;
      inCanvas ? end(isCanvas: true) : lines.add(line);
      inCanvas = false;
    } else {
      lines.add(line);
    }
  }
  end(isCanvas: inCanvas, closed: false);
  return parts;
}

/// What the agent says besides its blocks for the canvas.
String withoutCanvas(String markdown) {
  if (!markdown.contains('canvas')) return markdown;
  final parts = canvasParts(markdown);
  if (!parts.any((part) => part.isCanvas)) return markdown;
  final text = [
    for (final part in parts)
      if (!part.isCanvas) part.text.trim(),
  ];
  return text.isEmpty ? 'Drew on the canvas' : text.join('\n\n');
}
