/// The non-visual state and behaviour behind the ACP composer.
library;

import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:mime/mime.dart';

import '../../domain/models/acp_attachment.dart';
import '../../domain/models/acp_composer_draft.dart';
import '../../domain/models/acp_content.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_timeline.dart';
import '../../domain/models/acp_updates.dart';
import '../../domain/models/acp_writer_lease.dart';
import '../../domain/models/monkeymux_acp_bridge.dart';
import '../../domain/services/acp_attachment_service.dart';
import '../../domain/services/acp_session_manager.dart';
import '../models/acp_slash_command.dart';
import '../widgets/acp_markdown_virtualization.dart'
    show acpUserTextLineCount, shouldCollapseAcpUserText;
import 'acp_turn_recovery.dart';

export '../../domain/models/acp_composer_draft.dart'
    show AcpRestoredDraftNotice;
export '../widgets/acp_markdown_virtualization.dart'
    show kAcpLargePasteThresholdChars, kAcpLargePasteThresholdLines;

/// Whether [text] is large enough to collapse out of the editable field.
bool shouldCollapseAcpComposerPaste(String text) =>
    shouldCollapseAcpUserText(text);

/// Launches a command with the sharing choice made at submission time.
typedef AcpShellCommandHandler = bool Function(
  String command, {
  required bool sendToAgent,
});

/// Runs an app command with the trimmed text following its slash token.
typedef AcpClientCommandHandler = void Function(
  AcpAvailableCommand command,
  String arguments,
);

/// Coarse activity of the composer's primary action.
enum AcpComposerActivity {
  /// Nothing is in flight; the primary action sends.
  idle,

  /// Attachments are being prepared before submission.
  preparing,

  /// A prompt is being submitted to the agent.
  sending,

  /// The agent is streaming a response.
  streaming,

  /// A cancellation is in progress.
  cancelling,
}

/// Category of a content-free composer error.
enum AcpComposerErrorKind {
  /// An attachment could not be added or prepared.
  attachment,

  /// The prompt could not be submitted.
  send,
}

/// A safe, content-free composer error.
@immutable
class AcpComposerError {
  /// Creates a composer error.
  const AcpComposerError(
    this.kind,
    this.message, {
    this.attachmentFailure,
    this.inlineOnly = false,
  });

  /// Whether the attachment must remain inline through retries.
  final bool inlineOnly;

  /// Error category.
  final AcpComposerErrorKind kind;

  /// Short, content-free explanation.
  final String message;

  /// The attachment failure category, when [kind] is
  /// [AcpComposerErrorKind.attachment].
  final AcpAttachmentFailure? attachmentFailure;

  /// Whether this error can be resolved by uploading attachments to the
  /// private remote directory instead of embedding them inline.
  bool get isUploadRecoverable =>
      !inlineOnly &&
      (attachmentFailure == AcpAttachmentFailure.inlineSizeLimit ||
          attachmentFailure == AcpAttachmentFailure.imageSizeLimit ||
          attachmentFailure == AcpAttachmentFailure.audioSizeLimit ||
          attachmentFailure == AcpAttachmentFailure.unsupportedCapability);

  @override
  bool operator ==(Object other) =>
      other is AcpComposerError &&
      other.kind == kind &&
      other.message == message &&
      other.attachmentFailure == attachmentFailure &&
      other.inlineOnly == inlineOnly;

  @override
  int get hashCode => Object.hash(kind, message, attachmentFailure, inlineOnly);
}

/// Preparation status of a single composer attachment.
enum AcpComposerAttachmentStatus {
  /// Selected and waiting to be sent.
  ready,

  /// Currently uploading during preparation.
  uploading,

  /// Preparation failed; the attachment can be retried or removed.
  failed,
}

/// An ordered attachment draft held by the composer.
@immutable
class AcpComposerAttachment {
  /// Creates a composer attachment view model.
  const AcpComposerAttachment({
    required this.id,
    required this.candidate,
    this.fallback = AcpAttachmentFallback.reject,
    this.status = AcpComposerAttachmentStatus.ready,
    this.progress,
    this.errorMessage,
  });

  /// Stable local identifier for keying and updates.
  final String id;

  /// The selected attachment source.
  final AcpAttachmentCandidate candidate;

  /// Behaviour when the attachment cannot be embedded inline.
  final AcpAttachmentFallback fallback;

  /// Current preparation status.
  final AcpComposerAttachmentStatus status;

  /// Upload progress fraction in `0.0`–`1.0`, when uploading and known.
  final double? progress;

  /// Content-free failure explanation, when [status] is failed.
  final String? errorMessage;

  /// User-visible file name.
  String get name => candidate.name;

  /// Whether this attachment resolves to an image, for thumbnail rendering.
  bool get isImage => (candidate.mimeType ?? '').startsWith('image/');

  /// Whether this attachment looks like audio, from its MIME type or name.
  bool get isAudio =>
      (candidate.mimeType ?? lookupMimeType(candidate.name) ?? '').startsWith(
        'audio/',
      );

  /// Whether this is full prompt text represented by a compact paste chip.
  bool get isPastedText => candidate.isPastedText;

  /// Returns a copy with the provided fields replaced.
  AcpComposerAttachment copyWith({
    AcpAttachmentFallback? fallback,
    AcpComposerAttachmentStatus? status,
    double? progress,
    bool clearProgress = false,
    String? errorMessage,
    bool clearError = false,
  }) => AcpComposerAttachment(
    id: id,
    candidate: candidate,
    fallback: fallback ?? this.fallback,
    status: status ?? this.status,
    progress: clearProgress ? null : (progress ?? this.progress),
    errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
  );
}

/// Identifies the session and active turn targeted when steering a draft.
@immutable
final class AcpSteeringTarget {
  /// Creates a steering target for [sessionKey] and its active turn.
  const AcpSteeringTarget({
    required this.sessionKey,
    required this.turnToken,
    required this.turnGeneration,
    required this.rebindGeneration,
  });

  /// Session that owned the active turn when steering was requested.
  final AcpSessionKey sessionKey;

  /// Active turn token reported by [AcpSessionState.activeTurnToken].
  final int turnToken;

  /// Local composer turn counter at the moment steering was requested.
  final int turnGeneration;

  /// Local composer session-rebind counter when steering was requested.
  final int rebindGeneration;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSteeringTarget &&
          sessionKey == other.sessionKey &&
          turnToken == other.turnToken &&
          turnGeneration == other.turnGeneration &&
          rebindGeneration == other.rebindGeneration;

  @override
  int get hashCode =>
      Object.hash(sessionKey, turnToken, turnGeneration, rebindGeneration);
}

/// Holds and coordinates the multiline text, ordered attachments, preparation
/// progress, slash-command query, and send/cancel lifecycle for one ACP
/// session's composer.
///
/// Sending is atomic: it snapshots the current text and attachments, prepares
/// the ACP content blocks through [AcpAttachmentPreparationService], and queues
/// them with [AcpSessionManager.prompt]. Once queued, the submitted draft clears
/// immediately so the user can type steering or follow-up text while the active
/// turn continues. Failed submissions are restored without dropping newer text.
/// A prompt whose answer was lost, or whose turn the user stopped, is offered
/// back through [turnRecovery] instead, since the agent may already have run
/// it.
class AcpComposerController extends ChangeNotifier {
  /// Creates a composer controller for [sessionKey].
  AcpComposerController({
    required AcpSessionManager manager,
    required AcpSessionKey sessionKey,
    AcpAttachmentPreparationService preparationService =
        const AcpAttachmentPreparationService(),
    AcpAttachmentUploader? Function()? uploaderBuilder,
    AcpSessionState? initialSession,
    AcpShellCommandHandler? onShellCommand,
    this.onSideChat,
  }) : _manager = manager,
       _sessionKey = sessionKey,
       _preparationService = preparationService,
       _uploaderBuilder = uploaderBuilder,
       _session = initialSession,
       _onShellCommand = onShellCommand {
    _recomputeSlash();
  }

  final AcpSessionManager _manager;

  /// The session this composer submits prompts to.
  AcpSessionKey get sessionKey => _sessionKey;

  AcpSessionKey _sessionKey;

  final AcpAttachmentPreparationService _preparationService;
  final AcpAttachmentUploader? Function()? _uploaderBuilder;

  AcpSessionState? _session;
  List<AcpAvailableCommand> _clientCommands = const <AcpAvailableCommand>[];
  AcpClientCommandHandler? _onClientCommand;
  AcpShellCommandHandler? _onShellCommand;

  /// Opens a separate conversation. False leaves the draft for another try.
  final Future<bool> Function(String question)? onSideChat;
  bool _openingSideChat = false;

  static const _sideCommands = [
    AcpAvailableCommand(
      name: 'ask',
      description: 'Ask a question in a side chat',
    ),
    AcpAvailableCommand(name: 'btw', description: 'Ask in a side chat'),
    AcpAvailableCommand(name: 'wtf', description: 'Ask in a side chat'),
    AcpAvailableCommand(name: 'side', description: 'Ask in a side chat'),
  ];

  /// A leading side command must never enter the main prompt or steer queue.
  bool get isSideChat => _sideChatCommand(_text) != null;

