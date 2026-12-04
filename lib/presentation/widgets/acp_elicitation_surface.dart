import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_elicitation.dart';
import '../models/acp_elicitation_draft.dart';
import '../models/acp_elicitation_questions.dart';
import 'acp_chat_typography.dart';
import 'acp_elicitation_form_sheet.dart';
import 'acp_elicitation_url_sheet.dart';
import 'cursor_block.dart';
import 'terminal_menu_style.dart';

/// Sends a form submission (or URL consent, with `null` content).
typedef AcpElicitationAccept = Future<void> Function(
  String requestKey,
  Map<String, Object?>? content,
);

/// Answers one elicitation without content.
typedef AcpElicitationAnswer = Future<void> Function(String requestKey);

/// Pending agent requests for input, shown in the chat's anchored action area
/// beside permission prompts.
///
/// Each card shows the agent's question and names the agent. Form requests
/// open an answer sheet; URL requests open a consent sheet that shows the
/// full address before anything is opened. Closing either sheet answers
/// nothing: the card stays, and a form keeps its draft until the request is
/// answered or withdrawn. The card's close button cancels the request. If
/// the agent withdraws a request while its sheet is open, the sheet closes
/// and says so.
class AcpElicitationSurface extends StatefulWidget {
  /// Creates an elicitation surface.
  const AcpElicitationSurface({
    required this.agentLabel,
    required this.elicitations,
    required this.awaiting,
    required this.onAccept,
    required this.onDecline,
    required this.onCancel,
    required this.onOpenUrl,
    required this.onDismissAwaiting,
    this.anchorKey,
    this.labelForSession,
    this.titleForScopedTool,
    this.toolTitles = const <String, String>{},
    super.key,
  });

  /// Optional scroll anchor for a decision selected in the activity list.
  final Key? Function(String)? anchorKey;

  /// Display name of the agent asking.
  final String agentLabel;

  /// Identifies the agent that owns a session-scoped request.
  final String? Function(String sessionId)? labelForSession;

  /// Resolves a tool title within its own session.
  final String? Function(String sessionId, String toolId)? titleForScopedTool;

  /// Requests awaiting a decision.
  final List<AcpSessionElicitation> elicitations;

  /// Accepted URL requests the user is finishing in a browser.
  final List<AcpAwaitingElicitation> awaiting;

  /// Accepts a request.
  final AcpElicitationAccept onAccept;

  /// Declines a request.
  final AcpElicitationAnswer onDecline;

  /// Cancels a request.
  final AcpElicitationAnswer onCancel;

  /// Opens a consented URL outside the app. Returns whether it opened.
  final Future<bool> Function(Uri url) onOpenUrl;

  /// Stops showing an awaiting URL request.
  final void Function(String elicitationId) onDismissAwaiting;

  /// Tool-call titles by id, for requests tied to a tool call.
  final Map<String, String> toolTitles;

  @override
  State<AcpElicitationSurface> createState() => _AcpElicitationSurfaceState();
}

/// A sheet open for one request, and what came of it.
final class _OpenReview {
  _OpenReview(this.request);

  /// The request the sheet shows. A later request under the same key is a
  /// different request.
  final AcpElicitationRequest request;

  /// Completes when [request] leaves while its sheet is open.
  final withdrawn = Completer<void>();

  /// Whether an answer from this review reached the agent.
  bool answered = false;

  /// A failure shown in the sheet, shown again if the sheet then closes
  /// along with the request.
  String? failure;

  /// Whether a failure was already shown as a snackbar.
  bool failureShown = false;
}

class _AcpElicitationSurfaceState extends State<AcpElicitationSurface> {
  final _resolving = <String>{};
  // Open sheets by request key.
  final _reviews = <String, _OpenReview>{};
  // Answers in progress by request key, kept while a request is pending.
  final _drafts = <String, AcpElicitationDraft>{};

  @override
  void didUpdateWidget(AcpElicitationSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    final live = {
      for (final item in widget.elicitations) item.requestKey: item.request,
    };
    for (final MapEntry(:key, value: review) in _reviews.entries) {
      if (!identical(live[key], review.request) &&
          !review.withdrawn.isCompleted) {
        review.withdrawn.complete();
      }
    }
    for (final key in [..._drafts.keys]) {
      if (!identical(live[key], _drafts[key]!.request)) {
        _drafts.remove(key)!.release();
      }
    }
  }

