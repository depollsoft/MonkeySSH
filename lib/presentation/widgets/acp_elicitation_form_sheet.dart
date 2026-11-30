import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_elicitation.dart';
import '../models/acp_elicitation_draft.dart';
import '../models/acp_elicitation_questions.dart';
import 'acp_elicitation_choices.dart';
import 'acp_elicitation_sheet_parts.dart';
import 'cursor_block.dart';

/// How the user answered a form-mode elicitation sheet.
sealed class AcpElicitationFormOutcome {
  const AcpElicitationFormOutcome();
}

/// The user reviewed and sent the form.
final class AcpElicitationFormSubmitted extends AcpElicitationFormOutcome {
  /// Creates a submission.
  const AcpElicitationFormSubmitted(this.content);

  /// Validated values keyed by property name.
  final Map<String, Object?> content;
}

/// The user chose not to answer.
final class AcpElicitationFormDeclined extends AcpElicitationFormOutcome {
  /// Creates a decline.
  const AcpElicitationFormDeclined();
}

/// Delivers an answer from the sheet. Completes with `null` once the agent
/// has it, or with a message to show while the sheet stays open and keeps
/// the draft.
typedef AcpElicitationFormSend = Future<String?> Function(
  AcpElicitationFormOutcome outcome,
);

/// Shows [draft]'s request as an answer sheet.
///
/// The sheet sends through [onSend] and closes only once that succeeds.
/// Closing it any other way answers nothing: the request stays pending and
/// [draft] keeps the answers for next time. Completing [withdrawn] (the
/// agent cancelled the request) closes the sheet. Completes with the outcome
/// that was sent, or `null`.
Future<AcpElicitationFormOutcome?> showAcpElicitationFormSheet(
  BuildContext context, {
  required String agentLabel,
  required AcpElicitationDraft draft,
  required AcpElicitationFormSend onSend,
  Future<void>? withdrawn,
}) => showAcpWithdrawableSheet<AcpElicitationFormOutcome>(
  context,
  withdrawn: withdrawn,
  builder: (context) => AcpElicitationFormSheet(
    agentLabel: agentLabel,
    draft: draft,
    onSend: onSend,
  ),
);

/// The body of the answer sheet.
class AcpElicitationFormSheet extends StatefulWidget {
  /// Creates the sheet body.
  const AcpElicitationFormSheet({
    required this.agentLabel,
    required this.draft,
    required this.onSend,
    super.key,
  });

  /// Display name of the agent asking.
  final String agentLabel;

  /// The answers in progress.
  final AcpElicitationDraft draft;

  /// Delivers the answer.
  final AcpElicitationFormSend onSend;

  @override
  State<AcpElicitationFormSheet> createState() =>
      _AcpElicitationFormSheetState();
}

class _AcpElicitationFormSheetState extends State<AcpElicitationFormSheet> {
  var _sending = false;
  String? _sendError;
  var _direction = 1;
  // Ephemeral per-sheet state: option filters and focus for "Other" boxes.
  final _filters = <String, TextEditingController>{};
  final _otherFocus = <String, FocusNode>{};
  final _tabKeys = <int, GlobalKey>{};
  // The sheet's own scope: the shortcut handler sits on it, and focus parks
  // on it whenever nothing inside has focus.
  final _scope = FocusScopeNode(debugLabel: 'Answer sheet');

  AcpElicitationDraft get _draft => widget.draft;
  AcpElicitationQuestionnaire get _questionnaire => _draft.questionnaire;
  List<AcpElicitationQuestion> get _questions => _questionnaire.questions;
  bool get _paged => _questionnaire.layout == AcpElicitationLayout.paged;
  int get _pageCount => _paged ? _questions.length + 1 : 1;
  int get _page => _paged ? _draft.page.clamp(0, _pageCount - 1) : 0;
  bool get _onReview => _paged && _page == _questions.length;

  @override
  void initState() {
    super.initState();
    _draft
      ..hold()
      ..addListener(_changed);
  }

