import 'package:material_ui/material_ui.dart';

import '../../domain/models/acp_elicitation.dart';
import 'acp_elicitation_questions.dart';

/// The answer a question would send, for the review page and the chat card.
@immutable
final class AcpElicitationAnswerSummary {
  /// Creates a summary.
  const AcpElicitationAnswerSummary({this.answer, this.note});

  /// The answer as shown to the user, or `null` when unanswered.
  final String? answer;

  /// A note that travels with [answer].
  final String? note;
}

/// The user's in-progress answers to one form-mode elicitation.
///
/// The chat surface keeps a draft per pending request, so closing the sheet
/// and opening it again keeps every answer. Defaults are pre-filled; every
/// value stays editable until the user sends.
///
/// Its text controllers are disposed only once the surface has [release]d
/// the draft and every sheet showing it has let go (see [hold]), so a sheet
/// that is still animating out never reads a disposed controller.
final class AcpElicitationDraft extends ChangeNotifier {
  /// Creates a draft for [request], pre-filled with its defaults.
  AcpElicitationDraft(this.request)
    : questionnaire = AcpElicitationQuestionnaire.of(request) {
    for (final question in questionnaire.questions) {
      final field = question.field;
      switch (field) {
        case AcpStringElicitationField(options: _?, :final defaultValue):
          _choices[field.name] = defaultValue;
        case AcpStringElicitationField(:final defaultValue):
          _addController(field.name, defaultValue ?? '');
        case AcpNumberElicitationField(:final defaultValue):
          _addController(
            field.name,
            defaultValue == null ? '' : '$defaultValue',
          );
        case AcpBooleanElicitationField(:final defaultValue):
          _toggles[field.name] = defaultValue;
        case AcpMultiSelectElicitationField(:final defaultValue):
          _selections[field.name] = {...defaultValue};
        case AcpUnsupportedElicitationField():
          break;
      }
      if (question.companion case final companion?) {
        _addController(companion.name, companion.defaultValue ?? '');
        // A default "other" answer starts out chosen, so it is visible and
        // sent. Beside a default pick it is a note instead.
        final role = question.companionRole;
        if ((companion.defaultValue ?? '').isNotEmpty &&
            (role == AcpCompanionRole.otherAnswer ||
                (role == AcpCompanionRole.otherOrNote &&
                    _choices[field.name] == null))) {
          _others.add(field.name);
        }
      }
    }
  }

  /// The request being answered.
  final AcpFormElicitation request;

  /// [request] read as questions.
  final AcpElicitationQuestionnaire questionnaire;

  final _controllers = <String, TextEditingController>{};
  final _choices = <String, String?>{};
  // Null until answered: an optional yes/no without a default stays
  // unanswered unless the user picks one.
  final _toggles = <String, bool?>{};
  final _selections = <String, Set<String>>{};
  // Questions whose "Other" answer is chosen.
  final _others = <String>{};
  // Fields the user has changed; their errors show before any send.
  final _touched = <String>{};
  // Pattern failures found at send; a field's entry clears when it changes.
  final _patternErrors = <String, String>{};
  var _sendAttempted = false;
  var _page = 0;
  var _holds = 0;
  var _released = false;
  var _disposed = false;

  void _addController(String name, String text) {
    final controller = TextEditingController(text: text);
    controller.addListener(() {
      if (_disposed) return;
      final changed = _lastText[name] != controller.text;
      if (!changed) return;
      _lastText[name] = controller.text;
      _touched.add(name);
      _patternErrors.remove(name);
      notifyListeners();
    });
    _lastText[name] = text;
    _controllers[name] = controller;
  }

  // Text per controller, so selection-only changes do not count as edits.
  final _lastText = <String, String>{};

  /// The page the sheet last showed.
  int get page => _page;
  set page(int value) {
    if (value == _page) return;
    _page = value;
    notifyListeners();
  }

  /// Whether the user has tried to send, after which every error shows.
  bool get sendAttempted => _sendAttempted;

  /// Whether the user has answered anything beyond the defaults.
  bool get isStarted => _touched.isNotEmpty;

  /// Text controller for a text or number field, or a companion field.
  TextEditingController controllerFor(String name) => _controllers[name]!;

  /// The picked option of a single-choice field.
  String? choiceOf(String name) => _choices[name];

  /// The yes/no answer of a boolean field.
  bool? toggleOf(String name) => _toggles[name];

  /// The picked options of a multi-select field.
  Set<String> selectionOf(String name) => _selections[name] ?? const {};

  /// Whether [question]'s "Other" answer is chosen.
  bool isOtherChosen(AcpElicitationQuestion question) =>
      _others.contains(question.field.name);

