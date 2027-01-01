import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'canvas_blocks.dart';
import 'controller.dart';
import 'gateway.dart';
import 'line_icon.dart';
import 'models.dart';
import 'note.dart';
import 'picture_page.dart';
import 'theme.dart';

/// Under a message that a real-time discussion sent.
const fromDiscussion = 'From your discussion';

/// The files as the owner sees them: a canvas goes as its picture and a list for
/// the agent, which are one.
List<ChatFile> shownFiles(List<ChatFile> files) =>
    files.any((file) => file.name == canvasPicture)
    ? [
        for (final file in files)
          if (file.name != canvasList) file,
      ]
    : files;

/// "Files on Genie", for the files the host still has.
String? filesPlace(List<ChatFile> files, String host) =>
    switch (shownFiles(files).where((file) => !file.removed).length) {
      0 => null,
      1 => 'File on $host',
      _ => 'Files on $host',
    };

const _notFound = 'Original file not found';

/// Why a sent file doesn't open. Null while nothing is known against it.
String? _problem(ChatFile file, FileOutcome? failure, String host) =>
    switch (failure) {
      FileOutcome.away => '$_notFound and $host isn’t connected.',
      FileOutcome.damaged => 'This file didn’t arrive whole. Try again.',
      FileOutcome.notFound => _notFound,
      _ => file.removed ? _notFound : null,
    };

/// Opens a file of a message, once it is on this phone. A tap while it is on
/// its way stops it.
Future<void> openSentFile(
  BuildContext context,
  WorkspaceController controller,
  AgentTarget target,
  ChatFile file,
) async {
  final coming = controller.comingFile.value;
  if (coming?.id == file.id && coming?.percent != null) {
    controller.stopFile();
    return;
  }
  // Its card may scroll away meanwhile.
  final page = ModalRoute.of(context);
  if (!await controller.getFile(target, file)) return;
  final place = page?.subtreeContext;
  if (place == null || !place.mounted || !page!.isCurrent) return;
  await openChatFile(place, controller.gateway, file);
}

/// Opens a file that is on this phone, or says why it can't be.
Future<void> openChatFile(
  BuildContext context,
  AstationGateway gateway,
  ChatFile file, {
  GlobalKey? below,
}) async {
  try {
    final picture = await gateway.openFile(file.id);
    // Tapped twice, it opens once.
    if (picture == null ||
        !context.mounted ||
        ModalRoute.isCurrentOf(context) == false) {
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => PicturePage(name: file.name, path: picture),
      ),
    );
  } on GatewayFailure catch (failure) {
    if (context.mounted) {
      showNote(context, failure.message, problem: true, below: below);
    }
  }
}

/// What opens a file, or stops it on its way.
class _Opens extends StatelessWidget {
  const _Opens(
    this.file,
    this.onOpen, {
    this.percent,
    this.problem,
    this.value,
    required this.child,
  });
  final ChatFile file;
  final VoidCallback onOpen;
  final int? percent;
  final String? problem;

  /// What else a screen reader says of it.
  final String? value;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    // A message with one file isn't a button as a whole.
    container: true,
    button: true,
    liveRegion: problem != null,
    label: percent == null
        ? 'Open ${file.name}'
        : '${file.name}, $percent %, Stop',
    value: percent == null ? problem ?? value : null,
    onTap: onOpen,
    excludeSemantics: true,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onOpen,
      child: child,
    ),
  );
}

/// "40% · Stop"
Widget _comingText(int percent, TextStyle style) => Text.rich(
  TextSpan(
    text: '$percent% · ',
    children: [
      TextSpan(
        text: 'Stop',
        style: TextStyle(
          decoration: TextDecoration.underline,
          decorationColor: style.color,
        ),
      ),
    ],
  ),
  style: style.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
);

/// Along the lower edge of what stands for the file.
Widget _comingBar(
  int percent, {
  Color color = AppColors.deep,
  Color background = AppColors.sage,
}) => ExcludeSemantics(
  child: LinearProgressIndicator(
    value: percent / 100,
    minHeight: 3,
    color: color,
    backgroundColor: background,
  ),
);

class _FileCard extends StatelessWidget {
  const _FileCard(
    this.file, {
    super.key,
    this.percent,
    this.problem,
    this.onOpen,
    this.onRemove,
  });
  final ChatFile file;

  /// While the file is on its way here.
  final int? percent;

  /// Why it doesn't open.
  final String? problem;

