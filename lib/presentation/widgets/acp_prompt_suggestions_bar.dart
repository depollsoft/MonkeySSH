import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_attachment.dart';
import '../../domain/models/acp_content.dart';
import '../../domain/models/acp_updates.dart';
import '../controllers/acp_composer_controller.dart';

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
/// cannot hold (another scheme, or more links than [maxAttachments]), is
/// skipped whole rather than offered with part of it missing.
List<AcpComposerSuggestion> acpComposerSuggestions(
  List<AcpPromptSuggestion> suggestions, {
  required int maxAttachments,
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
      if (candidate == null) {
        usable = false;
        break;
      }
      attachments.add(candidate);
    }
    if (!usable || attachments.length > maxAttachments) continue;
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
/// Returns false when the composer cannot take it right now.
bool acpFillComposerWithSuggestion(
  AcpComposerController composer,
  AcpComposerSuggestion suggestion,
) {
  if (!composer.isEditable || composer.hasContent) return false;
  composer.setText(suggestion.text);
  for (final attachment in suggestion.attachments) {
    composer.addAttachment(attachment);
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
            );
      if (offered.isEmpty) return const SizedBox.shrink();
      return Padding(
        key: const ValueKey('acp-prompt-suggestions'),
        padding: EdgeInsets.fromLTRB(gutter, 0, gutter, FluttyTheme.spacingXs),
        child: LayoutBuilder(
          builder: (context, constraints) {
            // One suggestion may use the whole row; several share it, and
            // the row scrolls when they do not fit.
            final maxChipWidth = offered.length == 1
                ? constraints.maxWidth
                : math.min<double>(320, constraints.maxWidth * .8);
            return SingleChildScrollView(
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
                        child: ActionChip(
                          label: Text(
                            offered[i].text.replaceAll(RegExp(r'\s+'), ' '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onPressed: () {
                            if (acpFillComposerWithSuggestion(
                              composer,
                              offered[i],
                            )) {
                              onSelected(offered[i]);
                            }
                          },
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      );
    },
  );
}