  @override
  void dispose() {
    for (final review in _reviews.values) {
      if (!review.withdrawn.isCompleted) review.withdrawn.complete();
    }
    for (final draft in _drafts.values) {
      draft.release();
    }
    super.dispose();
  }

  String _agentFor(AcpSessionElicitation item) =>
      switch (item.request.scope.sessionId) {
        final id? => widget.labelForSession?.call(id) ?? widget.agentLabel,
        null => widget.agentLabel,
      };

  AcpElicitationRequest? _liveRequest(String key) {
    for (final item in widget.elicitations) {
      if (item.requestKey == key) return item.request;
    }
    return null;
  }

  AcpElicitationDraft _draftFor(String key, AcpFormElicitation form) {
    final existing = _drafts[key];
    if (existing != null && identical(existing.request, form)) return existing;
    existing?.release();
    return _drafts[key] = AcpElicitationDraft(form);
  }

  /// Answers from a card or the link sheet; a failure shows as a snackbar.
  Future<bool> _resolve(
    String key,
    AcpElicitationRequest request,
    Future<void> Function() action,
  ) async => await _answer(key, request, action) == null;

  /// Runs [action] to answer [request], pending under [key]. Completes with
  /// `null` on success, or with a message saying what went wrong.
  ///
  /// A failure from an open answer sheet ([fromSheet]) is shown in the
  /// sheet, and again as a snackbar if the sheet then closes along with the
  /// request. Any other failure, including one that lands after its sheet
  /// closed, shows as a snackbar at once.
  Future<String?> _answer(
    String key,
    AcpElicitationRequest request,
    Future<void> Function() action, {
    bool fromSheet = false,
  }) async {
    // A sheet or card left over from an earlier request under the same key
    // must not answer the new one.
    if (!identical(_liveRequest(key), request)) {
      return _fail(
        key,
        request,
        'The agent is no longer waiting for this request.',
        fromSheet: fromSheet,
      );
    }
    if (_resolving.contains(key)) return 'Already sending an answer.';
    _resolving.add(key);
    if (mounted) setState(() {});
    final review = _reviews[key];
    if (review != null && identical(review.request, request)) {
      review.failure = null;
    }
    try {
      await action();
      if (review != null && identical(review.request, request)) {
        review.answered = true;
      }
      unawaited(HapticFeedback.selectionClick());
      return null;
      // The manager reports a request whose session or request is gone as a
      // StateError.
      // ignore: avoid_catching_errors
    } on StateError {
      return _fail(
        key,
        request,
        'The agent is no longer waiting for this request.',
        fromSheet: fromSheet,
      );
    } on Object {
      return _fail(
        key,
        request,
        'Couldn’t send your answer. Try again.',
        fromSheet: fromSheet,
      );
    } finally {
      _resolving.remove(key);
      if (mounted) setState(() {});
    }
  }

  String _fail(
    String key,
    AcpElicitationRequest request,
    String message, {
    required bool fromSheet,
  }) {
    final review = _reviews[key];
    final ownReview = review != null && identical(review.request, request)
        ? review
        : null;
    if (fromSheet && ownReview != null) {
      ownReview.failure = message;
    } else {
      _showMessage(message);
      ownReview?.failureShown = true;
    }
    return message;
  }

