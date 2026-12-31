import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show TargetImageSize;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// A picture on the whole screen, to look at closely.
class PicturePage extends StatelessWidget {
  const PicturePage({super.key, required this.name, required this.path});
  final String name, path;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    appBar: AppBar(
      backgroundColor: Colors.black,
      foregroundColor: Colors.white,
      systemOverlayStyle: SystemUiOverlayStyle.light.copyWith(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.black,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
      title: Text(name, style: const TextStyle(fontSize: 16)),
    ),
    body: InteractiveViewer(
      minScale: 1,
      maxScale: 10,
      child: SizedBox.expand(
        child: Image(
          image: _Original(File(path)),
          fit: BoxFit.contain,
          filterQuality: FilterQuality.medium,
          semanticLabel: name,
          errorBuilder: (_, _, _) => const Center(
            child: Text(
              'This picture can’t be shown.',
              style: TextStyle(color: Colors.white),
            ),
          ),
        ),
      ),
    ),
  );
}

/// The picture as it was sent, but one of a big camera only as large as the
/// phone's memory and its graphics take.
class _Original extends FileImage {
  const _Original(super.file);

  @override
  ImageStreamCompleter loadImage(FileImage key, ImageDecoderCallback decode) =>
      super.loadImage(
        key,
        (buffer, {getTargetSize}) => decode(buffer, getTargetSize: shownSize),
      );
}

/// How large a picture is read: at most 8192 pixels long and 24 megapixels.
@visibleForTesting
TargetImageSize shownSize(int width, int height) {
  final scale = [
    1.0,
    8192 / math.max(width, height),
    math.sqrt(24000000 / (width * height)),
  ].reduce(math.min);
  return TargetImageSize(
    width: math.max(1, (width * scale).floor()),
    height: math.max(1, (height * scale).floor()),
  );
}
