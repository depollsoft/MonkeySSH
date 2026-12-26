import 'push_background_message_cases.dart';
import 'push_crypto_cases.dart';
import 'push_kind_filter_cases.dart';
import 'push_messaging_gateway_cases.dart';
import 'push_notification_service_cases.dart';

void main() {
  registerDomainServicesPushMessagingGatewayTests();
  registerDomainServicesPushPushBackgroundMessageTests();
  registerDomainServicesPushPushCryptoTests();
  registerDomainServicesPushPushKindFilterTests();
  registerDomainServicesPushPushNotificationServiceTests();
}
