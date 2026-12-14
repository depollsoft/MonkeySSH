/// Shared negative safety checks for untrusted ACP form text. These detect
/// indicators, not all private content. A match always keeps the form private.
/// Run dart run tool/sync_question_policy.dart after changing these rules.
library;

/// Case-sensitive word boundaries for acronym and camel-case identifiers.
/// Split the acronym first so clientSSHKey becomes client SSH Key.
const questionWordBoundaries = [
  r'(\p{Lu})(\p{Lu}\p{Ll})',
  r'([\p{Ll}\p{N}])(\p{Lu})',
];

final _boundaries = [
  for (final pattern in questionWordBoundaries) RegExp(pattern, unicode: true),
];

/// Only for risk detection. The original text is never modified for display.
String questionWords(String value) {
  var words = value;
  for (final boundary in _boundaries) {
    words = words.replaceAllMapped(boundary, (m) => '${m[1]} ${m[2]}');
  }
  return words;
}

/// Splitting a name like GitHub must not invent a command and argument.
const questionLiteralRisks = [
  // Controls, direction changes, separators, invisible and malformed text.
  r'[\p{C}\p{Zl}\p{Zp}�͏⠀ㅤ]|^\p{Z}|\p{Z}$|\p{M}{4}',
  // Paths, links, code, shell substitutions, flags and serialized objects.
  r'[\\/<>{}\[\]|$=;\x60@]|&&|--[a-z]|(?:https?|ftp|file|data|mailto|javascript):|www\.',
  r'(?:^|[^a-z])(?:rm|cat|git|npm|npx|pip|docker|kubectl|python[0-9]*|echo|printf|export|sh|ls|cd|mv|cp|brew)\p{Zs}+(?:-|[a-z0-9])',
];

/// Common subset of Unicode regex syntax in Dart, Go RE2 and Foundation.
/// Only inspect bounded input. Metadata is checked but never displayed.
const questionMetadataRisks = [
  r'(?:^|[^a-z])(?:sudo|bash|zsh|powershell|cmd|curl|wget|chmod|chown|eval|exec|whoami|ssh)(?:$|[^a-z])',
  // Credential, authentication, identity and financial fields. Include
  // camelCase and delimited IDs without treating "mapping" as a PIN.
  'passw|pass[ _-]?(?:word|code|phrase)|one[ _-]?time[ _-]?(?:code|pin|pass)|verification[ _-]?code|credential|secret|token|private|auth|pwd|keychain|(?:api|access|public|signing|ssh|encryption|decryption|licen[cs]e)[_ -]?keys?',
  r'(?:^|[^a-z])(?:keys?|pins?|cards?|otp|mfa|2fa|cvv|cvc|ssn)(?:$|[^a-z])|2[ _-]?fa(?:$|[^a-z])|(?:pin|mfa|otp|2fa|cvv|cvc)(?:code|value|number|input)|(?:bank|device|user|access|numeric)pin|(?:debit|payment|gift)[ _-]?cards?|card[ _-]?(?:number|holder|pin|code|details)',
  'login|sign[ _-]?in|security|verification|recovery|challenge|certificate|user[ _-]?name|account|credit|e[-_ ]?mail|payment|wallet|identity|signature|(?:passport|routing|phone)[ _-]?number|social[ _-]?security|biometric|bearer|mnemonic',
  'contraseña|senha|mot de passe|парол|كلمة المرور|पासवर्ड|密码|密碼|パスワード|비밀번호|암호|認証|验证码|暗証',
  // Permission, tool and destructive requests are always reviewed privately.
  r'permission|permit|consent|approv|allow|den(y|ial)|grant|reject|execute|command|delete|destructive|terminal|shell|raw[ _-]?(?:input|output)|tool[ _-]?(?:call|input|output)|(?:^|[^a-z])(?:url|uri|cmd|stdin|stdout|stderr|jsonrpc)(?:$|[^a-z])|^yes$|^no$',
  'permissão|permitir|rechazar|eliminar|borrar|excluir|autorizar|ausführen|löschen|erlauben|ablehnen|autoriser|supprimer|exécuter|rejeitar|удалить|許可|拒否|削除|実行|允许|允許|拒绝|删除|執行|执行',
];

/// Additional vetoes for the one string that can leave the form. No
/// required language, punctuation, opening phrase or subject vocabulary.
const questionPromptRisks = [
  r'(?:^|\p{Z})-[a-z]+(?:$|\p{Z})|[a-z][a-z0-9+.-]*:[^\p{Z}]|^(?:ls|pwd|uname|id|env|date|ps|exit|reboot)$',
  // Filenames, domain names, opaque identifiers, tokens and numeric codes.
  r'[\p{L}\p{N}][.。．][a-z0-9]|(?:^|\p{Z})\.[a-z]|[a-z0-9]_[a-z0-9]|[a-z0-9_-]{24}|[a-f0-9]{16}|[0-9]{6}|(?:sk|pk|ghp|xox[baprs])[-_]',
  // Explicit confirmations, competing prompts and provider boilerplate.
  r'(?:yes\p{Zs}+or\p{Zs}+no|(?:would you like|do you want) me to |is it (?:ok|okay) to )',
  r'…|\.{3}|[?？؟].+|(?:should|could|would) (?:i|we|you)$|needs your input to continue|should i do next|proceed|(?:i|we) (?:overwrite|remove) |(?:can|may) (?:i|we) (?:update|change|modify|open|read|write|run) ',
];

RegExp _risk(List<String> rules) =>
    RegExp(rules.join('|'), caseSensitive: false, unicode: true);
final _literal = _risk(questionLiteralRisks);
final _metadata = _risk(questionMetadataRisks);
final _prompt = _risk(questionPromptRisks);
final _letters = RegExp(r'\p{L}', unicode: true);

// Check command syntax on the original only. Check both forms for
// credential markers, including those inside compound identifiers.
bool _allowed(String text, {required bool prompt}) {
  bool blocked(String value) =>
      _metadata.hasMatch(value) || (prompt && _prompt.hasMatch(value));
  if (_literal.hasMatch(text) || blocked(text)) return false;
  final words = questionWords(text);
  return words == text || !blocked(words);
}

/// The bridge applies the same checks to each field, label and option.
bool safeQuestionMetadata(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.runes.length <= 256 &&
    _allowed(value, prompt: false);

/// Only a complete, short native form message can be released. Never trim,
/// redact or shorten the agent's words to make them eligible for display.
bool isPlainAgentQuestion(String text) =>
    text.runes.length <= 96 &&
    _letters.allMatches(text).take(2).length == 2 &&
    _allowed(text, prompt: true);
