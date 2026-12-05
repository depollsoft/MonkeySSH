import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_attachment.dart';
import '../../domain/models/acp_content.dart';
import '../../domain/models/acp_updates.dart';
import '../controllers/acp_composer_controller.dart';
import 'acp_floating_surface.dart';
import 'scroll_edge_fade.dart';

/// Most suggestions offered at once; the agent orders them most likely first.
const kAcpMaxOfferedPromptSuggestions = 3;

/// A suggestion as the composer takes it: its text for the field, and its
/// file links as remote-file attachments.
typedef AcpComposerSuggestion = ({
  AcpPromptSuggestion suggestion,
  String text,
  List<AcpAttachmentCandidate> attachments,
});

/// The suggestions in [suggestions] the composer can take, most likely first.
///
/// A suggestion's text blocks fill the field and each `resource_link` to a
/// `file:` URI becomes a remote-file attachment, which is sent back as the
/// same kind of link. A suggestion with no text, with a link the composer
/// cannot hold (another scheme, more links than [maxAttachments], a file
/// whose reported size exceeds [maxFileBytes], or reported sizes adding up to
/// more than [maxTotalBytes]), is skipped whole rather than offered with part
/// of it missing or as a prompt that could not be sent.
List<AcpComposerSuggestion> acpComposerSuggestions(
  List<AcpPromptSuggestion> suggestions, {
  required int maxAttachments,
  int? maxFileBytes,
  int? maxTotalBytes,
  int limit = kAcpMaxOfferedPromptSuggestions,
}) {
  final result = <AcpComposerSuggestion>[];
  for (final suggestion in suggestions) {
    if (result.length >= limit) break;
    final text = suggestion.text.trim();
    if (text.isEmpty) continue;
    final attachments = <AcpAttachmentCandidate>[];
    var usable = true;
    for (final block in suggestion.prompt) {
      if (block is! AcpResourceLinkContent) continue;
      final candidate = _remoteFileCandidate(block);
      final size = candidate?.sizeBytes;
      if (candidate == null ||
          (maxFileBytes != null && size != null && size > maxFileBytes)) {
        usable = false;
        break;
      }
      attachments.add(candidate);
    }
    final knownBytes = attachments.fold<int>(
      0,
      (total, file) => total + (file.sizeBytes ?? 0),
    );
    if (!usable ||
        attachments.length > maxAttachments ||
        (maxTotalBytes != null && knownBytes > maxTotalBytes)) {
      continue;
    }
    result.add((
      suggestion: suggestion,
      text: text,
      attachments: List.unmodifiable(attachments),
    ));
  }
  return result;
}

