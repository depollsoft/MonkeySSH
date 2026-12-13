import 'package:flutter/foundation.dart';

import 'acp_elicitation.dart';

/// How the answer sheet lays out a form-mode elicitation.
enum AcpElicitationLayout {
  /// One question on one page, sent directly.
  single,

  /// Several questions, one per page, followed by a review page.
  paged,

  /// An ordinary form: every field on one scrolling page.
  form,
}

/// What an agent's free-text companion field means for its question.
enum AcpCompanionRole {
  /// For an optional single choice: the answer itself when no option is
  /// picked ("Other"), or a note on the picked option. Claude Code's
  /// `question_N_custom` field works this way.
  otherOrNote,

  /// For a multi-select: one more answer that joins the picked options.
  otherAnswer,

  /// A note beside the answer, such as Codex's per-question note field.
  note,
}

/// The visible parts of one reply. Only these strings go into the timeline,
/// never a form's schema, option IDs, defaults or unselected alternatives.
typedef AcpQuestionAnswer = ({String question, String? answer, String? note});

/// One question in a form-mode elicitation: the field that holds the answer
/// and, when the agent sent one, the free-text field that goes with it.
@immutable
final class AcpElicitationQuestion {
  /// Creates a question.
  const AcpElicitationQuestion({
    required this.field,
    required this.prompt,
    this.companion,
    this.companionRole,
    this.tag,
    this.detail,
  });

  /// The field that holds the answer.
  final AcpElicitationField field;

  /// The agent's free-text "other" or note field for [field], if any.
  final AcpStringElicitationField? companion;

  /// The question itself: the most prominent text on its page.
  final String prompt;

  /// A short name for the question, for tabs and the review page.
  final String? tag;

  /// Help shown under [prompt].
  final String? detail;

  /// What [companion] means for this question; set exactly when
  /// [companion] is.
  final AcpCompanionRole? companionRole;

  /// [tag], or [prompt] when the question has no short name.
  String get shortLabel => tag ?? prompt;

  /// Resolves a draft or submitted value to the labels the user chose.
  /// [companionText] is present only when the companion is in use.
  AcpQuestionAnswer summarize(Object? value, String? companionText) {
    final extra = AcpElicitationQuestionnaire._text(companionText);
    final isNote =
        companionRole == AcpCompanionRole.note ||
        (companionRole == AcpCompanionRole.otherOrNote && value != null);
    final other = isNote ? null : extra;
    final answer = switch (field) {
      AcpStringElicitationField(:final options?) =>
        options.where((option) => option.value == value).firstOrNull?.title ??
            other,
      AcpStringElicitationField() || AcpNumberElicitationField() =>
        AcpElicitationQuestionnaire._text(value?.toString()),
      AcpBooleanElicitationField() => switch (value) {
        true => 'Yes',
        false => 'No',
        _ => null,
      },
      AcpMultiSelectElicitationField(:final options) => switch ([
        for (final option in options)
          if (value is Iterable && value.contains(option.value)) option.title,
        ?other,
      ]) {
        [] => null,
        final picks => picks.join(', '),
      },
      AcpUnsupportedElicitationField() => null,
    };
    return (question: prompt, answer: answer, note: isNote ? extra : null);
  }
}

/// A form-mode elicitation read as questions.
///
/// Agents that ask questions through a form send each question as a choice
/// field followed by a free-text field for an "other" answer or a note.
/// Those pairs are folded into one question, and a request made of them is
/// shown one question at a time. Any other form keeps the field-per-row
/// layout, with the agent's titles as labels.
@immutable
final class AcpElicitationQuestionnaire {
  const AcpElicitationQuestionnaire._({
    required this.questions,
    required this.layout,
    this.intro,
  });

