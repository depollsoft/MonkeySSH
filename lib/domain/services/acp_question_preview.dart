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

// Only reached for a visible, bounded prompt with one required text field.
// Check the same unmodified request again at dispatch. Neither a recognized
// noun, an opening phrase nor a field name grants permission to submit it.
bool _canReplyToPrompt(String prompt, String name) =>
    !_requiresReview(prompt) &&
    !_requiresReview(name) &&
    !_fragment.hasMatch(prompt) &&
    !_compound.hasMatch(prompt) &&
    !_asksForAction(prompt) &&
    _letters.allMatches(prompt).take(6).length == 6;

// Reject bare labels and missing context without requiring word separators
// in scripts that don't use them. A fragment may still be safe to display.
final _letters = RegExp(r'\p{L}', unicode: true);
final _fragment = RegExp(
  r'^[\p{P}\p{Zs}]*[\p{Ll}\p{Lu}\p{Lt}\p{M}]+[\p{P}\p{Zs}]*$',
  unicode: true,
);
final _compound = RegExp(
  r'[,:&+，、：；]|\p{Zs}{3}|[.!]\p{Zs}|[。！].|(?:^|[^a-z])(?:or|ou)(?:$|[^a-z])',
  caseSensitive: false,
  unicode: true,
);

// A provider can encode a request for authorization as free text. These
// are negative signals only. Never require a particular question opener.
final _delegatedAction = RegExp(
  r'(?:^|[^a-z])(?:may|can|could|shall)\p{Zs}+(?:i|we)\p{Zs}|'
  r'(?:^|[^a-z])(?:go ahead|on your behalf|instead of|take care of)(?:$|[^a-z])',
  caseSensitive: false,
  unicode: true,
);

// A proposed action is different from asking the user for a value.
// In a first-person proposal, only a simple selection with a separate
// visible subject is eligible. Unknown verbs and extra instructions open
// the card. Other phrasing and scripts require no translated template.
final _proposal = RegExp(
  r'(?:^|[^\p{L}])(?:should|would)\p{Zs}+(?:i|we)\p{Zs}+',
  caseSensitive: false,
  unicode: true,
);
final _selection = RegExp(
  r'^(?:use|choose|select|pick)\p{Zs}*\p{P}?$',
  caseSensitive: false,
  unicode: true,
);

bool _asksForAction(String prompt) {
  if (_delegatedAction.hasMatch(prompt)) return true;
  final proposal = _proposal.firstMatch(prompt);
  if (proposal == null) return false;
  final subject = prompt.substring(0, proposal.start).trim();
  return !_letters.hasMatch(subject) ||
      _fragment.hasMatch(subject) ||
      !_selection.hasMatch(prompt.substring(proposal.end));
}

// Storage and destructive operations require the full in-app context even
// when the question itself sounds like a simple selection.
final _storageRisk = RegExp(
  r'(?:^|[^a-z])(?:disks?|drives?|partitions?|volumes?|file[ -]?systems?|storage|mount|unmount|reformat\w*|purge|truncate|shred|destroy|erase|wipe)(?:$|[^a-z])',
  caseSensitive: false,
);

bool _requiresReview(String text) {
  bool risky(String value) =>
      _reviewOnly.hasMatch(value) ||
      _operational.hasMatch(value) ||
      _storageRisk.hasMatch(value);
  if (risky(text)) return true;
  final words = questionWords(text);
  return words != text && risky(words);
}

// These vetoes apply only to local Reply. A safe question about a service,
// deployment or ambiguous choice is still useful when opening its card.
final _operational = RegExp(
  r'(?:^|[^a-z])(?:restart|start|stop|reboot|reset|power|shut[ -]?down|terminate|kill|pause|resume|reload|enable|disable|roll[ -]?back|revert|restore|upgrade|update|apply|merge|commit|disconnect|connect|alter|edit|save|rename|sync|archive|transfer|forward|grant|server|services?|clusters?|operation|action|drop|rebalance|shard|route|reroute|traffic|endpoint|check|prod|env|db|script|branch)(?:$|[^a-z])|'
  'bereitstell|デプロイ|部署|reinici|detener|apagar|arrêter|redémarr|neustart|stoppen|ausschalten|перезапус|останов|выключ|再起動|再启动|重启|停止|关机|終了|재시작|중지',
  caseSensitive: false,
  unicode: true,
);

final _reviewOnly = RegExp(
  r'(?:^|[^a-z])(?:deploy[a-z]*|environments?|migrat[a-z]*|port|listen|bind|run|nombre|name|store|databases?|backup|release|production|publish|push|install|remove|write|overwrite|send|replace|purchase|pay|confirm|option|options|one|other|either|these|those|above|below|it|them|previous|following|selection|continue|proceed|next|sure|agree|okay|ok|yes|no)(?:$|[^a-z])|'
  r'(?:^|[^a-z])(?:this|that|esto|eso|rama|entorno|desplegar|producción|confirma|continuar|bestätigen|freigeben|confirmer|déployer|подтвердить)(?:$|[^a-z])|'
  'ブランチ|本番|確認|承認|同意|确认|生产环境|批准|배포|승인',
  caseSensitive: false,
  unicode: true,
);
