import 'package:clock/clock.dart';

import '../models/acp_client_capabilities.dart';
import '../models/acp_elicitation.dart';
import '../models/acp_elicitation_questions.dart';
import '../models/acp_json.dart';
import 'agent_question_text.dart';

/// The one visible prompt. A preview alone never grants a reply.
typedef AcpQuestionPreview = ({String question, bool canReply});

final _fieldName = RegExp(
  r'^[\p{L}\p{N}_][\p{L}\p{M}\p{N}_. -]{0,63}$',
  unicode: true,
);
final _claudeId = RegExp(r'^question_[0-9]+$');

bool _validName(String name) =>
    _fieldName.hasMatch(name) && safeQuestionMetadata(name);

bool _safeLabels(AcpJsonMap object) => const [
  'title',
  'description',
].every((key) => !object.containsKey(key) || safeQuestionMetadata(object[key]));

bool _only(AcpJsonMap object, Set<String> keys) =>
    object.keys.every(keys.contains);

bool _validChoices(Object? raw, {bool titled = true}) {
  if (raw is! List || raw.length < 2 || raw.length > acpElicitationMaxOptions) {
    return false;
  }
  final seen = <Object?>{};
  for (final value in raw) {
    if (!titled) {
      if (!safeQuestionMetadata(value) || !seen.add(value)) return false;
      continue;
    }
    final option = AcpJson.object(value);
    if (option == null ||
        !_only(option, const {'const', 'title', 'description'}) ||
        !_safeLabels(option) ||
        !safeQuestionMetadata(option['const']) ||
        !safeQuestionMetadata(option['title']) ||
        !seen.add(option['const'])) {
      return false;
    }
  }
  return true;
}