  static String? _sideChatCommand(String draft) {
    final name = _leadingCommandName(draft)?.toLowerCase();
    if (name == null) return null;
    return _sideCommands.any((command) => command.name == name) ? name : null;
  }

  /// Check the resulting draft before a paste can hide the command or its
  /// arguments in an attachment destined for the main chat.
  bool keepPasteInline(String draft) =>
      (supportsShellCommands && draft.startsWith('!')) ||
      _sideChatCommand(draft) != null ||
      _clientCommandForDraft(draft) != null;

  var _sendingPaused = false;
  var _text = '';
  var _caret = 0;
  var _selectionCollapsed = true;
  final List<AcpComposerAttachment> _attachments = <AcpComposerAttachment>[];
  var _nextAttachmentId = 0;

  var _sendState = _SendState.idle;
  AcpAttachmentCancellationToken? _cancellation;
  Completer<void>? _stopAttachment;
  AcpSessionKey? _preparingExpectedSessionKey;
  AcpComposerError? _error;
  var _turnGeneration = 0;
  var _rebindGeneration = 0;
  var _pauseGeneration = 0;

  // A rejected prompt's draft, held while a newer send is still preparing so
  // that send's clear cannot wipe the restored text and attachments.
  /// Rejected drafts waiting for the in-flight send to clear the field,
  /// oldest first; every one of them is merged back once it does.
  final List<
    ({AcpSubmittedDraft draft, AcpComposerError? error, bool retryable})
  >
  _pendingRestores = [];

  AcpSlashQuery? _slashQuery;
  List<AcpAvailableCommand> _slashCommands = const <AcpAvailableCommand>[];

  var _submissions = 0;
  var _retryableFailure = false;
  var _maybeSentRestored = false;
  AcpTurnRecovery? _turnRecovery;

  final Map<String, _QueuedSubmission> _queuedSubmissions =
      <String, _QueuedSubmission>{};
  String? _editingQueuedMessageId;

  /// Whether an edit is being handed to the session, which can send the
  /// edited prompt before that returns.
  var _savingQueuedEdit = false;

  /// What the prompt being edited held when it was opened, to tell whether
  /// the user changed it.
  var _editingOriginalText = '';
  var _editingOriginalAttachmentIds = const <String>[];
  _StashedDraft? _stashedDraft;
  List<AcpContentBlock> _editingPreservedBlocks = const <AcpContentBlock>[];

  AcpRestoredDraftNotice? _restoredDraftNotice;

  var _disposed = false;

  /// The current multiline composer text.
  String get text => _text;

  /// The current caret offset within [text].
  int get caret => _caret;

  /// Whether the composer's text selection is currently collapsed at [caret].
  bool get isSelectionCollapsed => _selectionCollapsed;

  /// The ordered attachment drafts.
  List<AcpComposerAttachment> get attachments =>
      List<AcpComposerAttachment>.unmodifiable(_attachments);

  /// The latest content-free error, if any.
  AcpComposerError? get error => _error;

  /// Prompts that can be put back in the draft after the agent's answer was
  /// lost or the user stopped the last turn.
  AcpTurnRecovery? get turnRecovery => _turnRecovery;

  /// Whether the draft restored after a confirmed send failure can be sent
  /// again as is. A lost answer never qualifies: the agent may have run it,
  /// and neither do several restored prompts with too many attachments to
  /// send together.
  bool get canRetryFailedPrompt =>
      _retryableFailure &&
      _error?.kind == AcpComposerErrorKind.send &&
      canSend &&
      _attachments.length <= limits.maxCount;

  /// Set while a draft that came back from storage has not yet been sent,
  /// emptied, or dismissed.
  AcpRestoredDraftNotice? get restoredDraftNotice => _restoredDraftNotice;

  /// The local message id of the queued prompt currently being edited, or
  /// `null` when composing a new message.
  String? get editingQueuedMessageId => _editingQueuedMessageId;

  /// Whether the composer is editing an existing queued prompt in-place.
  bool get isEditingQueuedPrompt => _editingQueuedMessageId != null;

  /// The current text and attachments, for saving the draft.
  ///
  /// While editing a queued prompt, this returns the unsent draft stashed
  /// before editing began so draft persistence never overwrites it with the
  /// queued message's text.
  AcpComposerDraftSnapshot get draftSnapshot =>
      _stashedDraft?.toSnapshot() ??
      AcpComposerDraftSnapshot(
        text: _text,
        caret: _caret,
        attachments: [
          for (final attachment in _attachments)
            AcpAttachmentDraft(
              candidate: attachment.candidate,
              fallback: attachment.fallback,
            ),
        ],
      );

  /// The ranked slash-command matches for the active query.
  List<AcpAvailableCommand> get slashCommands => _slashCommands;

  /// Whether a slash-command picker should currently be shown.
  bool get isSlashActive => _slashQuery != null && _slashCommands.isNotEmpty;

  /// Whether leading `!` shell commands are enabled on this composer.
  bool get supportsShellCommands => _onShellCommand != null;

  /// Whether the draft runs in an inline terminal.
  bool get isShellCommandMode =>
      !isEditingQueuedPrompt &&
      _onShellCommand != null &&
      _text.startsWith('!');

  /// A single bang shares the finished transcript. Two keep it in the chat.
  bool get sendsShellOutput => isShellCommandMode && !_text.startsWith('!!');

  /// The script verbatim after the mode prefix. In `! !cmd`, the separator
  /// keeps the shell's negation distinct from the private `!!` prefix.
  String get shellCommandText {
    if (!isShellCommandMode) return '';
    final prefixLength = _text.startsWith('!!') || _text.startsWith('! !')
        ? 2
        : 1;
    return _text.substring(prefixLength);
  }

  /// Attachment safety and resource limits in effect.
  AcpAttachmentLimits get limits => _preparationService.limits;

  /// Whether at least one more attachment can be added.
  bool get canAddAttachment => _attachments.length < limits.maxCount;

  /// The prompt content capabilities advertised by the current session.
  AcpPromptCapabilities get promptCapabilities =>
      _session?.capabilities.prompt ?? const AcpPromptCapabilities();

  /// The coarse activity state of the primary action.
  AcpComposerActivity get activity {
    if (_sendState == _SendState.preparing) {
      return AcpComposerActivity.preparing;
    }
    return switch (_session?.promptStatus) {
      AcpPromptStatus.sending => AcpComposerActivity.sending,
      AcpPromptStatus.streaming => AcpComposerActivity.streaming,
      AcpPromptStatus.cancelling => AcpComposerActivity.cancelling,
      AcpPromptStatus.idle || null => AcpComposerActivity.idle,
    };
  }

  /// Whether the primary action should currently render as a stop control.
  bool get isBusy => activity != AcpComposerActivity.idle;

  /// Whether the composer currently holds text or attachments to send.
  bool get hasContent =>
      _text.trim().isNotEmpty ||
      _attachments.isNotEmpty ||
      _editingPreservedBlocks.isNotEmpty;

  /// Whether the session is connected and ready to accept a prompt.
  bool get isSessionReady => _session?.status == AcpConnectionStatus.ready;

  /// Whether a new session is still being set up and will run what is sent
  /// now once it is ready.
  bool get queuesUntilReady => _session?.queuesPromptsDuringSetup ?? false;

  /// Whether the primary action can send or queue the current draft right now.
  ///
  /// In leading `!` shell mode, a non-empty command can run directly even while
  /// the agent is busy or still setting up. Otherwise, while a new session is
  /// set up, a draft is queued for when it is ready; attachments wait until the
  /// agent has said what content it accepts, since that decides how they are
  /// sent.
  bool get canSend {
    if (_sendState != _SendState.idle || _sendingPaused) {
      return false;
    }
    if (isShellCommandMode) {
      return _session?.remoteWriter == null &&
          shellCommandText.trim().isNotEmpty;
    }
    return hasContent &&
        (_attachments.isEmpty || _stopAttachment == null) &&
        (isSessionReady ||
            (queuesUntilReady &&
                (_attachments.isEmpty || _session!.initialization != null)));
  }

  /// Whether this draft can be offered to the active turn as a steer.
  bool get canSteerDraft =>
      canSend &&
      !isEditingQueuedPrompt &&
      !isShellCommandMode &&
      !isSideChat &&
      _clientCommandForDraft(_text) == null &&
      (_session?.canSteerQueuedPrompt ?? false);

  /// Captures the current session and active turn for a steering request, or
  /// returns `null` if the draft cannot steer right now.
  AcpSteeringTarget? captureSteeringTarget() {
    if (!canSteerDraft) return null;
    final session = _session;
    if (session == null) return null;
    return AcpSteeringTarget(
      sessionKey: _sessionKey,
      turnToken: session.activeTurnToken,
      turnGeneration: _turnGeneration,
      rebindGeneration: _rebindGeneration,
    );
  }

  /// Whether this composer is still bound to the session captured in [target].
  bool matchesSteeringSession(AcpSteeringTarget target) =>
      _sessionKey == target.sessionKey &&
      _rebindGeneration == target.rebindGeneration;

  /// Whether this composer is still targeting the same session and active turn
  /// captured in [target], and that turn can still take a steer.
  bool matchesSteeringTarget(AcpSteeringTarget target) =>
      matchesSteeringSession(target) &&
      _turnGeneration == target.turnGeneration &&
      _session?.activeTurnToken == target.turnToken &&
      (_session?.canSteerQueuedPrompt ?? false);