  /// A tap anywhere but on the ✕.
  final VoidCallback? onOpen;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) => Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: AppColors.paper,
      border: Border.all(color: AppColors.line),
      borderRadius: BorderRadius.circular(9),
    ),
    child: Stack(
      children: [
        _row,
        if (percent case final percent?)
          Positioned(left: 0, right: 0, bottom: 0, child: _comingBar(percent)),
      ],
    ),
  );

  Widget get _row => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Flexible(
        child: switch (onOpen) {
          final open? => _Opens(
            file,
            open,
            percent: percent,
            problem: problem,
            value: file.sizeLabel,
            child: _content,
          ),
          null => _content,
        },
      ),
      if (onRemove case final remove?)
        Semantics(
          button: true,
          label: 'Remove ${file.name}',
          excludeSemantics: true,
          child: InkResponse(
            onTap: remove,
            radius: 18,
            child: const SizedBox(
              width: 36,
              height: 42,
              child: Icon(Icons.close, size: 13, color: AppColors.ink),
            ),
          ),
        ),
    ],
  );

  static const _stateStyle = TextStyle(
    fontSize: 10.5,
    height: 1.35,
    color: AppColors.muted,
  );

  Widget get _content => Padding(
    padding: EdgeInsets.fromLTRB(9, 5, onRemove == null ? 9 : 0, 5),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (file.picture case final path?)
          Transform.translate(
            offset: const Offset(-4, 0),
            child: _Picture(file, path, width: 44, height: 30, radius: 5),
          )
        else
          _fileIcon(file),
        SizedBox(width: file.picture == null ? 8 : 4),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                file.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  height: 1.35,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (percent case final percent?)
                _comingText(percent, _stateStyle)
              else
                Text(problem ?? file.sizeLabel, style: _stateStyle),
            ],
          ),
        ),
      ],
    ),
  );
}

Widget _fileIcon(ChatFile file) => Icon(
  file.isPicture ? Icons.image_outlined : Icons.description_outlined,
  size: 16,
  color: AppColors.ink,
);

class _Picture extends StatelessWidget {
  const _Picture(
    this.file,
    this.path, {
    required this.width,
    required this.height,
    required this.radius,
  });
  final ChatFile file;
  final String path;
  final double width, height, radius;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(radius),
    child: Image.file(
      File(path),
      width: width,
      height: height,
      fit: BoxFit.cover,
      semanticLabel: file.name,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => Container(
        width: width,
        height: height,
        color: AppColors.paper,
        child: _fileIcon(file),
      ),
    ),
  );
}

/// The files of the message being written, and why others aren't there.
class FilesToSend extends StatelessWidget {
  const FilesToSend({
    super.key,
    required this.files,
    required this.notes,
    required this.reading,
    required this.onOpen,
    required this.onRemove,
  });
  final List<ChatFile> files;
  final List<String> notes;

  /// More are being picked or read.
  final bool reading;
  final ValueChanged<ChatFile> onOpen, onRemove;

  @override
  Widget build(BuildContext context) {
    if (files.isEmpty && notes.isEmpty && !reading) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final file in shownFiles(files))
            _FileCard(
              key: ValueKey(('file', file.id)),
              file,
              onOpen: () => onOpen(file),
              onRemove: () => onRemove(file),
            ),
          if (reading)
            const Padding(
              padding: EdgeInsets.all(12),
              child: SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  semanticsLabel: 'Reading the files',
                ),
              ),
            ),
          for (final note in notes)
            SizedBox(
              width: double.infinity,
              child: Text(
                note,
                style: const TextStyle(
                  fontSize: 12,
                  height: 1.35,
                  color: AppColors.muted,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// The files of a message. A picture that is on this phone shows as one.
class MessageFiles extends StatelessWidget {
  const MessageFiles(
    this.files, {
    super.key,
    required this.host,
    required this.coming,
    required this.onOpen,
    this.onCanvas,
  });
  final List<ChatFile> files;
  final String host;
  final ValueListenable<ComingFile?> coming;
  final ValueChanged<ChatFile> onOpen;

  /// A tap on a sent canvas.
  final VoidCallback? onCanvas;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.end,
      children: [
        for (final file in shownFiles(files))
          if (onCanvas != null && file.name == canvasPicture)
            Semantics(
              button: true,
              hint: 'Opens the canvas',
              child: GestureDetector(onTap: onCanvas, child: _shown(file)),
            )
          else
            ValueListenableBuilder(
              valueListenable: coming,
              builder: (_, coming, _) => _shown(
                file,
                coming: coming?.id == file.id ? coming : null,
                onOpen: () => onOpen(file),
              ),
            ),
      ],
    ),
  );

  Widget _shown(ChatFile file, {ComingFile? coming, VoidCallback? onOpen}) {
    final path = file.picture;
    final percent = coming?.percent;
    final problem = _problem(file, coming?.failure, host);
    if (path == null) {
      return _FileCard(
        file,
        percent: percent,
        problem: problem,
        onOpen: onOpen,
      );
    }
    final picture = _Picture(file, path, width: 190, height: 118, radius: 9);
    if (onOpen == null) return picture;
    return _Opens(
      file,
      onOpen,
      percent: percent,
      problem: problem,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(9),
        child: Stack(
          children: [
            picture,
            if (percent != null || problem != null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _over(percent, problem),
              ),
          ],
        ),
      ),
    );
  }

  /// What a card would say, on the picture.
  Widget _over(int? percent, String? problem) {
    const style = TextStyle(fontSize: 11, height: 1.35, color: Colors.white);
    const ground = Color(0xA6000000);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          color: ground,
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          child: percent == null
              ? Text(problem ?? '', style: style)
              : _comingText(percent, style),
        ),
        if (percent != null)
          _comingBar(percent, color: Colors.white, background: ground),
      ],
    );
  }
}

