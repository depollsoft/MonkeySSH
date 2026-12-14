import 'package:clock/clock.dart';

import '../models/acp_client_capabilities.dart';
import '../models/acp_elicitation.dart';
import '../models/acp_elicitation_questions.dart';
import '../models/acp_json.dart';
import 'agent_notification_privacy.dart';

/// The one visible prompt. A preview alone never grants a reply.
typedef AcpQuestionPreview = ({String question, bool canReply});

final _fieldName = RegExp(r'^[a-z][a-z0-9_]{0,39}$');
final _header = RegExp(r'^[\p{L}][\p{L}\p{N} ,-]{0,63}$', unicode: true);
final _choice = RegExp(
  r'^[\p{L}\p{N}][\p{L}\p{N} _().-]{0,79}$',
  unicode: true,
);
final _sensitive = RegExp(
  r'passw|passcode|passphrase|credential|secret|token|private|auth|pwd|(?:^|[^a-z])key(?:$|[^a-z])|(?:private|access|api|auth|public|signing|secret)key|keychain|ssh|otp|(?:^|[^a-z])pin(?:$|[^a-z])|pincode|(?:bank|device|user|access|numeric)pin|mfa|login|sign[ -]?in|security|verification|recovery|challenge|certificate|username|account|credit|(?:^|[^a-z])card(?:$|[^a-z])|(?:debit|payment)card|email|payment|wallet|identity|signature|biometric|contraseña|senha|passwort|mot de passe|密码|密碼|パスワード|permissão|permitir|rechazar|eliminar|borrar|excluir|autorizar|ausführen|löschen|erlauben|ablehnen|autoriser|supprimer|exécuter|rejeitar|許可|拒否|削除|実行|允许|允許|拒绝|删除|執行|执行|permission|approv|allow|den(y|ial)|grant|reject|execute|command|delete|destructive|terminal|shell|^yes$|^no$',
  caseSensitive: false,
  unicode: true,
);
final _claudeId = RegExp(r'^question_[0-9]+$');

bool _label(Object? value, RegExp shape) =>
    value is String &&
    value.trim() == value &&
    shape.hasMatch(value) &&
    !_sensitive.hasMatch(value);

bool _only(AcpJsonMap object, Set<String> keys) =>
    object.keys.every(keys.contains);

bool _validChoices(Object? raw, {bool titled = true}) {
  if (raw is! List || raw.length < 2 || raw.length > acpElicitationMaxOptions) {
    return false;
  }
  final seen = <Object?>{};
  for (final value in raw) {
    if (!titled) {
      if (!_label(value, _choice) || !seen.add(value)) return false;
      continue;
    }
    final option = AcpJson.object(value);
    if (option == null ||
        option.length != 2 ||
        !_label(option['const'], _choice) ||
        !_label(option['title'], _choice) ||
        !seen.add(option['const'])) {
      return false;
    }
  }
  return true;
}

// Accept only known companion layouts, with no defaults, hidden fields or
// extra constraints. Never fall back from a title to an ID or description.
String? _choiceQuestion(
  AcpFormElicitation form,
  AcpJsonMap properties,
  List<Object?> requiredNames,
) {
  final question = AcpElicitationQuestionnaire.of(form).questions.singleOrNull;
  if (question == null || question.companion == null) return null;
  final name = question.field.name;
  final field = AcpJson.object(properties[name]);
  final companion = AcpJson.object(properties[question.companion!.name]);
  if (!_label(name, _fieldName) ||
      field == null ||
      field['type'] != 'string' ||
      !_validChoices(field['oneOf']) ||
      companion == null ||
      companion['type'] != 'string') {
    return null;
  }
  if (_claudeId.hasMatch(name) && requiredNames.isEmpty) {
    if (question.companion!.name != '${name}_custom' ||
        companion.length != 2 ||
        companion['title'] != 'Other' ||
        field.length != 3 ||
        !_label(field['title'], _header) ||
        question.prompt != form.message) {
      return null;
    }
  } else {
    final meta = AcpJson.object(companion['_meta']);
    final link = AcpJson.object(meta?['codex']);
    if (requiredNames.singleOrNull != name ||
        question.companion!.name != '${name}_note' ||
        companion.length != 3 ||
        companion['title'] != 'Additional answer or note' ||
        meta?.length != 1 ||
        link?.length != 2 ||
        link?['questionId'] != name ||
        link?['role'] != 'user_note' ||
        !_only(field, const {'type', 'title', 'description', 'oneOf'}) ||
        field.containsKey('description') &&
            !_label(field['description'], _header) ||
        question.prompt != field['title'] ||
        form.message != 'Codex needs your input to continue.' &&
            form.message != question.prompt) {
      return null;
    }
  }
  return question.prompt;
}