  /// Whether sending is held while the chat hands over to another session.
  bool get sendingPaused => _sendingPaused;

  set sendingPaused(bool value) {
    if (_sendingPaused == value) return;
    _sendingPaused = value;
    if (value) {
      _pauseGeneration++;
      if (_sendState == _SendState.preparing) {
        _cancellation?.cancel();
      }
    }
    if (!_disposed) notifyListeners();
  }

  /// Whether the in-flight action can be cancelled.
  bool get canCancel =>
      _sendState == _SendState.preparing ||
      activity == AcpComposerActivity.sending ||
      activity == AcpComposerActivity.streaming;

  /// Whether the draft currently accepts edits.
  ///
  /// Active agent turns never lock the next draft. Only local attachment
  /// preparation briefly locks mutation of the snapshot being prepared.
  bool get isEditable => !_disposed && _sendState == _SendState.idle;

  /// Updates the composer text and caret, recomputing the slash query.
  void setText(String value, {int? caret, bool selectionCollapsed = true}) {
    if (!isEditable) {
      return;
    }
    final nextCaret = (caret ?? value.length).clamp(0, value.length);
    if (value == _text &&
        nextCaret == _caret &&
        selectionCollapsed == _selectionCollapsed) {
      return;
    }
    _text = value;
    _caret = nextCaret;
    _selectionCollapsed = selectionCollapsed;
    _clearRestoredNoticeWhenEmpty();
    _recomputeSlash();
    notifyListeners();
  }

  /// Puts a saved draft back in the composer. It is never sent: the user
  /// still has to send it.
  ///
  /// Saved text goes before anything typed in the meantime, and saved
  /// attachments before current ones, up to the attachment limit. With a
  /// [notice], the composer shows that the draft was restored; attachments
  /// over the limit are added to its unavailable attachments, and the notice
  /// records whether anything of [draft] came back at all.
  ///
  /// Returns `false`, changing nothing, while a send is being prepared.
  bool restoreDraft(
    AcpComposerDraftSnapshot draft, {
    AcpRestoredDraftNotice? notice,
  }) {
    if (!isEditable || isEditingQueuedPrompt) {
      return false;
    }
    if (draft.text.trim().isNotEmpty) {
      final hadText = _text.trim().isNotEmpty;
      _text = hadText ? '${draft.text}\n\n$_text' : draft.text;
      _caret = hadText ? _text.length : draft.caret.clamp(0, _text.length);
      _selectionCollapsed = true;
    }
    final room = (limits.maxCount - _attachments.length).clamp(
      0,
      draft.attachments.length,
    );
    _attachments.insertAll(0, <AcpComposerAttachment>[
      for (final attachment in draft.attachments.take(room))
        AcpComposerAttachment(
          id: 'att-${_nextAttachmentId++}',
          candidate: attachment.candidate,
          fallback: attachment.fallback,
        ),
    ]);
    if (notice != null) {
      final dropped = draft.attachments.skip(room);
      _restoredDraftNotice = AcpRestoredDraftNotice(
        unavailableAttachmentCount:
            notice.unavailableAttachmentCount + dropped.length,
        unavailableAttachmentNames: [
          ...notice.unavailableAttachmentNames,
          for (final attachment in dropped) attachment.candidate.name,
        ],
        fromEarlierRun: notice.fromEarlierRun,
        draftRestored: draft.text.trim().isNotEmpty || room > 0,
      );
    }
    _recomputeSlash();
    notifyListeners();
    return true;
  }

  /// Hides the restored-draft notice, keeping the draft.
  void dismissRestoredDraftNotice() {
    if (_restoredDraftNotice == null) {
      return;
    }
    _restoredDraftNotice = null;
    notifyListeners();
  }

  void _clearRestoredNoticeWhenEmpty() {
    if (!hasContent) {
      _restoredDraftNotice = null;
    }
  }

  /// Applies the latest session snapshot, refreshing derived state.
  ///
  /// Callers wire this to the session's state stream so slash commands, prompt
  /// capabilities, and the streaming/idle activity stay live.
  ///
  /// Listeners are only notified when something the composer reads changed:
  /// a streaming pump that touches only the timeline is ignored.
  void updateSession(AcpSessionState? session) {
    if (_applySession(session)) {
      notifyListeners();
    }
  }

  bool _applySession(AcpSessionState? session) {
    final previous = _session;
    _session = session;
    final previousStreaming =
        previous?.promptStatus == AcpPromptStatus.streaming;
    final nextStreaming = session?.promptStatus == AcpPromptStatus.streaming;
    if ((previousStreaming && !nextStreaming) ||
        previous?.activeTurnToken != session?.activeTurnToken ||
        previous?.key != session?.key) {
      _turnGeneration++;
    }
    // Snapshots re-wrap the command list, so compare contents rather than
    // list identity; the commands themselves are reused between snapshots.
    final commandsChanged = !listEquals(
      previous?.availableCommands,
      session?.availableCommands,
    );
    if (commandsChanged) {
      _recomputeSlash();
    }
    final previousPrompt = previous?.capabilities.prompt;
    final prompt = session?.capabilities.prompt;
    final recovery = _turnRecovery?.afterSessionUpdate(
      previous: previous,
      session: session,
      latestSubmission: _submissions,
    );
    final recoveryChanged = !identical(recovery, _turnRecovery);
    _turnRecovery = recovery;
    var editingChanged = false;
    final editingId = _editingQueuedMessageId;
    final editedSubmission = editingId == null
        ? null
        : _queuedSubmissions[editingId];
    if (editingId != null &&
        editedSubmission != null &&
        session != null &&
        !_savingQueuedEdit &&
        _sendState == _SendState.idle &&
        session.timeline.entries.any(
          (entry) => entry is AcpMessageEntry && entry.messageId == editingId,
        )) {
      // The host sends queued prompts itself, and sent this one as it was:
      // before it heard the prompt was open here, or while this device was
      // away too long to keep its hold on it.
      _leaveEditKeepingChanges(editingId);
      _recomputeSlash();
      editingChanged = true;
    } else if (editingId != null && editedSubmission == null) {
      final stillQueued =
          session != null &&
          session.timeline.queuedPrompts.any(
            (prompt) => prompt.messageId == editingId,
          );
      final heldElsewhere =
          session?.transportState?.status ==
          MonkeyMuxAcpTransportStatus.heldElsewhere;
      if (!stillQueued &&
          !_savingQueuedEdit &&
          (heldElsewhere || _sendState == _SendState.idle)) {
        if (heldElsewhere) {
          // Another device took input while editing a queued prompt created
          // before this composer existed: preserve the user's edits alongside
          // the stashed draft instead of discarding them.
          final editedText = _text;
          final editedAttachments = [
            for (final attachment in _attachments)
              attachment.copyWith(
                status: AcpComposerAttachmentStatus.ready,
                clearProgress: true,
                clearError: true,
              ),
          ];
          _exitEditingQueuedPrompt(
            restoreStashedDraft: true,
            expectedMessageId: editingId,
          );
          if (_error == null || _error == _sendFailedError) {
            _error = _heldElsewhereError;
          }
          _noteRestoreRetryable(true);
          _restoreInSendOrder(editedText, editedAttachments, ++_submissions);
        } else {
          _leaveEditKeepingChanges(editingId);
        }
        _recomputeSlash();
        editingChanged = true;
      }
    }
    return editingChanged ||
        recoveryChanged ||
        commandsChanged ||
        previous?.status != session?.status ||
        (previous?.remoteWriter == null) != (session?.remoteWriter == null) ||
        (previous?.initialization == null) !=
            (session?.initialization == null) ||
        previous?.promptStatus != session?.promptStatus ||
        previous?.canSteerQueuedPrompt != session?.canSteerQueuedPrompt ||
        previousPrompt?.image != prompt?.image ||
        previousPrompt?.audio != prompt?.audio ||
        previousPrompt?.embeddedContext != prompt?.embeddedContext;
  }

  /// Rebinds this draft to [sessionKey] after a resumed ACP session recreates
  /// its expired remote bridge.
  void rebindSession(
    AcpSessionKey sessionKey, {
    required AcpSessionState? session,
  }) {
    final keyChanged = _sessionKey != sessionKey;
    _sessionKey = sessionKey;
    if (keyChanged) {
      _rebindGeneration++;
      _turnGeneration++;
      if (_preparingExpectedSessionKey != null &&
          _preparingExpectedSessionKey != sessionKey) {
        _cancellation?.cancel();
      }
    }
    _applySession(session);
    notifyListeners();
  }