AcpAttachmentCandidate? _remoteFileCandidate(AcpResourceLinkContent link) {
  final uri = Uri.tryParse(link.uri);
  // `toFilePath` refuses a host, a query, a fragment or an encoded slash.
  if (uri == null ||
      uri.scheme != 'file' ||
      uri.host.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.pathSegments.any((segment) => segment.contains('/'))) {
    return null;
  }
  final path = uri.toFilePath(windows: false);
  if (!path.startsWith('/') || path.length < 2) return null;
  final name = link.name.trim();
  final simpleName =
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains(r'\');
  return AcpAttachmentCandidate.remoteFile(
    name: simpleName ? name : path.substring(path.lastIndexOf('/') + 1),
    remotePath: path,
    sizeBytes: link.size,
    mimeType: link.mimeType,
  );
}

/// Puts [suggestion] in an empty composer for editing; never sends it.
///
/// All or nothing: when the composer refuses any of its files, the composer
/// is left empty again, so a partial prompt missing a referenced file can't
/// be sent. Returns false when the composer cannot take it right now.
bool acpFillComposerWithSuggestion(
  AcpComposerController composer,
  AcpComposerSuggestion suggestion,
) {
  if (!composer.isEditable || composer.hasContent) return false;
  final limits = composer.limits;
  final knownBytes = suggestion.attachments.fold<int>(
    0,
    (total, file) => total + (file.sizeBytes ?? 0),
  );
  if (suggestion.attachments.length > limits.maxCount ||
      knownBytes > limits.maxTotalBytes ||
      suggestion.attachments.any(
        (file) => (file.sizeBytes ?? 0) > limits.maxFileBytes,
      )) {
    return false;
  }
  composer.setText(suggestion.text);
  for (final attachment in suggestion.attachments) {
    if (!composer.addAttachment(attachment)) {
      for (final added in composer.attachments.toList()) {
        composer.removeAttachment(added.id);
      }
      composer.setText('');
      return false;
    }
  }
  return true;
}

/// The agent's suggested next prompts, as a row of chips above the composer.
///
/// Shown only while the composer is empty and idle: typing or sending hides
/// them, and they come back if the draft is cleared before the agent replaces
/// them. Tapping one fills the composer for editing.
class AcpPromptSuggestionsBar extends StatelessWidget {
  /// Creates the bar.
  const AcpPromptSuggestionsBar({
    required this.suggestions,
    required this.composer,
    required this.onSelected,
    super.key,
    this.gutter = 0,
  });

  /// The session's current suggestions, most likely first.
  final List<AcpPromptSuggestion> suggestions;

  /// The composer the chips fill.
  final AcpComposerController composer;

  /// Called after a chip filled the composer.
  final ValueChanged<AcpComposerSuggestion> onSelected;

  /// Horizontal inset that lines the chips up with the composer.
  final double gutter;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: composer,
    builder: (context, _) {
      final offered =
          suggestions.isEmpty ||
              composer.hasContent ||
              composer.isBusy ||
              !composer.isEditable ||
              !composer.isSessionReady ||
              composer.sendingPaused ||
              composer.turnRecovery != null
          ? const <AcpComposerSuggestion>[]
          : acpComposerSuggestions(
              suggestions,
              maxAttachments: composer.limits.maxCount,
              maxFileBytes: composer.limits.maxFileBytes,
              maxTotalBytes: composer.limits.maxTotalBytes,
            );
      if (offered.isEmpty) return const SizedBox.shrink();
      void select(AcpComposerSuggestion suggestion) {
        if (acpFillComposerWithSuggestion(composer, suggestion)) {
          onSelected(suggestion);
        }
      }

      // The chips float over the transcript with the composer below them, so
      // they take its fill and hairline, and its shadow on a light theme.
      final scheme = Theme.of(context).colorScheme;
      final chipBackground = resolveAcpFloatingSurfaceColor(scheme);
      final chipBorder = resolveAcpFloatingBorderColor(scheme);
      final chipElevation = scheme.brightness == Brightness.dark ? 0.0 : 1.0;
      return Padding(
        key: const ValueKey('acp-prompt-suggestions'),
        // The gutter is outside the scroll view, which takes every drag that
        // starts inside it: one beside the chips scrolls the transcript.
        padding: EdgeInsets.symmetric(
          horizontal: gutter,
          vertical: FluttyTheme.spacingXs,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            // One suggestion may use the whole row; several share it, and
            // the row scrolls when they do not fit.
            final innerWidth = constraints.maxWidth;
            final maxChipWidth = offered.length == 1
                ? innerWidth
                : math.min<double>(320, innerWidth * .8);
            // Aligned, so the scroll view is as wide as its chips and the
            // rest of the row stays open to the transcript too.
            return Align(
              alignment: AlignmentDirectional.centerStart,
              child: ScrollEdgeFade(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < offered.length; i++) ...[
                        if (i > 0) const SizedBox(width: FluttyTheme.spacingSm),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: maxChipWidth),
                          child: Semantics(
                            button: true,
                            label: 'Suggested prompt: ${offered[i].text}',
                            excludeSemantics: true,
                            // Excluding the chip's own semantics drops its tap
                            // action, so expose the same selection here.
                            onTap: () => select(offered[i]),
                            child: ActionChip(
                              backgroundColor: chipBackground,
                              surfaceTintColor: Colors.transparent,
                              side: BorderSide(color: chipBorder),
                              elevation: chipElevation,
                              shadowColor: Colors.black,
                              label: Text(
                                offered[i].text.replaceAll(RegExp(r'\s+'), ' '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onPressed: () => select(offered[i]),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );
    },
  );
}