  /// Picks [value] for a single choice; picking the current value again
  /// clears an optional choice.
  void choose(AcpElicitationQuestion question, String value) {
    final field = question.field;
    final clear = _choices[field.name] == value && !field.isRequired;
    _choices[field.name] = clear ? null : value;
    _others.remove(field.name);
    _touch(field.name);
  }

  /// Answers a yes/no question; the current answer again clears an
  /// optional one.
  void setToggle(AcpElicitationQuestion question, bool value) {
    final field = question.field;
    final clear = _toggles[field.name] == value && !field.isRequired;
    _toggles[field.name] = clear ? null : value;
    _touch(field.name);
  }

  /// Adds or removes [value] from a multi-select.
  void toggleOption(AcpElicitationQuestion question, String value) {
    final selected = _selections.putIfAbsent(question.field.name, () => {});
    if (!selected.remove(value)) selected.add(value);
    _touch(question.field.name);
  }

  /// Chooses or clears [question]'s "Other" answer. For a single choice,
  /// choosing it clears the picked option.
  void setOther(AcpElicitationQuestion question, {required bool chosen}) {
    final name = question.field.name;
    if (chosen) {
      _others.add(name);
      if (question.companionRole == AcpCompanionRole.otherOrNote) {
        _choices[name] = null;
      }
    } else {
      _others.remove(name);
    }
    _touch(name);
  }

  void _touch(String name) {
    _touched.add(name);
    _patternErrors.remove(name);
    notifyListeners();
  }

  /// Whether [question]'s companion text is sent, and as what.
  AcpCompanionRole? companionInUse(AcpElicitationQuestion question) {
    final role = question.companionRole;
    final name = question.field.name;
    return switch (role) {
      AcpCompanionRole.otherOrNote
          when _others.contains(name) || _choices[name] != null =>
        role,
      AcpCompanionRole.otherAnswer when _others.contains(name) => role,
      AcpCompanionRole.note => role,
      _ => null,
    };
  }

  /// Whether [question]'s companion text is a note on the picked option
  /// rather than the answer itself.
  bool companionIsNote(AcpElicitationQuestion question) =>
      switch (companionInUse(question)) {
        AcpCompanionRole.note => true,
        AcpCompanionRole.otherOrNote => !_others.contains(question.field.name),
        _ => false,
      };

  /// Values to send, keyed by property name.
  Map<String, Object?> content() {
    final content = <String, Object?>{};
    for (final question in questionnaire.questions) {
      final field = question.field;
      switch (field) {
        case AcpStringElicitationField(options: _?):
          if (_choices[field.name] case final value?) {
            content[field.name] = value;
          }
        case AcpStringElicitationField():
          // A required property is present even when empty; an optional
          // box left empty is unanswered.
          final text = _controllers[field.name]!.text;
          if (text.isNotEmpty || field.isRequired) content[field.name] = text;
        case AcpNumberElicitationField():
          final text = _controllers[field.name]!.text.trim();
          if (text.isNotEmpty) content[field.name] = field.parse(text);
        case AcpBooleanElicitationField():
          if (_toggles[field.name] case final value?) {
            content[field.name] = value;
          }
        case AcpMultiSelectElicitationField():
          final selected = _selections[field.name]!;
          if (selected.isNotEmpty || field.isRequired) {
            // Keep the agent's option order, not the tap order.
            content[field.name] = [
              for (final option in field.options)
                if (selected.contains(option.value)) option.value,
            ];
          }
        case AcpUnsupportedElicitationField():
          break;
      }
      if ((question.companion, companionInUse(question)) case (
        final companion?,
        _?,
      )) {
        final text = _controllers[companion.name]!.text;
        if (text.trim().isNotEmpty) content[companion.name] = text;
      }
    }
    return content;
  }

  /// Every current error, keyed by property name, whether or not it shows.
  Map<String, String> errors() {
    final errors = <String, String>{};
    for (final question in questionnaire.questions) {
      final field = question.field;
      final error = switch (field) {
        AcpStringElicitationField(options: _?) => _choiceError(
          field,
          _choices[field.name],
          other: _others.contains(field.name),
        ),
        AcpStringElicitationField() => field.validate(
          _controllers[field.name]!.text.isEmpty && !field.isRequired
              ? null
              : _controllers[field.name]!.text,
        ),
        AcpNumberElicitationField() => _numberError(field),
        AcpBooleanElicitationField() =>
          _toggles[field.name] == null && field.isRequired
              ? 'Choose yes or no'
              : field.validate(_toggles[field.name]),
        AcpMultiSelectElicitationField() => _multiError(field),
        AcpUnsupportedElicitationField() => field.validate(null),
      };
      if (error ?? _patternErrors[field.name] case final message?) {
        errors[field.name] = message;
      }
      if ((question.companion, companionInUse(question)) case (
        final companion?,
        _?,
      )) {
        final text = _controllers[companion.name]!.text;
        final companionError = text.trim().isEmpty
            ? null
            : companion.validate(text) ?? _patternErrors[companion.name];
        if (companionError != null) errors[companion.name] = companionError;
      }
    }
    return errors;
  }