  /// Checks the whole shared item before changing any part of a draft.
  String? sharedDraftProblem(
    AcpMemoryAttachmentCandidate? file, {
    String text = '',
  }) {
    if (!isSessionReady) return 'Connect to this agent first.';
    if (!isEditable ||
        isEditingQueuedPrompt ||
        _session?.remoteWriter != null) {
      return 'Finish editing or sending first.';
    }
    if (isShellCommandMode ||
        isSideChat ||
        _clientCommandForDraft(_text) != null) {
      return 'Finish the current command first.';
    }
    if (file != null) {
      final used = _attachments.fold<int>(
        0,
        (sum, item) => sum + (item.candidate.sizeBytes ?? 0),
      );
      if (!canAddAttachment ||
          file.bytes.length > limits.maxFileBytes ||
          used + file.bytes.length > limits.maxTotalBytes) {
        return 'Remove an attachment to make room.';
      }
    }
    // Send reserves the complete prompt text first. Include the separator
    // and literal prefix that will actually be added to this draft.
    final prompt = _textWithShare(text).trim();
    var remaining =
        limits.effectiveMaxTotalEmbeddedBytes - utf8.encode(prompt).length;
    var frameBytes = 4096 + utf8.encode(jsonEncode(prompt)).length;
    const tooLarge =
        'This draft would be too large to send. Shorten it or remove an attachment.';
    if (remaining < 0) return tooLarge;
    for (final (candidate, fallback) in [
      for (final item in _attachments) (item.candidate, item.fallback),
      if (file != null) (file, AcpAttachmentFallback.reject),
    ]) {
      try {
        final size = _preparationService.inlinePayloadBytes(
          candidate,
          promptCapabilities,
          fallback: fallback,
          remainingEmbeddedWireBytes: remaining,
        );
        remaining -= size.embeddedWireBytes;
        frameBytes += 1024 + size.frameBytes;
        if (frameBytes > acpPromptQueueMaxBytes) return tooLarge;
      } on AcpAttachmentException catch (error) {
        if (error.failure == AcpAttachmentFailure.inlineSizeLimit) {
          return candidate == file
              ? 'This file is too large for this draft. Choose SFTP to upload it.'
              : tooLarge;
        }
        if (candidate != file) {
          return 'Check the existing attachments before adding this share.';
        }
        return switch (error.failure) {
          AcpAttachmentFailure.invalidUtf8 =>
            'This file isn’t UTF-8. Upload it with SFTP.',
          AcpAttachmentFailure.unsupportedCapability => error.message,
          _ => 'This file can’t be added. Choose another destination.',
        };
      }
    }
    return null;
  }

  String _textWithShare(String text) {
    if (text.isEmpty) return _text;
    final separator = _text.isEmpty ? '' : '\n\n';
    final literal =
        _text.trim().isEmpty &&
        (text.startsWith('!') || text.trimLeft().startsWith('/'));
    final addition = literal ? 'Shared text\n$text' : text;
    return '$_text$separator$addition';
  }

  /// Appends an external share verbatim, keeping it out of shell and slash
  /// command mode. There is deliberately no send or queue operation here.
  bool appendShare(String text, AcpMemoryAttachmentCandidate? file) {
    if (sharedDraftProblem(file, text: text) != null) return false;
    if (file != null && !addAttachment(file.asInlineOnly())) {
      return false;
    }
    if (text.isNotEmpty) setText(_textWithShare(text));
    return true;
  }

  /// Adds [candidate] as an ordered attachment.
  ///
  /// Obvious oversize selections (whose reported size already exceeds the
  /// per-file limit) and count-limit violations are rejected here, before the
  /// UI accepts them, and surface a content-free [error].
  bool addAttachment(AcpAttachmentCandidate candidate) {
    if (!isEditable) {
      return false;
    }
    if (!canAddAttachment) {
      _setError(
        const AcpComposerError(
          AcpComposerErrorKind.attachment,
          'You can attach up to the allowed number of files.',
        ),
      );
      return false;
    }
    final size = candidate.sizeBytes;
    if (size != null && size > limits.maxFileBytes) {
      _setError(
        const AcpComposerError(
          AcpComposerErrorKind.attachment,
          'That file is too large to attach.',
        ),
      );
      return false;
    }
    _attachments.add(
      AcpComposerAttachment(
        id: 'att-${_nextAttachmentId++}',
        candidate: candidate,
      ),
    );
    _error = null;
    notifyListeners();
    return true;
  }

  /// Reports that a file, photo or audio picker failed before returning files.
  void reportAttachmentPickFailed() => _setError(
    const AcpComposerError(
      AcpComposerErrorKind.attachment,
      'Could not add the attachment. Try again.',
    ),
  );

  /// Collapses a large clipboard insertion into an attachment-like text chip.
  bool addPastedText(String text) {
    if (!isEditable || text.isEmpty) return false;
    final bytes = Uint8List.fromList(utf8.encode(text));
    if (bytes.length > limits.maxFileBytes) {
      _setError(
        const AcpComposerError(
          AcpComposerErrorKind.attachment,
          'That pasted text is too large to send.',
        ),
      );
      return false;
    }
    final lineCount = acpUserTextLineCount(text);
    return addAttachment(
      AcpAttachmentCandidate.memory(
        name: lineCount == 1 ? 'Pasted text' : 'Pasted text · $lineCount lines',
        bytes: bytes,
        mimeType: kAcpPastedTextMimeType,
      ),
    );
  }

  /// Removes the attachment with [id].
  void removeAttachment(String id) {
    if (!isEditable) {
      return;
    }
    final before = _attachments.length;
    _attachments.removeWhere((attachment) => attachment.id == id);
    if (_attachments.length != before) {
      if (_error == _restoreOverLimitError &&
          _attachments.length <= limits.maxCount) {
        _error = _sendFailedError;
      }
      _clearRestoredNoticeWhenEmpty();
      notifyListeners();
    }
  }

  /// Clears a failed attachment's error so it is retried on the next send.
  void retryAttachment(String id) {
    if (!isEditable) {
      return;
    }
    final index = _attachments.indexWhere((attachment) => attachment.id == id);
    if (index < 0) {
      return;
    }
    _attachments[index] = _attachments[index].copyWith(
      status: AcpComposerAttachmentStatus.ready,
      clearError: true,
      clearProgress: true,
    );
    notifyListeners();
  }

  /// Marks eligible attachments to fall back to a private remote upload.
  ///
  /// The UI calls this only after an explicit user confirmation, so a large or
  /// unsupported attachment is never uploaded off-device without consent.
  void enableRemoteUploadFallback() {
    if (!isEditable || _attachments.isEmpty) {
      return;
    }
    for (var i = 0; i < _attachments.length; i++) {
      if (_attachments[i].candidate.inlineOnly) continue;
      _attachments[i] = _attachments[i].copyWith(
        fallback: AcpAttachmentFallback.remoteUpload,
        status: AcpComposerAttachmentStatus.ready,
        clearError: true,
      );
    }
    _error = null;
    notifyListeners();
  }

  /// Sets the handler invoked when the user runs a leading `!` shell command.
  ///
  /// Returning `true` clears the composer text while leaving any staged
  /// attachments untouched for the next agent prompt.
  void setShellCommandHandler(AcpShellCommandHandler? onRun) {
    final hadHandler = _onShellCommand != null;
    _onShellCommand = onRun;
    if (_disposed) return;
    if (hadHandler != (onRun != null)) {
      _recomputeSlash();
      notifyListeners();
    }
  }

  /// Sets the commands this app runs itself, such as `/resume`.
  ///
  /// They are offered in the slash picker ahead of the agent's own commands
  /// and replace an agent command with the same name. Choosing one runs it
  /// without arguments. Only sending the draft passes the trimmed argument
  /// text to [onRun]. Neither action sends a prompt to the agent.
  void setClientCommands(
    List<AcpAvailableCommand> commands,
    AcpClientCommandHandler onRun,
  ) {
    _onClientCommand = onRun;
    if (const ListEquality<String>().equals(
      [for (final command in _clientCommands) command.name],
      [for (final command in commands) command.name],
    )) {
      return;
    }
    _clientCommands = List<AcpAvailableCommand>.unmodifiable(commands);
    if (_disposed) return;
    _recomputeSlash();
    notifyListeners();
  }

  static String? _leadingCommandName(String draft) {
    final text = draft.trimLeft();
    if (!text.startsWith('/')) return null;
    final end = text.indexOf(RegExp(r'\s'));
    return text.substring(1, end < 0 ? text.length : end);
  }

  AcpAvailableCommand? _clientCommandForDraft(String draft) {
    final name = _leadingCommandName(draft);
    if (name == null) return null;
    return _clientCommands.where((command) => command.name == name).firstOrNull;
  }

  void _runClientCommand(AcpAvailableCommand command, String arguments) {
    _text = '';
    _caret = 0;
    _selectionCollapsed = true;
    _recomputeSlash();
    notifyListeners();
    _onClientCommand?.call(command, arguments);
  }

  /// Inserts [command] for the active slash token, or runs it when it is one
  /// of this app's own commands at the start of the prompt.
  void selectSlashCommand(AcpAvailableCommand command) {
    if (!isEditable) {
      return;
    }
    final isLeadingCommand = _slashQuery != null
        ? _text.substring(0, _slashQuery!.start).trim().isEmpty
        : _text.trim().isEmpty;
    if (_clientCommands.contains(command)) {
      if (isEditingQueuedPrompt || !isLeadingCommand) {
        return;
      }
      _runClientCommand(command, '');
      return;
    }
    final insertion = applySlashCommand(
      fullText: _text,
      command: command,
      caret: _caret,
    );
    _text = insertion.text;
    _caret = insertion.caret;
    _selectionCollapsed = true;
    _recomputeSlash();
    notifyListeners();
  }

