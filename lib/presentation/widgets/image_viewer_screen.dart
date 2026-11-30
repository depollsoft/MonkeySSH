import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'system_vertical_bar.dart';
import 'zoomable_image_viewer.dart';

/// The app's one full-screen image viewer, used by SFTP previews and by
/// images in agent chats.
///
/// A black page with the image's name in the app bar and the
/// [ZoomableImageViewer] gestures. Push it with [ImageViewerScreen.open].
class ImageViewerScreen extends StatelessWidget {
  /// Creates an [ImageViewerScreen].
  const ImageViewerScreen({
    required this.title,
    required this.child,
    super.key,
  });

  /// Opens [child] full screen above [context]'s navigator.
  static Future<void> open(
    BuildContext context, {
    required String title,
    required Widget child,
  }) => Navigator.of(context).push<void>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (context) => ImageViewerScreen(title: title, child: child),
    ),
  );

  /// The image's name or path, shown in the app bar.
  final String title;

  /// The image. It is laid out with the viewport as its maximum size; wrap
  /// it in a [LayoutBuilder] to size it to the viewport.
  final Widget child;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    appBar: VerticalBarAppBar(
      // Dark chrome in both themes, so the bar recedes and the image reads
      // against one continuous black field.
      AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        systemOverlayStyle: SystemUiOverlayStyle.light,
        // The app theme's title style carries its own color, which would
        // win over foregroundColor.
        titleTextStyle:
            (Theme.of(context).appBarTheme.titleTextStyle ??
                    Theme.of(context).textTheme.titleLarge)
                ?.copyWith(color: Colors.white),
        title: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Text(title),
        ),
      ),
    ),
    // Edge to edge, like a photo viewer; the side insets keep the fitted
    // image clear of an iPhone Duo vertical bar.
    body: SafeArea(
      top: false,
      bottom: false,
      child: Semantics(
        image: true,
        label: '$title. Double-tap to zoom.',
        child: ZoomableImageViewer(
          key: const ValueKey('image-viewer'),
          child: child,
        ),
      ),
    ),
  );
}
