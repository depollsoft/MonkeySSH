// ignore_for_file: public_member_api_docs

import 'dart:io';
import 'dart:typed_data';

import 'package:mocktail/mocktail.dart';

class _FakeAddress extends Fake implements InterfaceAddress {
  _FakeAddress(String address) : _address = InternetAddress(address);

  final InternetAddress _address;

  @override
  String get address => _address.address;

  @override
  InternetAddressType get type => _address.type;

  @override
  Uint8List get rawAddress => _address.rawAddress;

  @override
  bool get isLoopback => _address.isLoopback;
}

class _FakeNetworkInterface extends Fake implements NetworkInterface {
  _FakeNetworkInterface(this.name, String addresses)
    : addresses = [
        for (final address in addresses.split(' ')) _FakeAddress(address),
      ];

  @override
  final String name;

  @override
  final List<InterfaceAddress> addresses;
}

/// The networks that a device in a test is on. Counts how often they are read.
class FakeNetworks {
  FakeNetworks([this.addresses = const {}]);

  /// Interface names with their addresses, separated by spaces. Loopback is
  /// always there too.
  Map<String, String> addresses;

  /// Whether the device lets the app read them.
  bool isReadable = true;
  int reads = 0;

  Future<List<NetworkInterface>> list() async {
    reads++;
    return [
      if (isReadable) _FakeNetworkInterface('lo0', '127.0.0.1 ::1'),
      if (isReadable)
        for (final MapEntry(:key, :value) in addresses.entries)
          _FakeNetworkInterface(key, value),
    ];
  }
}
