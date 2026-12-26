import 'package:monkeyssh/domain/models/acp_elicitation.dart';

/// The form an agent shows to ask for [properties].
AcpFormElicitation formElicitation(
  Map<String, Object?> properties, {
  String message = 'Please answer the following questions.',
  List<String> required = const [],
}) => AcpElicitationRequest.parse(
  {
    'sessionId': 's',
    'mode': 'form',
    'message': message,
    'requestedSchema': {
      'type': 'object',
      'properties': properties,
      'required': required,
    },
  },
  formSupported: true,
  urlSupported: false,
) as AcpFormElicitation;

/// The part of a schema that offers [values] to choose one from.
Map<String, Object?> oneOf(List<String> values) => {
  'oneOf': [
    for (final value in values) {'const': value, 'title': value},
  ],
};