  static String? _choiceError(
    AcpStringElicitationField field,
    String? value, {
    required bool other,
  }) {
    if (value == null) {
      return field.isRequired && !other ? 'Choose an option' : null;
    }
    return field.validate(value);
  }

  String? _numberError(AcpNumberElicitationField field) {
    final text = _controllers[field.name]!.text.trim();
    if (text.isEmpty) return field.isRequired ? 'Enter a number' : null;
    final parsed = field.parse(text);
    if (parsed == null) {
      return field.integer ? 'Enter a whole number' : 'Enter a number';
    }
    return field.validate(parsed);
  }

  String? _multiError(AcpMultiSelectElicitationField field) {
    final selected = _selections[field.name]!;
    if (selected.isEmpty && !field.isRequired) return null;
    final error = field.validate([
      for (final option in field.options)
        if (selected.contains(option.value)) option.value,
    ]);
    return switch (error) {
      final message? when message.startsWith('Choose at least') =>
        '$message options',
      final message? when message.startsWith('Choose at most') =>
        '${message.replaceFirst('Choose at most', 'Choose up to')} options',
      _ => error,
    };
  }

  /// The error to show for [name] now: once it has been changed, or after
  /// a send attempt.
  String? visibleError(String name, [Map<String, String>? all]) =>
      _sendAttempted || _touched.contains(name)
      ? (all ?? errors())[name]
      : null;

  /// Index of the first question with an error, or `null`.
  int? firstInvalidQuestion([Map<String, String>? all]) {
    final errors = all ?? this.errors();
    for (final (index, question) in questionnaire.questions.indexed) {
      if (errors.containsKey(question.field.name) ||
          (question.companion != null &&
              errors.containsKey(question.companion!.name))) {
        return index;
      }
    }
    return null;
  }

  /// Marks a send attempt so every error shows.
  void markSendAttempted() {
    if (_sendAttempted) return;
    _sendAttempted = true;
    notifyListeners();
  }

  /// Records fields whose value failed its pattern.
  void setPatternErrors(Set<String> names) {
    _patternErrors
      ..clear()
      ..addEntries([
        for (final name in names)
          MapEntry(name, AcpFormElicitation.patternMismatchMessage),
      ]);
    notifyListeners();
  }

  /// [question]'s answer as shown on the review page.
  AcpElicitationAnswerSummary summarize(AcpElicitationQuestion question) {
    final field = question.field;
    String? title(List<AcpElicitationOption> options, String value) => options
        .firstWhere(
          (option) => option.value == value,
          orElse: () => AcpElicitationOption(value: value, title: value),
        )
        .title;
    final companionText = switch (question.companion) {
      final companion? => _controllers[companion.name]!.text.trim(),
      null => '',
    };
    final usesCompanion =
        companionInUse(question) != null && companionText.isNotEmpty;
    final note = usesCompanion && companionIsNote(question)
        ? companionText
        : null;
    final otherText = usesCompanion && note == null ? companionText : null;
    final answer = switch (field) {
      AcpStringElicitationField(:final options?) =>
        switch (_choices[field.name]) {
          final value? => title(options, value),
          null => otherText,
        },
      AcpStringElicitationField() || AcpNumberElicitationField() =>
        switch (_controllers[field.name]!.text.trim()) {
          '' => null,
          final text => text,
        },
      AcpBooleanElicitationField() => switch (_toggles[field.name]) {
        true => 'Yes',
        false => 'No',
        null => null,
      },
      AcpMultiSelectElicitationField(:final options) => switch ([
        for (final option in options)
          if (_selections[field.name]!.contains(option.value)) option.title,
        ?otherText,
      ]) {
        [] => null,
        final picks => picks.join(', '),
      },
      AcpUnsupportedElicitationField() => null,
    };
    return AcpElicitationAnswerSummary(answer: answer, note: note);
  }

  /// Keeps the controllers alive while a sheet shows this draft.
  void hold() => _holds++;

  /// Lets go of a [hold].
  void unhold() {
    _holds--;
    _disposeIfDone();
  }

  /// Called by the owner once the request is gone; the draft is disposed
  /// as soon as no sheet holds it.
  void release() {
    _released = true;
    _disposeIfDone();
  }

  void _disposeIfDone() {
    if (_released && _holds <= 0 && !_disposed) dispose();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }
}
