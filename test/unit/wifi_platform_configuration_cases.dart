import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void registerWifiPlatformConfigurationTests() {
  group('wifi_platform_configuration', () {
    group('Wi-Fi SSID platform configuration', () {
      test('android declares Wi-Fi SSID permissions', () {
        final manifest = File('android/app/src/main/AndroidManifest.xml')
            .readAsStringSync();

        expect(manifest, contains('android.permission.ACCESS_WIFI_STATE'));
      });

      test('ios enables Wi-Fi SSID entitlement and location prompt', () {
        final entitlements = File('ios/Runner/Runner.entitlements')
            .readAsStringSync();
        final infoPlist = File('ios/Runner/Info.plist').readAsStringSync();

        expect(
          entitlements,
          contains('com.apple.developer.networking.wifi-info'),
        );
        expect(
          infoPlist,
          contains('NSLocationAlwaysAndWhenInUseUsageDescription'),
        );
        expect(infoPlist, contains('current Wi-Fi network name'));
      });
    });
  });
}