  Future<void> _review(AcpSessionElicitation item) async {
    final key = item.requestKey;
    final request = item.request;
    if (_resolving.contains(key) || _reviews.containsKey(key)) return;
    final review = _reviews[key] = _OpenReview(request);
    final withdrawn = review.withdrawn;
    final agent = _agentFor(item);
    try {
      switch (request) {
        case final AcpFormElicitation form:
          await showAcpElicitationFormSheet(
            context,
            agentLabel: agent,
            draft: _draftFor(key, form),
            withdrawn: withdrawn.future,
            onSend: (outcome) => _answer(
              key,
              request,
              fromSheet: true,
              () => switch (outcome) {
                AcpElicitationFormSubmitted(:final content) => widget.onAccept(
                  key,
                  content,
                ),
                AcpElicitationFormDeclined() => widget.onDecline(key),
              },
            ),
          );
        case final AcpUrlElicitation link:
          final outcome = await showAcpElicitationUrlSheet(
            context,
            agentLabel: agent,
            request: link,
            withdrawn: withdrawn.future,
          );
          if (withdrawn.isCompleted || !mounted) break;
          switch (outcome) {
            case AcpElicitationUrlOutcome.open:
              // Consent is sent first; the page opens only once it is.
              if (await _resolve(
                key,
                request,
                () => widget.onAccept(key, null),
              )) {
                await _open(link.url);
              }
            case AcpElicitationUrlOutcome.decline:
              await _resolve(key, request, () => widget.onDecline(key));
            case null:
              // Closed without deciding: the request stays on its card.
              break;
          }
      }
      if (mounted && withdrawn.isCompleted) {
        // The request left while its sheet was open: an answer from the
        // sheet failed and took it along, or the agent withdrew it.
        if (review.failure case final failure?) {
          _showMessage(failure);
        } else if (!review.answered && !review.failureShown) {
          _showMessage('$agent withdrew this request.');
        }
      }
    } finally {
      if (identical(_reviews[key], review)) _reviews.remove(key);
      // The card reflects the draft, such as Continue for a started one.
      if (mounted) setState(() {});
    }
  }

  Future<void> _open(String url) async {
    final review = AcpElicitationUrlReview.of(url);
    final uri = review.uri;
    var opened = false;
    if (review.canOpen && uri != null) {
      try {
        opened = await widget.onOpenUrl(uri);
      } on Object {
        opened = false;
      }
    }
    if (!opened) {
      _showMessage('Couldn’t open your browser. Tap Reopen to try again.');
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    if (widget.elicitations.isEmpty && widget.awaiting.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final awaiting in widget.awaiting)
          Padding(
            key: ValueKey('elicitation-awaiting:${awaiting.elicitationId}'),
            padding: const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
            child: _AwaitingCard(
              key: widget.anchorKey?.call(
                'elicitation-awaiting:${awaiting.elicitationId}',
              ),
              awaiting: awaiting,
              onOpenAgain: () => _open(awaiting.url),
              onDismiss: () => widget.onDismissAwaiting(awaiting.elicitationId),
            ),
          ),
        for (final item in widget.elicitations)
          Padding(
            key: ValueKey('elicitation:${item.requestKey}'),
            padding: const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
            child: _ElicitationCard(
              key: widget.anchorKey?.call('elicitation:${item.requestKey}'),
              agentLabel: _agentFor(item),
              item: item,
              draft: _drafts[item.requestKey],
              toolTitle: switch (item.request.scope.toolCallId) {
                final id? =>
                  item.request.scope.sessionId != null &&
                          widget.titleForScopedTool != null
                      ? widget.titleForScopedTool!(
                          item.request.scope.sessionId!,
                          id,
                        )
                      : widget.toolTitles[id],
                null => null,
              },
              busy: _resolving.contains(item.requestKey),
              onReview: () => _review(item),
              onDecline: () => _resolve(
                item.requestKey,
                item.request,
                () => widget.onDecline(item.requestKey),
              ),
              onCancel: () => _resolve(
                item.requestKey,
                item.request,
                () => widget.onCancel(item.requestKey),
              ),
            ),
          ),
      ],
    );
  }
}

class _CardFrame extends StatelessWidget {
  const _CardFrame({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      liveRegion: true,
      label: label,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 4, 12),
            child: child,
          ),
        ),
      ),
    );
  }
}

class _ElicitationCard extends StatelessWidget {
  const _ElicitationCard({
    super.key,
    required this.agentLabel,
    required this.item,
    required this.draft,
    required this.toolTitle,
    required this.busy,
    required this.onReview,
    required this.onDecline,
    required this.onCancel,
  });