  /// Reads [request] as questions.
  factory AcpElicitationQuestionnaire.of(AcpFormElicitation request) {
    final fields = request.schema.fields;
    final byName = {for (final field in fields) field.name: field};
    final companions = <String, AcpStringElicitationField>{};
    // Questions whose companion follows Claude Code's naming, where the
    // field title is the short header and the description the question.
    final headerTitled = <String>{};
    for (final field in fields) {
      if (field is! AcpStringElicitationField ||
          field.options != null ||
          field.format != null ||
          field.isRequired) {
        continue;
      }
      final named = field.companionOf;
      final suffixed = _claudeCustomField.firstMatch(field.name)?.group(1);
      final target = named ?? suffixed;
      if (target == null || target == field.name) continue;
      final primary = byName[target];
      final eligible = switch (primary) {
        null || AcpUnsupportedElicitationField() => false,
        // A field that is itself a companion never takes one.
        AcpStringElicitationField(options: null, companionOf: _?) => false,
        // A suffix alone is weak evidence; only Claude Code's own
        // `question_N` / `question_N_custom` pairs over a choice count.
        _ when named == null =>
          _claudeQuestionField.hasMatch(target) && _isChoice(primary),
        _ => true,
      };
      if (!eligible || companions.containsKey(target)) continue;
      companions[target] = field;
      if (named == null) headerTitled.add(target);
    }
    final consumed = {for (final field in companions.values) field.name};
    // A field the agent links through `_meta` (such as Codex's `user_note`) is
    // a note, while inferred "Other"/"Custom" companions (`<id>__other`,
    // `<id>_other`, OpenCode `qN_custom`, Antigravity `qN_other`, and Claude
    // Code `question_N_custom`) answer or annotate by the kind of question
    // they sit beside.
    AcpCompanionRole? roleFor(AcpElicitationField field) {
      final companion = companions[field.name];
      if (companion == null) return null;
      if (!headerTitled.contains(field.name) &&
          !_isOtherCompanion(field, companion)) {
        return AcpCompanionRole.note;
      }
      return switch (field) {
        AcpMultiSelectElicitationField() => AcpCompanionRole.otherAnswer,
        _ when !field.isRequired => AcpCompanionRole.otherOrNote,
        _ => AcpCompanionRole.note,
      };
    }

    final primaries = [
      for (final field in fields)
        if (!consumed.contains(field.name)) field,
    ];
    final message = request.message.trim();
    if (companions.isEmpty) {
      return AcpElicitationQuestionnaire._(
        layout: AcpElicitationLayout.form,
        questions: [
          for (final field in primaries)
            AcpElicitationQuestion(
              field: field,
              prompt:
                  primaries.length == 1 &&
                      _text(field.title) == null &&
                      message.isNotEmpty
                  ? message
                  : field.label,
              detail: _text(field.description),
            ),
        ],
      );
    }
    final single = primaries.length == 1;
    var messageUsed = false;
    final questions = <AcpElicitationQuestion>[];
    for (final field in primaries) {
      final title = _text(field.title);
      final description = _text(field.description);
      final companion = companions[field.name];
      if (headerTitled.contains(field.name)) {
        // Claude Code: title is the header; the question is the description,
        // or the request message when there is only one question.
        final prompt =
            description ?? (single && message.isNotEmpty ? message : null);
        if (prompt != null && prompt == message) messageUsed = true;
        questions.add(
          AcpElicitationQuestion(
            field: field,
            companion: companion,
            companionRole: roleFor(field),
            prompt: prompt ?? title ?? field.name,
            tag: prompt == null ? null : title,
          ),
        );
        continue;
      }
      // Otherwise the title is the question. A short description reads as a
      // header (Codex sends its question header there); a long one is help.
      final shortDescription =
          description != null &&
          description.length <= _tagLimit &&
          !description.contains('\n');
      questions.add(
        AcpElicitationQuestion(
          field: field,
          companion: companion,
          companionRole: roleFor(field),
          prompt: title ?? description ?? field.name,
          tag: title != null && shortDescription ? description : null,
          detail: title != null && !shortDescription ? description : null,
        ),
      );
    }
    return AcpElicitationQuestionnaire._(
      layout: single ? AcpElicitationLayout.single : AcpElicitationLayout.paged,
      questions: questions,
      intro: messageUsed || message.isEmpty ? null : message,
    );
  }

  /// Keeps only submitted fields, in the order the agent asked them.
  /// An explicit empty selection is different from an omitted optional field.
  List<AcpQuestionAnswer> answers(Map<String, Object?> content) {
    final answers = <AcpQuestionAnswer>[];
    for (final question in questions) {
      final value = content[question.field.name];
      final reply = question.summarize(
        value,
        content[question.companion?.name] as String?,
      );
      if (reply.answer != null || reply.note != null) {
        answers.add(reply);
      } else if (value != null) {
        answers.add((
          question: question.prompt,
          answer: value is List ? 'None selected' : 'Left blank',
          note: null,
        ));
      }
    }
    return answers;
  }

  /// The questions in the agent's order.
  final List<AcpElicitationQuestion> questions;

  /// How the sheet lays the questions out.
  final AcpElicitationLayout layout;

  /// The request message, when it introduces the questions rather than
  /// being one of them.
  final String? intro;

  static final _claudeCustomField = RegExp(r'^(question_\d+)_custom$');
  static final _claudeQuestionField = RegExp(r'^question_\d+$');
  static final _numberedQuestionField = RegExp(r'^q\d+$');

  /// Longest description read as a short header.
  static const _tagLimit = 32;

  static bool _isOtherCompanion(
    AcpElicitationField primary,
    AcpStringElicitationField companion,
  ) {
    final name = companion.name;
    final target = primary.name;
    if (name == '${target}__other' || name == '${target}_other') {
      return _isChoice(primary);
    }
    if (name == '${target}_custom') {
      return _isChoice(primary) &&
          (_claudeQuestionField.hasMatch(target) ||
              _numberedQuestionField.hasMatch(target));
    }
    return false;
  }

  static bool _isChoice(AcpElicitationField field) => switch (field) {
    AcpStringElicitationField(options: _?) => true,
    AcpMultiSelectElicitationField() => true,
    _ => false,
  };

  static String? _text(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }
}