  @override
  void dispose() {
    _draft
      ..removeListener(_changed)
      ..unhold();
    for (final filter in _filters.values) {
      filter.dispose();
    }
    for (final focus in _otherFocus.values) {
      focus.dispose();
    }
    _scope.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _goTo(int page) {
    if (page == _page || page < 0 || page >= _pageCount) return;
    _parkFocus();
    setState(() => _direction = page > _page ? 1 : -1);
    _draft.page = page;
    final announcement = page == _questions.length
        ? 'Review your answers'
        : 'Question ${page + 1} of ${_questions.length}. '
              '${_questions[page].prompt}';
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        announcement,
        Directionality.of(context),
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final tab = _tabKeys[page]?.currentContext;
      if (tab != null && tab.mounted) {
        unawaited(
          Scrollable.ensureVisible(
            tab,
            alignment: 0.5,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 200),
          ),
        );
      }
    });
  }

  /// Moves focus off any text box onto the sheet's scope, which closes the
  /// keyboard and keeps the number and Enter shortcuts working.
  void _parkFocus() {
    final focused = FocusManager.instance.primaryFocus;
    if (focused == _scope) return;
    if (focused != null && focused.ancestors.contains(_scope)) {
      // An unfocused node hands focus to its nearest enclosing scope.
      focused.unfocus();
    } else {
      _scope.requestFocus();
    }
  }

  void _primary() {
    if (_paged && !_onReview) {
      _goTo(_page + 1);
    } else {
      unawaited(_send());
    }
  }

  Future<void> _send() async {
    if (_sending || !_draft.request.canSubmit) return;
    _draft.markSendAttempted();
    final errors = _draft.errors();
    final content = _draft.content();
    if (errors.isNotEmpty ||
        _draft.request.validateContent(content).isNotEmpty) {
      _showFirstError(errors);
      return;
    }
    setState(() {
      _sending = true;
      _sendError = null;
    });
    final mismatched = await _draft.request.patternMismatches(content);
    if (!mounted) return;
    if (!_isCurrent) {
      // Closed while the patterns were checked: send nothing.
      setState(() => _sending = false);
      return;
    }
    if (mismatched.isNotEmpty) {
      _draft.setPatternErrors(mismatched);
      setState(() => _sending = false);
      _showFirstError(_draft.errors());
      return;
    }
    await _deliver(AcpElicitationFormSubmitted(content));
  }

  void _showFirstError(Map<String, String> errors) {
    unawaited(HapticFeedback.mediumImpact());
    if (!_paged) return;
    if (_draft.firstInvalidQuestion(errors) case final index?) _goTo(index);
  }

  Future<void> _decline() => _deliver(const AcpElicitationFormDeclined());

  /// Whether the sheet is the top route: not closing, not withdrawn, and
  /// not covered by a picker.
  bool get _isCurrent => ModalRoute.isCurrentOf(context) ?? false;

  Future<void> _deliver(AcpElicitationFormOutcome outcome) async {
    if (_sending && outcome is AcpElicitationFormDeclined) return;
    if (!_isCurrent) return;
    setState(() {
      _sending = true;
      _sendError = null;
    });
    final error = await widget.onSend(outcome);
    if (!mounted) return;
    if (error == null) {
      // A withdrawal may have closed the sheet while the answer was sent.
      if (_isCurrent) Navigator.of(context).pop(outcome);
      return;
    }
    setState(() {
      _sending = false;
      _sendError = error;
    });
  }

  bool get _typing {
    final focused = FocusManager.instance.primaryFocus?.context;
    return focused != null &&
        focused.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || _sending || _typing) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isAltPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (FocusManager.instance.primaryFocus != node) {
        return KeyEventResult.ignored;
      }
      _primary();
      return KeyEventResult.handled;
    }
    final digit = _digits.indexOf(key) + 1;
    if (digit > 0 && _pickByNumber(digit)) return KeyEventResult.handled;
    return KeyEventResult.ignored;
  }

  static const _digits = [
    LogicalKeyboardKey.digit1,
    LogicalKeyboardKey.digit2,
    LogicalKeyboardKey.digit3,
    LogicalKeyboardKey.digit4,
    LogicalKeyboardKey.digit5,
    LogicalKeyboardKey.digit6,
    LogicalKeyboardKey.digit7,
    LogicalKeyboardKey.digit8,
    LogicalKeyboardKey.digit9,
  ];

  /// Picks option [number] of the current question, counting from 1.
  bool _pickByNumber(int number) {
    if (_questionnaire.layout == AcpElicitationLayout.form || _onReview) {
      return false;
    }
    final question = _questions[_page];
    final field = question.field;
    final options = switch (field) {
      AcpStringElicitationField(:final options?) => _visibleOptions(
        question,
        options,
      ),
      AcpMultiSelectElicitationField(:final options) => _visibleOptions(
        question,
        options,
      ),
      _ => null,
    };
    if (field is AcpBooleanElicitationField && number <= 2) {
      _draft.setToggle(question, number == 1);
      return true;
    }
    if (options == null) return false;
    if (number <= options.length) {
      _pick(question, options[number - 1].value);
      return true;
    }
    if (number == options.length + 1 && _offersOther(question)) {
      _toggleOther(question);
      return true;
    }
    return false;
  }

  void _pick(AcpElicitationQuestion question, String value) {
    if (question.field is AcpMultiSelectElicitationField) {
      _draft.toggleOption(question, value);
    } else {
      _draft.choose(question, value);
    }
  }

  bool _offersOther(AcpElicitationQuestion question) =>
      question.companionRole == AcpCompanionRole.otherOrNote ||
      question.companionRole == AcpCompanionRole.otherAnswer;

  void _toggleOther(AcpElicitationQuestion question) {
    final chosen = !_draft.isOtherChosen(question);
    _draft.setOther(question, chosen: chosen);
    if (chosen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _otherFocusFor(question.field.name).requestFocus();
      });
    }
  }

  FocusNode _otherFocusFor(String name) =>
      _otherFocus.putIfAbsent(name, FocusNode.new);

  List<AcpElicitationOption> _visibleOptions(
    AcpElicitationQuestion question,
    List<AcpElicitationOption> options,
  ) {
    final query = _filters[question.field.name]?.text.trim().toLowerCase();
    if (query == null || query.isEmpty) return options;
    final name = question.field.name;
    return [
      for (final option in options)
        if (option.title.toLowerCase().contains(query) ||
            (option.description?.toLowerCase().contains(query) ?? false) ||
            _draft.choiceOf(name) == option.value ||
            _draft.selectionOf(name).contains(option.value))
          option,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final keyboardUp = media.viewInsets.bottom > 0;
    final errors = _draft.errors();
    final pages = switch (_questionnaire.layout) {
      AcpElicitationLayout.single => [_questionPage(_questions.single, errors)],
      AcpElicitationLayout.paged => [
        for (final question in _questions) _questionPage(question, errors),
        _reviewPage(errors),
      ],
      AcpElicitationLayout.form => [_formPage(errors)],
    };
    return Padding(
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: LayoutBuilder(
        builder: (context, constraints) => ConstrainedBox(
          constraints: BoxConstraints(
            // Near full height with the keyboard up, so a short landscape
            // screen keeps the field and the actions in view.
            maxHeight: constraints.maxHeight * (keyboardUp ? 1 : 0.9),
          ),
          child: FocusScope(
            node: _scope,
            autofocus: true,
            onKeyEvent: _onKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SheetHeader(
                  agentLabel: widget.agentLabel,
                  onClose: () => Navigator.of(context).pop(),
                ),
                if (_questionnaire.intro case final intro?) _Intro(intro),
                if (_paged) _tabs(errors),
                Divider(
                  height: 1,
                  thickness: 1,
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
                Flexible(
                  child: _PageStack(
                    current: _page,
                    direction: _direction,
                    pages: pages,
                  ),
                ),
                _footer(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _tabs(Map<String, String> errors) => SizedBox(
    height: 48,
    child: ListView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 18),
      children: [
        for (final (index, question) in _questions.indexed)
          _QuestionTab(
            key: _tabKeys.putIfAbsent(index, GlobalKey.new),
            label: question.shortLabel,
            semanticsLabel: 'Question ${index + 1}',
            state:
                _draft.sendAttempted &&
                    (errors.containsKey(question.field.name) ||
                        errors.containsKey(question.companion?.name))
                ? _TabState.invalid
                : _draft.summarize(question).answer != null
                ? _TabState.answered
                : _TabState.open,
            current: index == _page,
            onTap: () => _goTo(index),
          ),
        _QuestionTab(
          key: _tabKeys.putIfAbsent(_questions.length, GlobalKey.new),
          label: 'Review',
          semanticsLabel: 'Review',
          state: _TabState.review,
          current: _onReview,
          onTap: () => _goTo(_questions.length),
        ),
      ],
    ),
  );

  Widget _footer(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final canSubmit = _draft.request.canSubmit;
    final primaryLabel = _sending
        ? 'Sending…'
        : switch (_questionnaire.layout) {
            AcpElicitationLayout.single => 'Send answer',
            AcpElicitationLayout.form => 'Send',
            AcpElicitationLayout.paged when _onReview => 'Send answers',
            AcpElicitationLayout.paged when _page == _questions.length - 1 =>
              'Review',
            AcpElicitationLayout.paged => 'Next',
          };
    final sendsNow = !_paged || _onReview;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: scheme.outlineVariant)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingMd,
            10,
            FluttyTheme.spacingMd,
            10,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_sendError case final error?) ...[
                AcpElicitationNotice(
                  icon: Icons.error_outline,
                  color: scheme.error,
                  text: error,
                ),
                const SizedBox(height: FluttyTheme.spacingSm),
              ] else if (!canSubmit) ...[
                const AcpElicitationNotice(
                  icon: Icons.info_outline,
                  text:
                      'This request needs a field MonkeySSH can’t show. You '
                      'can skip it.',
                ),
                const SizedBox(height: FluttyTheme.spacingSm),
              ],
              OverflowBar(
                alignment: MainAxisAlignment.spaceBetween,
                overflowAlignment: OverflowBarAlignment.end,
                overflowSpacing: FluttyTheme.spacingXs,
                children: [
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: scheme.onSurfaceVariant,
                    ),
                    onPressed: _sending ? null : _decline,
                    child: Text(_paged ? 'Skip all' : 'Skip'),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_paged && _page > 0) ...[
                        TextButton(
                          style: TextButton.styleFrom(
                            foregroundColor: scheme.onSurface,
                          ),
                          onPressed: _sending ? null : () => _goTo(_page - 1),
                          child: const Text('Back'),
                        ),
                        const SizedBox(width: FluttyTheme.spacingXs),
                      ],
                      FilledButton(
                        onPressed: _sending || (sendsNow && !canSubmit)
                            ? null
                            : _primary,
                        child: Text(primaryLabel),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Pages ------------------------------------------------------------------

  Widget _scrollPage(List<Widget> children) => SingleChildScrollView(
    primary: false,
    padding: const EdgeInsets.fromLTRB(
      FluttyTheme.spacingLg,
      20,
      FluttyTheme.spacingLg,
      FluttyTheme.spacingLg,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    ),
  );

  Widget _questionPage(
    AcpElicitationQuestion question,
    Map<String, String> errors,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hint = _constraintHint(question.field);
    return _scrollPage([
      Semantics(
        header: true,
        child: Text(question.prompt, style: _promptStyle(context)),
      ),
      if (question.detail case final detail?) ...[
        const SizedBox(height: 6),
        Text(
          detail,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: scheme.onSurfaceVariant,
            height: 1.45,
          ),
        ),
      ],
      if (hint != null) ...[
        const SizedBox(height: 6),
        Text(
          hint,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
      const SizedBox(height: 20),
      ..._answer(question, errors, shortcuts: true),
    ]);
  }

  Widget _formPage(Map<String, String> errors) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final schema = _draft.request.schema;
    final message = _draft.request.message.trim();
    final anyRequired = _questions.any((question) => question.field.isRequired);
    return _scrollPage([
      if (message.isNotEmpty)
        Semantics(
          header: true,
          child: Text(message, style: _promptStyle(context)),
        ),
      if (schema.title?.trim() case final title? when title.isNotEmpty) ...[
        const SizedBox(height: FluttyTheme.spacingSm),
        Text(title, style: theme.textTheme.titleSmall),
      ],
      if (schema.description?.trim() case final text? when text.isNotEmpty) ...[
        const SizedBox(height: FluttyTheme.spacingXs),
        Text(
          text,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
      for (final (index, question) in _questions.indexed) ...[
        SizedBox(height: index == 0 && message.isEmpty ? 0 : 24),
        _FieldLabel(
          field: question.field,
          hint: _constraintHint(question.field),
          markOptional: anyRequired,
        ),
        const SizedBox(height: FluttyTheme.spacingSm),
        ..._answer(question, errors, shortcuts: false),
      ],
    ]);
  }

  Widget _reviewPage(Map<String, String> errors) {
    final scheme = Theme.of(context).colorScheme;
    return _scrollPage([
      Semantics(
        header: true,
        child: Text('Review your answers', style: _promptStyle(context)),
      ),
      const SizedBox(height: FluttyTheme.spacingMd),
      DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, question) in _questions.indexed) ...[
                if (index > 0)
                  Divider(
                    height: 1,
                    thickness: 1,
                    color: scheme.outlineVariant,
                  ),
                _ReviewRow(
                  label: question.shortLabel,
                  summary: _draft.summarize(question),
                  error:
                      errors[question.field.name] ??
                      errors[question.companion?.name],
                  first: index == 0,
                  last: index == _questions.length - 1,
                  onTap: _sending ? null : () => _goTo(index),
                ),
              ],
            ],
          ),
        ),
      ),
    ]);
  }

  // Answer controls --------------------------------------------------------

  List<Widget> _answer(
    AcpElicitationQuestion question,
    Map<String, String> errors, {
    required bool shortcuts,
  }) {
    final field = question.field;
    final error = _draft.visibleError(field.name, errors);
    final enabled = !_sending;
    return switch (field) {
      AcpStringElicitationField(:final options?) => _choices(
        question,
        options,
        error: error,
        errors: errors,
        shortcuts: shortcuts,
      ),
      AcpMultiSelectElicitationField(:final options) => _choices(
        question,
        options,
        error: error,
        errors: errors,
        shortcuts: shortcuts,
      ),
      AcpBooleanElicitationField() => [
        if (error != null) _ErrorLine(error),
        AcpYesNoChoice(
          value: _draft.toggleOf(field.name),
          shortcuts: shortcuts,
          onChanged: enabled
              ? (value) => _draft.setToggle(question, value)
              : null,
        ),
        ..._note(question, errors),
      ],
      AcpStringElicitationField() => [
        _textField(field, error),
        ..._note(question, errors),
      ],
      AcpNumberElicitationField() => [
        _numberField(field, error),
        ..._note(question, errors),
      ],
      AcpUnsupportedElicitationField() => [
        AcpElicitationNotice(
          icon: Icons.block,
          color: field.isRequired ? Theme.of(context).colorScheme.error : null,
          text: field.isRequired
              ? 'MonkeySSH can’t show this required field.'
              : 'MonkeySSH can’t show this field. It will be left out.',
        ),
      ],
    };
  }

  List<Widget> _choices(
    AcpElicitationQuestion question,
    List<AcpElicitationOption> options, {
    required String? error,
    required Map<String, String> errors,
    required bool shortcuts,
  }) {
    final field = question.field;
    final multiple = field is AcpMultiSelectElicitationField;
    final name = field.name;
    final enabled = !_sending;
    final filterable = options.length > _filterThreshold;
    final visible = _visibleOptions(question, options);
    final short =
        !shortcuts &&
        options.length <= 4 &&
        !_offersOther(question) &&
        options.every(
          (option) => option.description == null && option.preview == null,
        );
    bool selected(AcpElicitationOption option) => multiple
        ? _draft.selectionOf(name).contains(option.value)
        : _draft.choiceOf(name) == option.value;
    if (short) {
      return [
        if (error != null) _ErrorLine(error),
        AcpChoiceSegments(
          labels: [for (final option in options) option.title],
          selected: [for (final option in options) selected(option)],
          multiple: multiple,
          onTap: enabled
              ? (index) => _pick(question, options[index].value)
              : null,
        ),
      ];
    }
    final otherChosen = _draft.isOtherChosen(question);
    final companion = question.companion;
    return [
      if (error != null) _ErrorLine(error),
      if (filterable) ...[
        AcpAnswerTextField(
          controller: _filters.putIfAbsent(
            name,
            () => TextEditingController()..addListener(() => setState(() {})),
          ),
          agentLabel: widget.agentLabel,
          hintText: 'Filter ${options.length} options',
          prefixIcon: const Icon(Icons.search, size: 20),
          autocorrect: false,
        ),
        const SizedBox(height: 12),
      ],
      for (final (index, option) in visible.indexed) ...[
        if (index > 0) const SizedBox(height: FluttyTheme.spacingSm),
        AcpChoiceTile(
          label: option.title,
          description: option.description,
          multiple: multiple,
          selected: selected(option),
          shortcut: shortcuts && index < 9 ? index + 1 : null,
          onTap: enabled ? () => _pick(question, option.value) : null,
        ),
        if (option.preview case final preview?)
          AcpChoicePreview(optionLabel: option.title, preview: preview),
      ],
      if (visible.isEmpty)
        Text(
          'No options match.',
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      if (_offersOther(question) && companion != null) ...[
        const SizedBox(height: FluttyTheme.spacingSm),
        AcpChoiceTile(
          label: 'Other',
          description: otherChosen ? null : 'Write your own answer',
          multiple: multiple,
          selected: otherChosen,
          shortcut: shortcuts && visible.length < 9 ? visible.length + 1 : null,
          onTap: enabled ? () => _toggleOther(question) : null,
        ),
        if (otherChosen) ...[
          const SizedBox(height: FluttyTheme.spacingSm),
          AcpAnswerTextField(
            controller: _draft.controllerFor(companion.name),
            focusNode: _otherFocusFor(name),
            agentLabel: widget.agentLabel,
            hintText: 'Write your answer',
            maxLines: 4,
            enabled: enabled,
            inputFormatters: _lengthLimit(companion),
            errorText: _draft.visibleError(companion.name, errors),
          ),
        ],
      ],
      ..._note(question, errors),
    ];
  }

  /// The note box under an answered question, when the agent takes notes.
  List<Widget> _note(
    AcpElicitationQuestion question,
    Map<String, String> errors,
  ) {
    final companion = question.companion;
    if (companion == null || !_draft.companionIsNote(question)) return const [];
    return [
      const SizedBox(height: 12),
      AcpAnswerTextField(
        controller: _draft.controllerFor(companion.name),
        agentLabel: widget.agentLabel,
        hintText: 'Add a note (optional)',
        prefixIcon: const Icon(Icons.edit_note, size: 22),
        maxLines: 4,
        enabled: !_sending,
        inputFormatters: _lengthLimit(companion),
        errorText: _draft.visibleError(companion.name, errors),
      ),
    ];
  }

  Widget _textField(AcpStringElicitationField field, String? error) {
    final controller = _draft.controllerFor(field.name);
    final format = field.format;
    return AcpAnswerTextField(
      controller: controller,
      agentLabel: widget.agentLabel,
      enabled: !_sending,
      errorText: error,
      monospace: format != null,
      autocorrect: format == null,
      maxLines: format == null ? 4 : 1,
      keyboardType: switch (format) {
        AcpElicitationStringFormat.email => TextInputType.emailAddress,
        AcpElicitationStringFormat.uri => TextInputType.url,
        AcpElicitationStringFormat.date ||
        AcpElicitationStringFormat.dateTime => TextInputType.datetime,
        null => TextInputType.text,
      },
      inputFormatters: _lengthLimit(field),
      hintText: switch (format) {
        AcpElicitationStringFormat.email => 'name@example.com',
        AcpElicitationStringFormat.uri => 'https://',
        AcpElicitationStringFormat.date => 'YYYY-MM-DD',
        AcpElicitationStringFormat.dateTime => '2026-10-01T09:30:00Z',
        null => 'Write your answer',
      },
      suffixIcon: format == AcpElicitationStringFormat.date
          ? IconButton(
              tooltip: 'Pick a date',
              icon: const Icon(Icons.calendar_today_outlined, size: 20),
              onPressed: _sending ? null : () => _pickDate(controller),
            )
          : null,
    );
  }

  static List<TextInputFormatter> _lengthLimit(
    AcpStringElicitationField field,
  ) => [
    // A zero limit (`maxLength: 0`) only allows an empty answer, and the
    // length formatter rejects zero.
    if (field.inputLimit > 0)
      LengthLimitingTextInputFormatter(field.inputLimit)
    else
      FilteringTextInputFormatter.deny(RegExp(r'[\s\S]')),
  ];

  Future<void> _pickDate(TextEditingController controller) async {
    final firstDate = DateTime(1900);
    final lastDate = DateTime(2200);
    final current = isValidAcpElicitationDate(controller.text)
        ? DateTime.parse(controller.text)
        : DateTime.now();
    final picked = await showDatePicker(
      context: context,
      // Same navigator as the sheet, so a withdrawn request closes both.
      useRootNavigator: false,
      // A typed or default date may fall outside the calendar's range; open
      // at the nearest end without changing the entered text.
      initialDate: current.isBefore(firstDate)
          ? firstDate
          : current.isAfter(lastDate)
          ? lastDate
          : current,
      firstDate: firstDate,
      lastDate: lastDate,
    );
    if (picked == null || !mounted) return;
    String two(int value) => value.toString().padLeft(2, '0');
    controller.text =
        '${picked.year.toString().padLeft(4, '0')}-'
        '${two(picked.month)}-${two(picked.day)}';
  }

  Widget _numberField(AcpNumberElicitationField field, String? error) {
    final min = field.minimum;
    return AcpAnswerTextField(
      controller: _draft.controllerFor(field.name),
      agentLabel: widget.agentLabel,
      enabled: !_sending,
      errorText: error,
      monospace: true,
      autocorrect: false,
      keyboardType: TextInputType.numberWithOptions(
        signed: min == null || min < 0,
        decimal: !field.integer,
      ),
      inputFormatters: [
        FilteringTextInputFormatter.allow(
          field.integer ? RegExp('[0-9-]') : RegExp(r'[0-9eE+\-.]'),
        ),
        LengthLimitingTextInputFormatter(32),
      ],
    );
  }

  static String? _constraintHint(AcpElicitationField field) => switch (field) {
    AcpMultiSelectElicitationField(:final minItems, :final maxItems) =>
      switch ((minItems, maxItems)) {
        (final low?, final high?) when low == high => 'Choose $low.',
        (final low?, final high?) when low > 0 => 'Choose $low to $high.',
        (final low?, null) when low > 0 => 'Choose at least $low.',
        (_, final high?) => 'Choose up to $high.',
        _ => 'Choose all that apply.',
      },
    AcpNumberElicitationField(:final minimum, :final maximum) => switch ((
      minimum,
      maximum,
    )) {
      (final low?, final high?) => 'From $low to $high.',
      (final low?, null) => '$low or more.',
      (null, final high?) => '$high or less.',
      _ => field.integer ? 'A whole number.' : null,
    },
    AcpStringElicitationField(
      options: null,
      :final minLength,
      :final maxLength,
    ) =>
      switch ((minLength, maxLength)) {
        (final low?, final high?) when low > 0 => '$low to $high characters.',
        (final low?, null) when low > 0 => 'At least $low characters.',
        (_, final high?) => 'Up to $high characters.',
        _ => null,
      },
    _ => null,
  };

  static TextStyle? _promptStyle(BuildContext context) {
    final theme = Theme.of(context);
    return theme.textTheme.titleLarge?.copyWith(
      fontSize: 19,
      fontWeight: FontWeight.w600,
      height: 1.35,
      letterSpacing: -0.2,
      color: theme.colorScheme.onSurface,
    );
  }
}

/// Questions with more options than this get a filter box.
const _filterThreshold = 8;

class _SheetHeader extends StatelessWidget {
  const _SheetHeader({required this.agentLabel, required this.onClose});

  final String agentLabel;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mono = FluttyTheme.displayMono(
      fontSize: 15,
      color: scheme.onSurface,
      letterSpacing: -0.2,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(FluttyTheme.spacingLg, 0, 8, 4),
      child: Row(
        children: [
          ExcludeSemantics(
            child: CursorBlock(color: scheme.onSurface, size: 9),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Semantics(
              header: true,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: agentLabel),
                    TextSpan(
                      text: ' asks',
                      style: mono.copyWith(
                        fontWeight: FontWeight.w400,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                style: mono,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Answer later',
            icon: const Icon(Icons.close),
            color: scheme.onSurfaceVariant,
            onPressed: onClose,
          ),
        ],
      ),
    );
  }
}

/// The request message above the questions; long ones open on tap.
class _Intro extends StatefulWidget {
  const _Intro(this.text);

  final String text;

  @override
  State<_Intro> createState() => _IntroState();
}

class _IntroState extends State<_Intro> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.4,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingLg,
        0,
        FluttyTheme.spacingLg,
        10,
      ),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _expanded = !_expanded),
        child: _expanded
            // Opened, a long message scrolls within a fixed share of the
            // screen so the questions and actions stay in view.
            ? ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.22,
                ),
                child: SingleChildScrollView(
                  primary: false,
                  child: Text(widget.text, style: style),
                ),
              )
            : Text(
                widget.text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
      ),
    );
  }
}