/// Validate the complete ACP envelope before releasing a prompt. Kept in
/// step with the host's previewableQuestion. Only simple text can be sent.
AcpQuestionPreview? acpQuestionPreview(AcpPendingClientRequest? pending) {
  if (pending is! AcpPendingElicitation || pending.isRequestScoped) return null;
  final age = clock.now().difference(pending.requestedAt);
  if (age.isNegative || age > const Duration(minutes: 5)) return null;
  final params = AcpJson.object(pending.request.params);
  final form = pending.elicitation;
  if (params == null ||
      params.length != 4 ||
      params['mode'] != 'form' ||
      form is! AcpFormElicitation ||
      !form.canSubmit ||
      params['message'] != form.message ||
      form.message.isEmpty ||
      params['sessionId'] != pending.sessionId ||
      pending.sessionId.isEmpty) {
    return null;
  }
  final schema = AcpJson.object(params['requestedSchema']);
  final requiredNames = schema?['required'];
  final properties = AcpJson.object(schema?['properties']);
  if (schema == null ||
      schema['type'] != 'object' ||
      properties == null ||
      !_only(schema, const {
        'type',
        'properties',
        'required',
        'additionalProperties',
      }) ||
      schema.containsKey('additionalProperties') &&
          schema['additionalProperties'] != false ||
      requiredNames is! List<Object?>) {
    return null;
  }
  if (properties.length == 2) {
    final prompt = _choiceQuestion(form, properties, requiredNames);
    return prompt != null && isPlainAgentQuestion(prompt)
        ? (question: prompt, canReply: false)
        : null;
  }
  final field = form.schema.fields.singleOrNull;
  if (properties.length != 1 ||
      field is! AcpStringElicitationField ||
      !field.isRequired ||
      requiredNames.singleOrNull != field.name ||
      !_label(field.name, _fieldName) ||
      !isPlainAgentQuestion(form.message)) {
    return null;
  }
  final raw = AcpJson.object(properties[field.name]);
  if (raw == null ||
      raw['type'] != 'string' ||
      !_only(raw, const {
        'type',
        'title',
        'description',
        'minLength',
        'maxLength',
        'oneOf',
        'enum',
      })) {
    return null;
  }
  for (final key in ['title', 'description']) {
    if (raw.containsKey(key) && !_label(raw[key], _header)) return null;
  }
  final titled = raw.containsKey('oneOf');
  if (titled || raw.containsKey('enum')) {
    if (titled && raw.containsKey('enum') ||
        !_validChoices(raw[titled ? 'oneOf' : 'enum'], titled: titled) ||
        raw.containsKey('minLength') ||
        raw.containsKey('maxLength')) {
      return null;
    }
    return (question: form.message, canReply: false);
  }
  for (final key in ['minLength', 'maxLength']) {
    if (!raw.containsKey(key)) continue;
    final bound = raw[key];
    if (bound is! int ||
        bound < 0 ||
        bound > acpElicitationMaxStringValueCharacters) {
      return null;
    }
  }
  if ((field.minLength ?? 0) > field.inputLimit || field.inputLimit < 1) {
    return null;
  }
  final direct =
      const {
        'answer',
        'response',
        'note',
        'text',
        'name',
      }.contains(field.name) &&
      field.options == null &&
      field.companionOf == null &&
      !raw.containsKey('title') &&
      !raw.containsKey('description') &&
      _canReplyToPrompt(form.message);
  return (question: form.message, canReply: direct);
}

// Only the primary subject can qualify a reply. Context appended after
// "for", "on" or "in" must not upgrade a review-only decision.
bool _canReplyToPrompt(String prompt) {
  if (_requiresReview.hasMatch(prompt)) return false;
  // The complete question was already validated. CJK preference questions
  // have no word separators, so require a concrete subject and verb.
  if (!prompt.contains(' ')) return _compactPreference.hasMatch(prompt);
  if (prompt.split(' ').length < 3) return false;
  // In "How should I build the store?" the subject follows the verb.
  // In "Which store should I build?" it precedes it.
  final primary = _verbFirst.hasMatch(prompt)
      ? prompt.split(' ').last
      : prompt.split(_context).first;
  return _replySubject.hasMatch(primary);
}

final _requiresReview = RegExp(
  r'\b(deploy|deployment|environment|migration|port|listen|bind|run|nombre)\b',
);
final _compactPreference = RegExp(
  r'^(?:どの|どんな)(?:色|テーマ|名前|言語)(?:を|に|が)|(?:喜欢|喜歡|选择|選擇|使用|想用)(?:哪个|哪种|哪個|哪種|什么|什麼)(?:颜色|顏色|主题|主題|名字|名称|语言|語言)[？?]$',
);
final _verbFirst = RegExp('^(?:How|What|Where|When) (?:should|can|do) ');
final _context = RegExp(' (?:for|on|in|should|do|would) ');
final _replySubject = RegExp(
  r'\b(branch|color|colour|theme|project|feature|page|button|style|language|framework|library|approach|version|format|title|design|layout|size|test|tests|section|heading|release|milestone|task|priority|platform|component|module|package|summary|documentation|interface|screen|font|spacing|icon|draft|build|rama|nombre|tema|branche|couleur|Farbe|cor)\b',
);