  /// Dismisses the slash-command picker without changing the text.
  void dismissSlash() {
    if (_slashQuery == null && _slashCommands.isEmpty) {
      return;
    }
    _slashQuery = null;
    _slashCommands = const <AcpAvailableCommand>[];
    notifyListeners();
  }

  /// Loads a queued prompt into the composer so saving replaces it in-place
  /// instead of queueing a second copy.
  ///
  /// Returns `false` when the composer is preparing a send or the prompt is no
  /// longer queued (or is currently steering).
  bool beginEditingQueuedPrompt(String localMessageId) {
    if (!isEditable) {
      return false;
    }
    if (_editingQueuedMessageId == localMessageId) {
      return true;
    }
    final content = _manager.beginEditingQueuedPrompt(
      sessionKey,
      localMessageId,
    );
    if (content == null) {
      return false;
    }
    _stashedDraft ??= _StashedDraft(
      text: _text,
      caret: _caret,
      attachments: List<AcpComposerAttachment>.of(_attachments),
      restoredDraftNotice: _restoredDraftNotice,
      lastRestore: _lastRestore,
      error: _error,
      retryableFailure: _retryableFailure,
      maybeSentRestored: _maybeSentRestored,
    );
    _editingQueuedMessageId = localMessageId;
    _restoredDraftNotice = null;
    _lastRestore = null;
    _error = null;
    _retryableFailure = false;
    _maybeSentRestored = false;
    _attachments.clear();

    final tracked = _queuedSubmissions[localMessageId];
    if (tracked != null) {
      _text = tracked.text;
      _caret = _text.length;
      _selectionCollapsed = true;
      _attachments.addAll(
        tracked.attachments.map(
          (attachment) => attachment.copyWith(
            status: AcpComposerAttachmentStatus.ready,
            clearProgress: true,
            clearError: true,
          ),
        ),
      );
      _editingPreservedBlocks = const <AcpContentBlock>[];
    } else {
      final textParts = <String>[];
      final preserved = <AcpContentBlock>[];
      for (final block in content) {
        final audience = block.annotations?.audience ?? const <String>[];
        final assistantOnly =
            audience.contains('assistant') && !audience.contains('user');
        if (assistantOnly) continue;
        if (block case AcpTextContent(:final text)) {
          if (text.isNotEmpty) textParts.add(text);
        } else {
          preserved.add(block);
        }
      }
      _text = textParts.join('\n\n');
      _caret = _text.length;
      _selectionCollapsed = true;
      _editingPreservedBlocks = List<AcpContentBlock>.unmodifiable(preserved);
    }
    _editingOriginalText = _text;
    _editingOriginalAttachmentIds = [
      for (final attachment in _attachments) attachment.id,
    ];
    _recomputeSlash();
    notifyListeners();
    return true;
  }

  /// Leaves queued-message edit mode without modifying the queued prompt and
  /// restores whatever unsent draft was in the composer beforehand.
  void cancelEditingQueuedPrompt() {
    final messageId = _editingQueuedMessageId;
    if (messageId == null || !isEditable) {
      return;
    }
    _exitEditingQueuedPrompt(restoreStashedDraft: true);
    _manager.endEditingQueuedPrompt(sessionKey, messageId);
    _recomputeSlash();
    notifyListeners();
  }

  /// Cancels one queued prompt so it is removed from the queue and never sent.
  bool cancelQueuedPrompt(String localMessageId) {
    if (_disposed) {
      return false;
    }
    final editingThis = _editingQueuedMessageId == localMessageId;
    if (editingThis && _sendState == _SendState.preparing) {
      _cancellation?.cancel();
    }
    final cancelled = _manager.cancelQueuedPrompt(sessionKey, localMessageId);
    if (cancelled && editingThis && isEditable) {
      _exitEditingQueuedPrompt(restoreStashedDraft: true);
      _recomputeSlash();
      notifyListeners();
    }
    return cancelled;
  }

  /// Leaves edit mode for the queued prompt [editingId], which can no longer
  /// be changed: it was sent as it was, or it is gone. What the user changed
  /// in it stays in the composer, ahead of the draft they set aside to edit
  /// it, with the reason.
  void _leaveEditKeepingChanges(String editingId) {
    final changed =
        _text != _editingOriginalText ||
        !listEquals([
          for (final attachment in _attachments) attachment.id,
        ], _editingOriginalAttachmentIds);
    final editedText = _text;
    final editedAttachments = [
      for (final attachment in _attachments)
        attachment.copyWith(
          status: AcpComposerAttachmentStatus.ready,
          clearProgress: true,
          clearError: true,
        ),
    ];
    _exitEditingQueuedPrompt(
      restoreStashedDraft: true,
      expectedMessageId: editingId,
    );
    if (!changed) return;
    _text = _text.isEmpty ? editedText : '$editedText\n\n$_text';
    _caret = editedText.length;
    _selectionCollapsed = true;
    _attachments.insertAll(0, editedAttachments);
    if (_error == null || _error == _sendFailedError) {
      _error = _editTooLateError;
    }
  }

  void _exitEditingQueuedPrompt({
    required bool restoreStashedDraft,
    String? expectedMessageId,
  }) {
    if (_editingQueuedMessageId == null ||
        (expectedMessageId != null &&
            _editingQueuedMessageId != expectedMessageId)) {
      return;
    }
    final stashed = _stashedDraft;
    _editingQueuedMessageId = null;
    _stashedDraft = null;
    _editingPreservedBlocks = const <AcpContentBlock>[];
    if (!restoreStashedDraft) {
      return;
    }
    if (stashed != null) {
      _text = stashed.text;
      _caret = stashed.caret.clamp(0, _text.length);
      _selectionCollapsed = true;
      _attachments
        ..clear()
        ..addAll(stashed.attachments);
      _restoredDraftNotice = stashed.restoredDraftNotice;
      _lastRestore = stashed.lastRestore;
      _error = stashed.error;
      _retryableFailure = stashed.retryableFailure;
      _maybeSentRestored = stashed.maybeSentRestored;
    } else {
      _text = '';
      _caret = 0;
      _selectionCollapsed = true;
      _attachments.clear();
      _restoredDraftNotice = null;
      _lastRestore = null;
      _error = null;
      _retryableFailure = false;
      _maybeSentRestored = false;
    }
  }

  /// Clears the current error.
  void clearError() {
    if (_error == null) {
      return;
    }
    _error = null;
    notifyListeners();
  }