/// Under a message the chat doesn't show yet: how far it is, or why
/// it stopped, and what the owner can do.
class SendingLine extends StatelessWidget {
  const SendingLine({
    super.key,
    required this.message,
    required this.part,
    required this.host,
    required this.agent,
    required this.arrived,
    required this.onCancel,
    required this.onRetry,
    required this.onAnyway,
  });
  final SendingMessage message;
  final ValueListenable<double> part;
  final String host;
  final String agent;

  /// The time [message] was on the host.
  final String arrived;
  final VoidCallback onCancel;
  final void Function({required bool takeover}) onRetry;
  final VoidCallback onAnyway;

  /// The host keeps the message, and why.
  Widget get _kept {
    final why = switch (message.reason) {
      null => '',
      'task' => ': an Atem task is running',
      'typing' => ': text is typed in the terminal',
      'approval' => ': an approval comes first',
      'question' => ': a question in the terminal comes first',
      'menu' => ': $agent has a menu open',
      _ => ': $agent isn’t ready yet',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        MessageFoot('Waits on $host$why'),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (message.anyway) _Choice('Send Anyway', onAnyway, first: true),
            if (message.canCancel)
              _Choice('Cancel', onCancel, first: !message.anyway),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (message.state == SendingState.kept) return _kept;
    final onItsWay =
        message.state == SendingState.sending ||
        message.state == SendingState.waiting;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (onItsWay && message.files.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: ExcludeSemantics(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: SizedBox(
                  width: 190,
                  height: 3,
                  child: ValueListenableBuilder(
                    valueListenable: part,
                    builder: (_, part, _) => LinearProgressIndicator(
                      value: part,
                      color: AppColors.deep,
                      backgroundColor: AppColors.sage,
                    ),
                  ),
                ),
              ),
            ),
          ),
        Wrap(
          alignment: WrapAlignment.end,
          children: [
            switch (message.state) {
              SendingState.sending when message.files.isEmpty => MessageFoot(
                'Sending to $host',
              ),
              SendingState.sending => ValueListenableBuilder(
                valueListenable: part,
                builder: (_, part, _) =>
                    MessageFoot('Sending to $host · ${(part * 100).floor()}%'),
              ),
              SendingState.waiting => MessageFoot('Waiting for $host'),
              SendingState.sent => MessageFoot(
                '${message.discussed ? fromDiscussion : filesPlace(message.files, host) ?? 'Sent'} · $arrived',
              ),
              SendingState.queued => const MessageFoot(
                'Sent. The agent reads it at its next step.',
              ),
              SendingState.held => const MessageFoot(
                'Another device controls this agent.',
              ),
              SendingState.menu => MessageFoot(
                '$agent has a menu open, so this wasn’t sent.',
              ),
              SendingState.failed => MessageFoot(
                message.detail ?? 'It couldn’t be sent. Try again.',
                color: Theme.of(context).colorScheme.error,
              ),
              SendingState.kept || SendingState.back => const SizedBox(),
            },
            Wrap(
              alignment: WrapAlignment.end,
              children: [
                if (message.state == SendingState.held)
                  _Choice(
                    'Take Over and Send',
                    () => onRetry(takeover: true),
                    first: true,
                  ),
                if (message.state == SendingState.menu)
                  _Choice(
                    'Close Menu and Send',
                    () => onRetry(takeover: false),
                    first: true,
                  ),
                if (message.state == SendingState.failed)
                  _Choice(
                    'Try Again',
                    () => onRetry(takeover: false),
                    first: true,
                  ),
                if (message.canCancel) _Choice('Cancel', onCancel),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

/// The small line under one's own message.
class MessageFoot extends StatelessWidget {
  const MessageFoot(this.text, {super.key, this.color = AppColors.muted});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Text(
      text,
      textAlign: TextAlign.end,
      style: _footStyle.copyWith(color: color),
    ),
  );
}

const _footStyle = TextStyle(
  fontSize: 11,
  height: 1.35,
  color: AppColors.muted,
  fontFeatures: [FontFeature.tabularFigures()],
);

class _Choice extends StatelessWidget {
  const _Choice(this.label, this.onTap, {this.first = false});
  final String label;
  final VoidCallback onTap;

  /// Follows a whole sentence, so it needs no dot.
  final bool first;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        // Reaches below the line, so a finger finds it.
        padding: EdgeInsets.fromLTRB(first ? 8 : 0, 4, 0, 18),
        child: Text.rich(
          TextSpan(
            text: first ? null : ' · ',
            children: [
              TextSpan(
                text: label,
                style: const TextStyle(decoration: TextDecoration.underline),
              ),
            ],
          ),
          semanticsLabel: label,
          style: _footStyle,
        ),
      ),
    ),
  );
}

const _sources = [
  (FileSource.photos, 'Photos', Icon(Icons.image_outlined)),
  (FileSource.camera, 'Camera', Icon(Icons.photo_camera_outlined)),
  (FileSource.files, 'Files', Icon(Icons.description_outlined)),
  (
    FileSource.canvas,
    'Canvas',
    CustomPaint(size: Size.square(18), painter: LineIcon(LineIcon.canvas)),
  ),
];

/// Photos, Camera, Files and Canvas, above what [link] follows.
Future<FileSource?> showFileMenu(BuildContext context, LayerLink link) =>
    showGeneralDialog<FileSource>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close',
      barrierColor: Colors.transparent,
      transitionDuration: const Duration(milliseconds: 120),
      // The keyboard stays.
      requestFocus: false,
      pageBuilder: (context, _, _) => Stack(
        children: [
          CompositedTransformFollower(
            link: link,
            showWhenUnlinked: false,
            targetAnchor: Alignment.topLeft,
            followerAnchor: Alignment.bottomLeft,
            offset: const Offset(0, -6),
            child: Material(
              color: AppColors.surface,
              elevation: 12,
              shadowColor: const Color(0x66000000),
              shape: RoundedRectangleBorder(
                side: const BorderSide(color: Color(0x33000000), width: .5),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Padding(
                padding: const EdgeInsets.all(5),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (source, label, icon) in _sources)
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () => Navigator.pop(context, source),
                        child: Container(
                          width: 222,
                          constraints: const BoxConstraints(minHeight: 44),
                          padding: const EdgeInsets.symmetric(horizontal: 9),
                          child: Row(
                            children: [
                              IconTheme(
                                data: const IconThemeData(
                                  size: 18,
                                  color: AppColors.ink,
                                ),
                                child: icon,
                              ),
                              const SizedBox(width: 9),
                              Text(label, style: const TextStyle(fontSize: 15)),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );

/// The system's menu of a text box, with Paste for a copied picture or file.
class PasteMenu extends StatefulWidget {
  const PasteMenu(
    this.field, {
    super.key,
    required this.canPaste,
    required this.onPaste,
  });
  final EditableTextState field;

  /// Whether what was copied is a picture or a file.
  final Future<bool> Function() canPaste;
  final VoidCallback onPaste;

  @override
  State<PasteMenu> createState() => _PasteMenuState();
}

class _PasteMenuState extends State<PasteMenu> {
  bool? _files;

  @override
  void initState() {
    super.initState();
    _look();
  }

  Future<void> _look() async {
    var files = false;
    try {
      files = await widget.canPaste();
    } catch (_) {}
    if (mounted) setState(() => _files = files);
  }

  void _paste() {
    widget.field.hideToolbar();
    widget.onPaste();
  }

  @override
  Widget build(BuildContext context) {
    final files = _files;
    // It shows once, with all it has.
    if (files == null) return const SizedBox.shrink();
    final field = widget.field;
    if (SystemContextMenu.isSupportedByField(field)) {
      final items = SystemContextMenu.getDefaultItems(field);
      return SystemContextMenu.editableText(
        editableTextState: field,
        items: !files
            ? items
            : [
                for (final item in items)
                  if (item is! IOSSystemContextMenuItemPaste) item,
                IOSSystemContextMenuItemCustom(
                  title: 'Paste',
                  onPressed: _paste,
                ),
              ],
      );
    }
    final items = field.contextMenuButtonItems;
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: field.contextMenuAnchors,
      buttonItems: !files
          ? items
          : [
              for (final item in items)
                if (item.type == ContextMenuButtonType.cut ||
                    item.type == ContextMenuButtonType.copy)
                  item,
              ContextMenuButtonItem(
                type: ContextMenuButtonType.paste,
                onPressed: _paste,
              ),
              for (final item in items)
                if (item.type != ContextMenuButtonType.cut &&
                    item.type != ContextMenuButtonType.copy &&
                    item.type != ContextMenuButtonType.paste)
                  item,
            ],
    );
  }
}