enum _TabState { open, answered, invalid, review }

class _QuestionTab extends StatelessWidget {
  const _QuestionTab({
    required this.label,
    required this.semanticsLabel,
    required this.state,
    required this.current,
    required this.onTap,
    super.key,
  });

  final String label;
  final String semanticsLabel;
  final _TabState state;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, iconColor, status) = switch (state) {
      _TabState.answered => (Icons.check_rounded, scheme.onSurface, 'answered'),
      _TabState.invalid => (
        Icons.error_outline,
        scheme.error,
        'needs an answer',
      ),
      _TabState.review => (
        Icons.checklist_rounded,
        scheme.onSurfaceVariant,
        null,
      ),
      _TabState.open => (
        Icons.radio_button_unchecked,
        scheme.onSurfaceVariant,
        'not answered',
      ),
    };
    return Semantics(
      button: true,
      selected: current,
      label: [
        semanticsLabel,
        if (label != semanticsLabel) label,
        ?status,
      ].join(', '),
      excludeSemantics: true,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 6),
        child: Material(
          color: current ? scheme.surfaceContainerHighest : Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
            side: BorderSide(
              color: current ? scheme.outline : Colors.transparent,
            ),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 15, color: iconColor),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 150),
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 12.5,
                        fontWeight: current ? FontWeight.w600 : FontWeight.w500,
                        color: current
                            ? scheme.onSurface
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ReviewRow extends StatelessWidget {
  const _ReviewRow({
    required this.label,
    required this.summary,
    required this.error,
    required this.first,
    required this.last,
    required this.onTap,
  });

  final String label;
  final AcpElicitationAnswerSummary summary;
  final String? error;
  final bool first;
  final bool last;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final answer = summary.answer;
    final note = summary.note;
    final status = error ?? answer ?? 'No answer';
    return Semantics(
      button: true,
      label: [label, status, if (note != null) 'Note: $note'].join('. '),
      hint: 'Edit',
      excludeSemantics: true,
      onTap: onTap,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.vertical(
          top: first
              ? const Radius.circular(FluttyTheme.radiusMd)
              : Radius.zero,
          bottom: last
              ? const Radius.circular(FluttyTheme.radiusMd)
              : Radius.zero,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          child: LayoutBuilder(
            builder: (context, constraints) => Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: (constraints.maxWidth * 0.32).clamp(72, 128),
                  child: Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 12.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (error case final message?)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Icon(
                                Icons.error_outline,
                                size: 16,
                                color: scheme.error,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                message,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: scheme.error,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        )
                      else
                        Text(
                          answer ?? 'No answer',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontSize: 15,
                            height: 1.35,
                            fontWeight: answer == null
                                ? FontWeight.w400
                                : FontWeight.w600,
                            color: answer == null
                                ? scheme.onSurfaceVariant
                                : scheme.onSurface,
                          ),
                        ),
                      if (note != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          'Note: $note',
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ErrorLine extends StatelessWidget {
  const _ErrorLine(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Semantics(
        liveRegion: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline, size: 16, color: scheme.error),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A form field's label, with its description and constraint hint.
class _FieldLabel extends StatelessWidget {
  const _FieldLabel({
    required this.field,
    required this.markOptional,
    this.hint,
  });

  final AcpElicitationField field;
  final bool markOptional;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final description = field.description?.trim();
    final details = [
      if (description != null && description.isNotEmpty) description,
      ?hint,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          label: field.isRequired ? '${field.label}, required' : field.label,
          excludeSemantics: true,
          child: Text.rich(
            TextSpan(
              text: field.label,
              children: [
                // Only the minority is marked: optional fields, when some
                // are required.
                if (markOptional && !field.isRequired)
                  TextSpan(
                    text: '  optional',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
              ],
            ),
            style: theme.textTheme.titleSmall?.copyWith(
              color: scheme.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        for (final detail in details)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              detail,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }
}

/// Every page stays mounted (so text, focus, and scroll positions survive
/// paging) and the stack keeps the height of the tallest one, so the sheet
/// does not jump between questions. Hidden pages take no input, focus, or
/// semantics.
class _PageStack extends StatelessWidget {
  const _PageStack({
    required this.current,
    required this.direction,
    required this.pages,
  });

  final int current;
  final int direction;
  final List<Widget> pages;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.passthrough,
    alignment: Alignment.topCenter,
    children: [
      for (final (index, page) in pages.indexed)
        Visibility(
          key: ValueKey(index),
          visible: index == current,
          maintainState: true,
          maintainAnimation: true,
          maintainSize: true,
          child: _PageEntrance(
            active: index == current,
            direction: direction,
            child: page,
          ),
        ),
    ],
  );
}

/// Slides the incoming page a few pixels in the direction of travel while it
/// fades in. Reduced motion shows it at once.
class _PageEntrance extends StatefulWidget {
  const _PageEntrance({
    required this.active,
    required this.direction,
    required this.child,
  });

  final bool active;
  final int direction;
  final Widget child;

  @override
  State<_PageEntrance> createState() => _PageEntranceState();
}

class _PageEntranceState extends State<_PageEntrance>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
    value: 1,
  );

  @override
  void didUpdateWidget(_PageEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      if (MediaQuery.disableAnimationsOf(context)) {
        _controller.value = 1;
      } else {
        unawaited(_controller.forward(from: 0));
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    child: widget.child,
    builder: (context, child) {
      final t = Curves.easeOutCubic.transform(_controller.value);
      return Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset((1 - t) * 20 * widget.direction, 0),
          child: child,
        ),
      );
    },
  );
}