  /// Atomically snapshots and submits the current composer contents.
  ///
  /// Returns `true` as soon as the prompt is accepted into the bounded local
  /// session queue, or `false` when preparation/submission failed before it
  /// could be queued. When [expectedSessionKey] is given and the composer
  /// rebinds to another session before submission, preparation aborts without
  /// submitting and leaves the draft intact. [onQueued] receives the submitted
  /// session and local message identifier, if the prompt entered the queue.
  Future<bool> send({
    AcpSessionKey? expectedSessionKey,
    void Function(AcpSessionKey key, String localMessageId)? onQueued,
  }) async {
    if (!canSend) {
      return false;
    }
    if (expectedSessionKey != null && _sessionKey != expectedSessionKey) {
      return false;
    }
    final editingMessageId = _editingQueuedMessageId;
    final preservedBlocks = _editingPreservedBlocks;
    if (_sideChatCommand(_text) case final command?) {
      if (_openingSideChat) return false;
      final open = onSideChat;
      if (open == null || !isSessionReady) {
        _setError(
          const AcpComposerError(
            AcpComposerErrorKind.send,
            'Side chat is unavailable. Connect to an agent first.',
          ),
        );
        return false;
      }
      // Side chat takes only the question. Leave attachments for the main chat.
      final draft = _text;
      final question = draft.trimLeft().substring(1 + command.length).trim();
      final key = _sessionKey;
      _openingSideChat = true;
      try {
        final used = await open(question);
        // A side question never saves, cancels or clears a pending edit.
        if (used &&
            !_disposed &&
            editingMessageId == null &&
            !isEditingQueuedPrompt &&
            key == _sessionKey &&
            _text == draft) {
          _error = null;
          setText('');
        }
        return used;
      } finally {
        _openingSideChat = false;
      }
    }
    // Both kinds of shell run leave staged attachments for the next prompt.
    if (editingMessageId == null) {
      if (isShellCommandMode) {
        final command = shellCommandText;
        final handler = _onShellCommand;
        if (command.isEmpty || handler == null) {
          return false;
        }
        if (!handler(command, sendToAgent: sendsShellOutput) || _disposed) {
          return false;
        }
        _text = '';
        _caret = 0;
        _selectionCollapsed = true;
        _error = null;
        _clearRestoredNoticeWhenEmpty();
        _recomputeSlash();
        notifyListeners();
        return true;
      }
      if (_clientCommandForDraft(_text) case final command?) {
        final arguments = _text
            .trimLeft()
            .substring(1 + command.name.length)
            .trim();
        _runClientCommand(command, arguments);
        return true;
      }
    }

    final snapshotText = _text.trim();
    final snapshotAttachments = List<AcpComposerAttachment>.of(_attachments);
    final draft = AcpPromptDraft(<AcpPromptDraftItem>[
      if (snapshotText.isNotEmpty) AcpPromptTextDraft(snapshotText),
      for (final attachment in snapshotAttachments)
        AcpAttachmentDraft(
          candidate: attachment.candidate,
          fallback: attachment.fallback,
        ),
    ]);

    final startRebindGeneration = _rebindGeneration;
    final startPauseGeneration = _pauseGeneration;
    bool abortedByTransition() =>
        _sendingPaused ||
        _pauseGeneration != startPauseGeneration ||
        (expectedSessionKey != null &&
            (_sessionKey != expectedSessionKey ||
                _rebindGeneration != startRebindGeneration));

    final cancellation = AcpAttachmentCancellationToken();
    _cancellation = cancellation;
    _preparingExpectedSessionKey = expectedSessionKey;
    _error = null;
    _retryableFailure = false;
    _maybeSentRestored = false;
    _sendState = _SendState.preparing;
    _markAttachments(AcpComposerAttachmentStatus.ready, clearError: true);
    notifyListeners();

    List<AcpContentBlock> content;
    try {
      final preparation = draft.items.isEmpty
          ? null
          : _preparationService.prepare(
              draft: draft,
              capabilities: promptCapabilities,
              uploader: _uploaderBuilder?.call(),
              cancellationToken: cancellation,
              onUploadProgress: (progress) {
                if (cancellation.isCancelled ||
                    (editingMessageId != null &&
                        _editingQueuedMessageId != editingMessageId) ||
                    abortedByTransition()) {
                  return;
                }
                _onUploadProgress(progress);
              },
            );
      final prepared = preparation == null
          ? const <AcpContentBlock>[]
          : await (snapshotAttachments.isEmpty
                ? preparation
                : _waitForAttachment(preparation));
      content = preservedBlocks.isEmpty
          ? prepared
          : <AcpContentBlock>[...prepared, ...preservedBlocks];
    } on AcpAttachmentException catch (exception) {
      if (_disposed) {
        return false;
      }
      _cancellation = null;
      _preparingExpectedSessionKey = null;
      _sendState = _SendState.idle;
      if (abortedByTransition()) {
        _markAttachments(
          AcpComposerAttachmentStatus.ready,
          clearProgress: true,
          clearError: true,
        );
        _applyPendingRestore();
        notifyListeners();
        return false;
      }
      if (editingMessageId != null &&
          _editingQueuedMessageId != editingMessageId) {
        _markAttachments(
          AcpComposerAttachmentStatus.ready,
          clearProgress: true,
        );
        _applyPendingRestore();
        notifyListeners();
        return false;
      }
      _applyAttachmentFailure(exception);
      if (editingMessageId != null &&
          _session != null &&
          !_session!.timeline.queuedPrompts.any(
            (prompt) => prompt.messageId == editingMessageId,
          )) {
        _exitEditingQueuedPrompt(
          restoreStashedDraft: true,
          expectedMessageId: editingMessageId,
        );
        _recomputeSlash();
      }
      _applyPendingRestore();
      notifyListeners();
      return false;
    } on Object {
      if (_disposed) {
        return false;
      }
      _cancellation = null;
      _preparingExpectedSessionKey = null;
      _sendState = _SendState.idle;
      if (abortedByTransition()) {
        _markAttachments(
          AcpComposerAttachmentStatus.ready,
          clearProgress: true,
          clearError: true,
        );
        _applyPendingRestore();
        notifyListeners();
        return false;
      }
      if (editingMessageId != null &&
          _editingQueuedMessageId != editingMessageId) {
        _markAttachments(
          AcpComposerAttachmentStatus.ready,
          clearProgress: true,
        );
        _applyPendingRestore();
        notifyListeners();
        return false;
      }
      _markAttachments(AcpComposerAttachmentStatus.ready, clearProgress: true);
      _error = const AcpComposerError(
        AcpComposerErrorKind.send,
        'Your message could not be prepared. Try again.',
      );
      _applyPendingRestore();
      notifyListeners();
      return false;
    }

    if (_disposed) {
      return false;
    }
    _cancellation = null;
    _preparingExpectedSessionKey = null;
    _sendState = _SendState.idle;
    _markAttachments(AcpComposerAttachmentStatus.ready, clearProgress: true);

    if (abortedByTransition()) {
      _applyPendingRestore();
      notifyListeners();
      return false;
    }

    if (editingMessageId != null) {
      if (_editingQueuedMessageId != editingMessageId) {
        _applyPendingRestore();
        notifyListeners();
        return false;
      }
      final bool replaced;
      _savingQueuedEdit = true;
      try {
        replaced = _manager.replaceQueuedPromptWithMcpUiModelContext(
          sessionKey,
          editingMessageId,
          content,
        );
      } on AcpPromptQueueFullException {
        if (_disposed) {
          return false;
        }
        _error = _queueFullEditError;
        _applyPendingRestore();
        notifyListeners();
        return false;
      } on Object {
        if (_disposed) {
          return false;
        }
        _error = _sendFailedError;
        _applyPendingRestore();
        notifyListeners();
        return false;
      } finally {
        _savingQueuedEdit = false;
      }
      if (_disposed) {
        return replaced;
      }
      if (!replaced) {
        // Sent, removed, or open on another device first.
        _leaveEditKeepingChanges(editingMessageId);
        _applyPendingRestore();
        _recomputeSlash();
        notifyListeners();
        return false;
      }
      final tracked = _queuedSubmissions[editingMessageId];
      if (tracked != null) {
        tracked
          ..text = snapshotText
          ..attachments = snapshotAttachments;
      }
      _exitEditingQueuedPrompt(
        restoreStashedDraft: true,
        expectedMessageId: editingMessageId,
      );
      _applyPendingRestore();
      _recomputeSlash();
      notifyListeners();
      return true;
    }

    String? queuedMessageId;
    final Future<AcpPromptResult> promptFuture;
    final submittedKey = sessionKey;
    try {
      promptFuture = _manager.promptWithMcpUiModelContext(
        submittedKey,
        content,
        onQueued: (id) => queuedMessageId = id,
      );
    } on Object {
      if (_disposed) {
        return false;
      }
      _error = _sendFailedError;
      _applyPendingRestore();
      notifyListeners();
      return false;
    }

    if (_disposed) {
      return true;
    }
    _text = '';
    _caret = 0;
    _selectionCollapsed = true;
    _attachments.clear();
    _error = null;
    if (_turnRecovery?.withdrawnBySend ?? false) _turnRecovery = null;
    _restoredDraftNotice = null;
    _applyPendingRestore();
    _recomputeSlash();
    notifyListeners();
    final submission = _QueuedSubmission(
      text: snapshotText,
      attachments: snapshotAttachments,
      submission: ++_submissions,
    );
    if (queuedMessageId != null) {
      _queuedSubmissions[queuedMessageId!] = submission;
    }
    unawaited(
      _observePromptResult(
        promptFuture,
        submission,
        localMessageId: queuedMessageId,
      ),
    );
    if (queuedMessageId case final id?) {
      onQueued?.call(submittedKey, id);
    }
    return true;
  }