// Multi-select forms have one question and several choices. Their answer
// needs the full set of choices, so no notification can submit it.
bool _validMultiSelect(AcpJsonMap raw) {
  final items = AcpJson.object(raw['items']);
  if (raw['type'] != 'array' ||
      !_only(raw, const {
        'type',
        'title',
        'description',
        'items',
        'minItems',
        'maxItems',
      }) ||
      items == null ||
      items['type'] != 'string' ||
      !_only(items, const {'type', 'enum', 'anyOf'}) ||
      items.length != 2) {
    return false;
  }
  final titled = items.containsKey('anyOf');
  final options = items[titled ? 'anyOf' : 'enum'];
  if (options is! List || !_validChoices(options, titled: titled)) return false;
  final min = raw.containsKey('minItems') ? raw['minItems'] : 0;
  final max = raw.containsKey('maxItems') ? raw['maxItems'] : options.length;
  return min is int &&
      max is int &&
      min >= 0 &&
      min <= max &&
      max > 0 &&
      max <= options.length;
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
  if (!_validName(name) ||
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
        !safeQuestionMetadata(field['title']) ||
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
            !safeQuestionMetadata(field['description']) ||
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
  final requiredNames = schema != null && schema.containsKey('required')
      ? schema['required']
      : const <Object?>[];
  final properties = AcpJson.object(schema?['properties']);
  if (schema == null ||
      schema['type'] != 'object' ||
      properties == null ||
      !_safeLabels(schema) ||
      !_only(schema, const {
        'title',
        'description',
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
  if (properties.length == 2 && schema.containsKey('required')) {
    final prompt = _choiceQuestion(form, properties, requiredNames);
    return prompt != null && isPlainAgentQuestion(prompt)
        ? (question: prompt, canReply: false)
        : null;
  }
  final field = form.schema.fields.singleOrNull;
  if (properties.length != 1 ||
      field == null ||
      requiredNames.isNotEmpty && requiredNames.singleOrNull != field.name ||
      !_validName(field.name) ||
      !isPlainAgentQuestion(form.message)) {
    return null;
  }
  final raw = AcpJson.object(properties[field.name]);
  if (raw == null || !_safeLabels(raw)) return null;
  if (field is AcpMultiSelectElicitationField) {
    return _validMultiSelect(raw)
        ? (question: form.message, canReply: false)
        : null;
  }
  if (field is! AcpStringElicitationField ||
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
  // Optional fields, choices and guidance hidden from the alert can change
  // the meaning of a reply. Only offer it for one self-contained text field.
  final direct =
      field.isRequired &&
      field.options == null &&
      field.companionOf == null &&
      ![schema, raw].any(
        (item) => item.containsKey('title') || item.containsKey('description'),
      ) &&
      _canReplyToPrompt(form.message, field.name);
  return (question: form.message, canReply: direct);
}

// A form's free-text type says nothing about the consequence of an answer.
// A property ID can veto a reply but can never prove its purpose. Restrict
// direct answers to a self-contained presentation choice or display wording.
// Unrecognized requests still use the ordinary preview and exact review route.
bool _canReplyToPrompt(String prompt, String name) {
  final field = name.replaceAllMapped(
    _fieldBoundary,
    (match) => '${match[1]} ${match[2]}',
  );
  if (_requiresReview(prompt) || _requiresReview(field)) return false;
  // Compare only for local action eligibility. Never change the displayed
  // prompt, infer a subject from metadata or accept an extra instruction.
  final intent = prompt.toLowerCase().replaceAll(_spacing, ' ').trim();
  return _appearancePreference.hasMatch(intent) ||
      _displayCopyPreference.hasMatch(intent);
}

final _fieldBoundary = RegExp('([a-z0-9])([A-Z])');
final _spacing = RegExp(r'[\p{Z}¿?？؟.。]+', unicode: true);

// Match the scope and purpose together. A color mentioned as secondary
// context for a deployment, for example, cannot enable the reply action.
final _appearancePreference = RegExp(
  '^(?:'
  r'(?:[\p{L}\p{M}]+ )?(?:colou?r|theme|style) (?:should (?:i|we) (?:use|choose|pick)|do you (?:prefer|want)|would you (?:like|prefer))|'
  r'(?:[\p{L}\p{M}]+ )?(?:color|tema|cor|couleur|thème|farbe) (?:prefieres|você prefere|préférez-vous|soll ich verwenden)|'
  '(?:どの|どんな)(?:色|テーマ)を(?:使いますか|選びますか)|'
  '(?:你|您)?(?:喜欢|喜歡|想用)(?:哪种|哪種|什么|什麼)(?:颜色|顏色|主题|主題)'
  r')$',
  unicode: true,
);

// Require an explicit selection of display copy for a UI surface. A
// generic request for text may require project details that are not visible.
final _displayCopyPreference = RegExp(
  '^(?:pick|choose|suggest) (?:a |the )?(?:caption|tone|title|label|heading|nickname) '
  'for (?:the |a )?(?:home |welcome |demo |landing )?'
  r'(?:page|screen|message|panel|button|workspace)$',
);

bool _requiresReview(String text) =>
    _reviewOnly.hasMatch(text) || _operational.hasMatch(text);

// These are vetoes for the local Reply action only. Keep a complete preview
// available for in-app review irrespective of how the provider phrases it.
final _operational = RegExp(
  r'(?:^|[^a-z])(?:restart|start|stop|reboot|reset|power|shut[ -]?down|terminate|kill|pause|resume|reload|enable|disable|roll[ -]?back|revert|restore|upgrade|update|apply|merge|commit|disconnect|connect|erase|destroy|wipe|server|service|cluster)(?:$|[^a-z])|'
  'reinici|detener|apagar|arrêter|redémarr|neustart|stoppen|ausschalten|перезапус|останов|выключ|再起動|再启动|重启|停止|关机|終了|재시작|중지',
  caseSensitive: false,
  unicode: true,
);

final _reviewOnly = RegExp(
  r'(?:^|[^a-z])(?:deploy[a-z]*|environments?|migrat[a-z]*|port|listen|bind|run|nombre|name|store|databases?|backup|release|production|publish|push|install|remove|write|overwrite|send|replace|purchase|pay|confirm|option|options|one|these|those|above|below|it|them|continue|proceed|next|sure|agree|okay|ok|yes|no)(?:$|[^a-z])|'
  r'(?:^|[^a-z])(?:this|that|esto|eso|entorno|desplegar|producción|confirma|continuar|bestätigen|freigeben|confirmer|déployer|подтвердить)(?:$|[^a-z])|'
  '本番|確認|承認|同意|确认|生产环境|批准|배포|승인',
  caseSensitive: false,
);