  final String agentLabel;
  final AcpSessionElicitation item;
  final AcpElicitationDraft? draft;
  final String? toolTitle;
  final bool busy;
  final VoidCallback onReview;
  final VoidCallback onDecline;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final request = item.request;
    final link = request is AcpUrlElicitation ? request : null;
    final review = link?.review;
    final mono = AcpChatTypography.monoStyleOf(context)
        .copyWith(color: scheme.onSurfaceVariant, fontSize: 12);
    final String prompt;
    final String byline;
    final String primary;
    final String secondary;
    String? detail;
    var caution = false;
    if (link != null) {
      prompt = request.message.trim().isNotEmpty
          ? request.message.trim()
          : '$agentLabel wants you to open a page';
      byline = '$agentLabel · link';
      primary = 'Review link';
      secondary = 'Decline';
      detail = review!.host.isEmpty ? link.url : review.host;
      caution = !review.canOpen || review.needsAcknowledgement;
    } else {
      final form = request as AcpFormElicitation;
      final questionnaire =
          draft?.questionnaire ?? AcpElicitationQuestionnaire.of(form);
      final questions = questionnaire.questions;
      final message = form.message.trim();
      switch (questionnaire.layout) {
        case AcpElicitationLayout.form:
          prompt = message.isNotEmpty
              ? message
              : '$agentLabel needs your input';
          byline = switch (questions.length) {
            0 => agentLabel,
            1 => '$agentLabel · 1 field',
            final count => '$agentLabel · $count fields',
          };
          detail = toolTitle;
        case AcpElicitationLayout.single:
          prompt = questions.single.prompt;
          byline = '$agentLabel · question';
        case AcpElicitationLayout.paged:
          prompt = questions.first.prompt;
          byline = '$agentLabel · ${questions.length} questions';
      }
      primary = draft?.isStarted ?? false ? 'Continue' : 'Answer';
      secondary = questionnaire.layout == AcpElicitationLayout.paged
          ? 'Skip all'
          : 'Skip';
    }
    return _CardFrame(
      label: '$byline. $prompt',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        prompt,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontSize: 15,
                          height: 1.35,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        byline,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: mono,
                      ),
                      if (detail != null && detail.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Row(
                          children: [
                            if (caution) ...[
                              Icon(
                                Icons.warning_amber_rounded,
                                size: 14,
                                color: scheme.tertiary,
                                semanticLabel: 'Check this address',
                              ),
                              const SizedBox(width: FluttyTheme.spacingXs),
                            ],
                            Expanded(
                              child: Text(
                                detail,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: mono,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              MenuAnchor(
                childFocusNode: TerminalMenuStyles.anchorFocusNode,
                style: TerminalMenuStyles.menuStyle(context),
                menuChildren: [
                  MenuItemButton(
                    leadingIcon: Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                    onPressed: busy ? null : onCancel,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text('Cancel request'),
                        Text(
                          'Dismiss without answering',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                builder: (context, controller, child) => IconButton(
                  tooltip: 'More actions',
                  icon: const Icon(Icons.more_horiz, size: 20),
                  color: scheme.onSurfaceVariant,
                  onPressed: busy
                      ? null
                      : () {
                          if (controller.isOpen) {
                            controller.close();
                          } else {
                            controller.open();
                          }
                        },
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: FluttyTheme.spacingSm,
            runSpacing: FluttyTheme.spacingXs,
            children: [
              FilledButton(
                onPressed: busy ? null : onReview,
                child: Text(primary),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: scheme.onSurfaceVariant,
                ),
                onPressed: busy ? null : onDecline,
                child: Text(secondary),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AwaitingCard extends StatelessWidget {
  const _AwaitingCard({
    super.key,
    required this.awaiting,
    required this.onOpenAgain,
    required this.onDismiss,
  });

  final AcpAwaitingElicitation awaiting;
  final VoidCallback onOpenAgain;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final host = awaiting.host;
    return _CardFrame(
      label: 'Waiting for you to finish in your browser',
      child: Row(
        children: [
          SizedBox.square(
            dimension: 20,
            child: Center(child: CursorBlock(color: scheme.primary, size: 10)),
          ),
          const SizedBox(width: FluttyTheme.spacingSm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Continue in browser',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall,
                ),
                if (host.isNotEmpty)
                  Text(
                    host,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AcpChatTypography.monoStyleOf(context)
                        .copyWith(color: scheme.onSurfaceVariant, fontSize: 12),
                  ),
              ],
            ),
          ),
          TextButton(onPressed: onOpenAgain, child: const Text('Reopen')),
          IconButton(
            tooltip: 'Stop waiting',
            icon: const Icon(Icons.close, size: 20),
            color: scheme.onSurfaceVariant,
            visualDensity: VisualDensity.compact,
            onPressed: onDismiss,
          ),
        ],
      ),
    );
  }
}
