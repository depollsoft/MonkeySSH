// ignore_for_file: public_member_api_docs

import 'dart:io';

import 'package:mocktail/mocktail.dart';

class _FakeAddress extends Fake implements InterfaceAddress {
  _FakeAddress(this.address);

  @override
  final String address;
}

class _FakeNetworkInterface extends Fake implements NetworkInterface {
  _FakeNetworkInterface(this.name, String address)
    : addresses = [_FakeAddress(address)];

  @override
  final String name;

  @override
  final List<InterfaceAddress> addresses;
}

/// The networks that a device in a test is on. Counts how often they are read.
class FakeNetworks {
  FakeNetworks([this.addresses = const {}]);

  /// Interface names with their addresses.
  Map<String, String> addresses;
  int reads = 0;

  Future<List<NetworkInterface>> list() async {
    reads++;
    return [
      for (final MapEntry(:key, :value) in addresses.entries)
        _FakeNetworkInterface(key, value),
    ];
  }
}