  Future<void> _observePromptResult(
    Future<AcpPromptResult> promptFuture,
    _QueuedSubmission submission, {
    String? localMessageId,
  }) async {
    try {
      final result = await promptFuture;
      if (!_disposed &&
          result.stopReason == AcpStopReason.cancelled &&
          submission.submission == _submissions) {
        // An earlier lost or failed prompt still on offer keeps its more
        // cautious wording, with the stopped prompt added after it.
        final previous = _turnRecovery;
        final keepPrevious = previous != null && !previous.withdrawnBySend;
        _turnRecovery = AcpTurnRecovery(
          kind: keepPrevious ? previous.kind : AcpTurnRecoveryKind.cancelled,
          drafts: _inSendOrder([
            if (keepPrevious) ...previous.drafts,
            (
              text: submission.text,
              attachments: submission.attachments,
              submission: submission.submission,
            ),
          ]),
          submission: _submissions,
        );
        notifyListeners();
      }
    } on Object catch (error) {
      // A prompt left in the host's queue when its chat closed is still
      // sent: it is no failure, and restoring it would send it twice.
      if (error is AcpPromptStaysQueuedException) return;
      // A queued prompt the user explicitly cancelled must disappear quietly
      // without restoring text or showing an error.
      if (error is AcpQueuedPromptCancelledException) {
        if (!_disposed &&
            localMessageId != null &&
            _editingQueuedMessageId == localMessageId &&
            isEditable) {
          _exitEditingQueuedPrompt(restoreStashedDraft: true);
          _recomputeSlash();
          notifyListeners();
        }
        return;
      }
      // A prompt that reached the agent keeps running after another device
      // takes the chat; restoring it would invite sending it twice. One
      // queued during a setup that failed comes back here, attachments and
      // all, unless its chat already took it back as text.
      if (_disposed ||
          (error is AcpPromptReturnedException && !error.claim()) ||
          (error is AcpInputHeldElsewhereException && error.delivered)) {
        return;
      }
      // Another device took the chat: the prompt goes back in the draft with
      // the reason. Only one that never left this device can be retried as
      // is; one written to a connection that dropped may have run.
      final AcpComposerError? reason;
      final bool retryable;
      if (error is AcpInputHeldElsewhereException) {
        final maybeSent = error.delivery == AcpInputDelivery.unknown;
        reason = maybeSent ? _maybeSentElsewhereError : _heldElsewhereError;
        retryable = !maybeSent;
      } else {
        final failure = classifyAcpPromptFailure(error);
        if (failure != AcpPromptFailure.refused) {
          // The agent may have acted on it: keep the prompt out of the draft so
          // it is not resent by reflex, and offer it back explicitly, together
          // with any earlier prompt still waiting there.
          final previous = _turnRecovery;
          _turnRecovery = AcpTurnRecovery(
            kind: failure == AcpPromptFailure.lost
                ? AcpTurnRecoveryKind.unconfirmed
                : AcpTurnRecoveryKind.failedMidTurn,
            drafts: _inSendOrder([
              if (previous != null && !previous.withdrawnBySend)
                ...previous.drafts,
              (
                text: submission.text,
                attachments: submission.attachments,
                submission: submission.submission,
              ),
            ]),
            submission: _submissions,
          );
          notifyListeners();
          return;
        }
        reason = null;
        retryable = true;
      }
      if (localMessageId != null && _editingQueuedMessageId == localMessageId) {
        // The prompt the user was actively editing came back (e.g. writer
        // takeover or setup failure). Restore the stashed draft (including any
        // earlier refused prompts) and merge the user's in-progress edits in
        // send order instead of duplicating the pre-edit snapshot.
        final editedText = _text;
        final editedAttachments = [
          for (final attachment in _attachments)
            attachment.copyWith(
              status: AcpComposerAttachmentStatus.ready,
              clearProgress: true,
              clearError: true,
            ),
        ];
        _exitEditingQueuedPrompt(
          restoreStashedDraft: true,
          expectedMessageId: localMessageId,
        );
        if (reason != null && (_error == null || _error == _sendFailedError)) {
          _error = reason;
        }
        _noteRestoreRetryable(retryable);
        _restoreInSendOrder(
          editedText,
          editedAttachments,
          submission.submission,
        );
        _recomputeSlash();
        notifyListeners();
        return;
      }
      if (_sendState != _SendState.idle) {
        // A newer send is still preparing and will clear the draft when it
        // finishes; restore after that so the rejected draft survives.
        _pendingRestores.add((
          draft: (
            text: submission.text,
            attachments: submission.attachments,
            submission: submission.submission,
          ),
          error: reason,
          retryable: retryable,
        ));
        return;
      }
      if (isEditingQueuedPrompt) {
        _restoreIntoStashedDraft(
          submission.text,
          submission.attachments,
          submission.submission,
          error: reason,
          retryable: retryable,
        );
        notifyListeners();
        return;
      }
      _error = reason;
      _noteRestoreRetryable(retryable);
      _restoreInSendOrder(
        submission.text,
        submission.attachments,
        submission.submission,
      );
      _recomputeSlash();
      notifyListeners();
    } finally {
      if (localMessageId != null) {
        _queuedSubmissions.remove(localMessageId);
      }
    }
  }

  /// [drafts] oldest first, whatever order their turns ended in.
  static List<AcpSubmittedDraft> _inSendOrder(List<AcpSubmittedDraft> drafts) =>
      drafts..sort((a, b) => a.submission.compareTo(b.submission));

  /// Records whether the draft can be resent as is once a returned prompt is
  /// merged into it. A prompt that may have run keeps the draft from being
  /// resent by reflex until the next send, whatever comes back after it.
  void _noteRestoreRetryable(bool retryable) {
    if (!retryable) _maybeSentRestored = true;
    _retryableFailure = !_maybeSentRestored;
  }

  static const _heldElsewhereError = AcpComposerError(
    AcpComposerErrorKind.send,
    'Another device took this chat before your message was sent.',
  );

  static const _maybeSentElsewhereError = AcpComposerError(
    AcpComposerErrorKind.send,
    'Another device took this chat. Your message may not have been sent.',
  );

  static const _restoreLimitError = AcpComposerError(
    AcpComposerErrorKind.attachment,
    'Remove some attachments to restore the rest of the prompt.',
  );

  static const _sendFailedError = AcpComposerError(
    AcpComposerErrorKind.send,
    'Your message could not be sent. Try again.',
  );

  static const _editTooLateError = AcpComposerError(
    AcpComposerErrorKind.send,
    'This message could no longer be changed. Your edit is kept here.',
  );

  static const _queueFullEditError = AcpComposerError(
    AcpComposerErrorKind.send,
    'Your edited message is too large for the queue. Remove some attachments '
    'or shorten it.',
  );

  static const _restoreOverLimitError = AcpComposerError(
    AcpComposerErrorKind.attachment,
    'Your messages could not be sent, and together they have too many '
    'attachments. Remove some to send again.',
  );

  /// Shows why a restored draft could not be sent: the send error, unless
  /// several restored prompts together carry too many attachments to resend.
  void _reportRestore() {
    _error = _attachments.length > limits.maxCount
        ? _restoreOverLimitError
        : (_error ?? _sendFailedError);
  }

  /// Resends the draft restored after a confirmed failure.
  Future<bool> retryFailedPrompt() async =>
      canRetryFailedPrompt && await send();

  /// Puts the prompts offered by [turnRecovery] back into the draft, ahead of
  /// anything typed since. Prompts whose attachments would exceed the
  /// attachment limit stay offered.
  void editLastPrompt() {
    final recovery = _turnRecovery;
    if (recovery == null || !isEditable) {
      return;
    }
    if (isEditingQueuedPrompt) {
      cancelEditingQueuedPrompt();
    }
    var room = limits.maxCount - _attachments.length;
    final restored = <AcpSubmittedDraft>[];
    final kept = <AcpSubmittedDraft>[];
    for (final draft in recovery.drafts) {
      if (kept.isEmpty && draft.attachments.length <= room) {
        restored.add(draft);
        room -= draft.attachments.length;
      } else {
        kept.add(draft);
      }
    }
    _turnRecovery = kept.isEmpty
        ? null
        : AcpTurnRecovery(
            kind: recovery.kind,
            drafts: kept,
            submission: recovery.submission,
            resumedSubmission:
                kept.any(
                  (draft) => draft.submission == recovery.resumedSubmission,
                )
                ? recovery.resumedSubmission
                : null,
          );
    if (kept.isNotEmpty) {
      _error = _restoreLimitError;
    } else if (_error == _restoreLimitError) {
      _error = null;
    }
    for (final draft in restored.reversed) {
      _mergeDraft(draft.text, draft.attachments);
    }
    _recomputeSlash();
    notifyListeners();
  }

  /// Dismisses the offer to restore [turnRecovery].
  void dismissTurnRecovery() {
    if (_turnRecovery == null) {
      return;
    }
    _turnRecovery = null;
    notifyListeners();
  }

  /// The refused prompts restored since the draft was last edited, in send
  /// order, with the draft they produced and the text typed before the first
  /// of them.
  ({String text, String typed, List<_RestoredPrompt> prompts})? _lastRestore;

  ({
    String text,
    int caret,
    ({String text, String typed, List<_RestoredPrompt> prompts}) lastRestore,
  })
  _mergeInSendOrder({
    required String currentText,
    required int currentCaret,
    required List<AcpComposerAttachment> currentAttachments,
    required ({String text, String typed, List<_RestoredPrompt> prompts})?
    lastRestore,
    required String snapshotText,
    required List<AcpComposerAttachment> snapshotAttachments,
    required int submission,
  }) {
    final continuing = lastRestore != null && lastRestore.text == currentText;
    final prompts = continuing ? [...lastRestore.prompts] : <_RestoredPrompt>[];
    final typed = continuing ? lastRestore.typed : currentText;
    final currentIds = currentAttachments
        .map((attachment) => attachment.id)
        .toSet();
    final added = [
      for (final attachment in snapshotAttachments)
        if (!currentIds.contains(attachment.id)) attachment,
    ];
    var position = prompts.indexWhere((p) => p.submission > submission);
    if (position < 0) position = prompts.length;
    // After the earlier prompts' attachments still attached, located by id:
    // attachments may have been removed since, so an index could be stale.
    final earlierIds = {
      for (final prompt in prompts.take(position)) ...prompt.attachmentIds,
    };
    final insertAt =
        currentAttachments.lastIndexWhere(
          (attachment) => earlierIds.contains(attachment.id),
        ) +
        1;
    currentAttachments.insertAll(insertAt, added);
    prompts.insert(position, (
      submission: submission,
      text: snapshotText,
      attachmentIds: {for (final attachment in added) attachment.id},
    ));
    final texts = [
      for (final prompt in prompts)
        if (prompt.text.isNotEmpty) prompt.text,
    ];
    var nextText = currentText;
    var nextCaret = currentCaret;
    if (texts.isNotEmpty) {
      nextText = [...texts, if (typed.trim().isNotEmpty) typed].join('\n\n');
      nextCaret = nextText.length;
    }
    return (
      text: nextText,
      caret: nextCaret,
      lastRestore: (text: nextText, typed: typed, prompts: prompts),
    );
  }

  /// Merges a refused prompt back into the draft. While the draft is
  /// unchanged since the last restore, the refused prompts are kept in the
  /// order they were sent, whatever order their failures arrive in: a queued
  /// prompt refused at once can come back before an earlier prompt that
  /// fails later. A failure the current send already reported stays
  /// visible; otherwise the send error is shown.
  void _restoreInSendOrder(
    String snapshotText,
    List<AcpComposerAttachment> snapshotAttachments,
    int submission,
  ) {
    final merged = _mergeInSendOrder(
      currentText: _text,
      currentCaret: _caret,
      currentAttachments: _attachments,
      lastRestore: _lastRestore,
      snapshotText: snapshotText,
      snapshotAttachments: snapshotAttachments,
      submission: submission,
    );
    _text = merged.text;
    _caret = merged.caret;
    _selectionCollapsed = true;
    _reportRestore();
    _lastRestore = merged.lastRestore;
  }

  /// Merges an unrelated refused prompt into the stashed unsent draft while
  /// another queued prompt is being edited, keeping the edit buffer clean.
  void _restoreIntoStashedDraft(
    String snapshotText,
    List<AcpComposerAttachment> snapshotAttachments,
    int submission, {
    required AcpComposerError? error,
    required bool retryable,
  }) {
    final stashed = _stashedDraft ??= _StashedDraft(
      text: '',
      caret: 0,
      attachments: <AcpComposerAttachment>[],
      restoredDraftNotice: null,
    );
    if (error case final reason?
        when stashed.error == null || stashed.error == _sendFailedError) {
      stashed.error = reason;
    }
    if (!retryable) stashed.maybeSentRestored = true;
    stashed.retryableFailure = !stashed.maybeSentRestored;
    final merged = _mergeInSendOrder(
      currentText: stashed.text,
      currentCaret: stashed.caret,
      currentAttachments: stashed.attachments,
      lastRestore: stashed.lastRestore,
      snapshotText: snapshotText,
      snapshotAttachments: snapshotAttachments,
      submission: submission,
    );
    stashed
      ..text = merged.text
      ..caret = merged.caret
      ..lastRestore = merged.lastRestore
      ..error = stashed.attachments.length > limits.maxCount
          ? _restoreOverLimitError
          : (stashed.error ?? _sendFailedError);
  }

  void _mergeDraft(
    String snapshotText,
    List<AcpComposerAttachment> snapshotAttachments,
  ) {
    if (snapshotText.isNotEmpty) {
      _text = _text.trim().isEmpty ? snapshotText : '$snapshotText\n\n$_text';
      _caret = _text.length;
      _selectionCollapsed = true;
    }
    final currentIds = _attachments.map((attachment) => attachment.id).toSet();
    _attachments.insertAll(
      0,
      snapshotAttachments.where(
        (attachment) => !currentIds.contains(attachment.id),
      ),
    );
  }

  void _applyPendingRestore() {
    if (_pendingRestores.isEmpty) {
      return;
    }
    // Through the same bookkeeping as a refusal handled while idle, so a
    // prompt refused after these still comes back after them.
    final restores = List.of(_pendingRestores);
    _pendingRestores.clear();
    for (final restore in restores) {
      if (isEditingQueuedPrompt) {
        _restoreIntoStashedDraft(
          restore.draft.text,
          restore.draft.attachments,
          restore.draft.submission,
          error: restore.error,
          retryable: restore.retryable,
        );
        continue;
      }
      // A newer send's own failure stays; the generic send error gives way
      // to the reason another device took the chat.
      if (restore.error case final reason?
          when _error == null || _error == _sendFailedError) {
        _error = reason;
      }
      _noteRestoreRetryable(restore.retryable);
      _restoreInSendOrder(
        restore.draft.text,
        restore.draft.attachments,
        restore.draft.submission,
      );
    }
  }

  // Stop releases the draft at once, even if the file reader or SFTP
  // server has not answered. Wait for cleanup before preparing another
  // attachment, but allow text messages meanwhile.
  Future<List<AcpContentBlock>> _waitForAttachment(
    Future<List<AcpContentBlock>> preparation,
  ) {
    final stop = _stopAttachment = Completer<void>();
    return Future.any([
      preparation.whenComplete(() {
        _stopAttachment = null;
        if (stop.isCompleted && !_disposed) notifyListeners();
      }),
      stop.future.then(
        (_) => throw const AcpAttachmentException(
          AcpAttachmentFailure.cancelled,
          'Attachment preparation was cancelled.',
        ),
      ),
    ]);
  }

  /// Cancels the in-flight preparation or streaming turn.
  Future<void> cancel() async {
    if (_disposed) {
      return;
    }
    if (_sendState == _SendState.preparing) {
      _cancellation?.cancel();
      if (_stopAttachment case final stop? when !stop.isCompleted) {
        stop.complete();
      }
      return;
    }
    if (_stopAttachment != null && !canCancel) return;
    await _manager.cancelPrompt(sessionKey);
  }

  void _onUploadProgress(AcpAttachmentUploadProgress progress) {
    if (_disposed || _sendState != _SendState.preparing) {
      return;
    }
    final index = progress.attachmentIndex;
    if (index < 0 || index >= _attachments.length) {
      return;
    }
    final total = progress.totalBytes;
    final fraction = total != null && total > 0
        ? (progress.bytesTransferred / total).clamp(0.0, 1.0)
        : null;
    _attachments[index] = _attachments[index].copyWith(
      status: AcpComposerAttachmentStatus.uploading,
      progress: fraction,
      clearProgress: fraction == null,
    );
    notifyListeners();
  }

  void _applyAttachmentFailure(AcpAttachmentException exception) {
    if (exception.failure == AcpAttachmentFailure.cancelled) {
      _markAttachments(
        AcpComposerAttachmentStatus.ready,
        clearProgress: true,
        clearError: true,
      );
      return;
    }
    _markAttachments(AcpComposerAttachmentStatus.failed, clearProgress: true);
    _setError(
      AcpComposerError(
        AcpComposerErrorKind.attachment,
        exception.message,
        attachmentFailure: exception.failure,
        inlineOnly: exception.inlineOnly,
      ),
    );
  }

  void _markAttachments(
    AcpComposerAttachmentStatus status, {
    bool clearProgress = false,
    bool clearError = false,
  }) {
    for (var i = 0; i < _attachments.length; i++) {
      _attachments[i] = _attachments[i].copyWith(
        status: status,
        clearProgress: clearProgress,
        clearError: clearError,
      );
    }
  }

  void _recomputeSlash() {
    if (isShellCommandMode || !_selectionCollapsed) {
      _slashQuery = null;
      _slashCommands = const <AcpAvailableCommand>[];
      return;
    }
    final query = parseSlashQuery(_text, caret: _caret);
    _slashQuery = query;
    if (query == null) {
      _slashCommands = const <AcpAvailableCommand>[];
      return;
    }
    final isLeadingCommand = _text.substring(0, query.start).trim().isEmpty;
    final clientCommands = isEditingQueuedPrompt || !isLeadingCommand
        ? const <AcpAvailableCommand>[]
        : _clientCommands;
    final sideCommands = onSideChat != null && isLeadingCommand
        ? _sideCommands
        : const <AcpAvailableCommand>[];
    final clientNames = {
      for (final command in clientCommands) command.name,
      for (final command in sideCommands) command.name,
    };
    _slashCommands = matchSlashCommands(query.query, [
      ...clientCommands,
      // Keep one entry for / and offer the aliases as the user types them.
      for (final command in sideCommands)
        if (command == _sideCommands.first ||
            (query.query.isNotEmpty &&
                command.name.startsWith(query.query.toLowerCase())))
          command,
      for (final command
          in _session?.availableCommands ?? const <AcpAvailableCommand>[])
        if (!clientNames.contains(command.name)) command,
    ], matchDescription: isLeadingCommand);
  }

  void _setError(AcpComposerError error) {
    _error = error;
    notifyListeners();
  }

  @override
  void dispose() {
    final editingMessageId = _editingQueuedMessageId;
    _editingQueuedMessageId = null;
    _stashedDraft = null;
    _editingPreservedBlocks = const <AcpContentBlock>[];
    _queuedSubmissions.clear();
    _disposed = true;
    _cancellation?.cancel();
    if (editingMessageId != null) {
      _manager.endEditingQueuedPrompt(_sessionKey, editingMessageId);
    }
    super.dispose();
  }
}

enum _SendState { idle, preparing }

final class _QueuedSubmission {
  _QueuedSubmission({
    required this.text,
    required this.attachments,
    required this.submission,
  });

  String text;
  List<AcpComposerAttachment> attachments;
  final int submission;
}

final class _StashedDraft {
  _StashedDraft({
    required this.text,
    required this.caret,
    required this.attachments,
    required this.restoredDraftNotice,
    this.lastRestore,
    this.error,
    this.retryableFailure = false,
    this.maybeSentRestored = false,
  });

  String text;
  int caret;
  final List<AcpComposerAttachment> attachments;
  final AcpRestoredDraftNotice? restoredDraftNotice;
  ({String text, String typed, List<_RestoredPrompt> prompts})? lastRestore;
  AcpComposerError? error;
  bool retryableFailure;
  bool maybeSentRestored;

  AcpComposerDraftSnapshot toSnapshot() => AcpComposerDraftSnapshot(
    text: text,
    caret: caret,
    attachments: [
      for (final attachment in attachments)
        AcpAttachmentDraft(
          candidate: attachment.candidate,
          fallback: attachment.fallback,
        ),
    ],
  );
}

/// A refused prompt restored into the draft: its send number, its text and
/// the attachments it added back.
typedef _RestoredPrompt = ({
  int submission,
  String text,
  Set<String> attachmentIds,
});
