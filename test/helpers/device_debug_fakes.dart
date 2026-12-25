// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:monkeyssh/domain/services/device_debug_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

class FakeAndroidDeviceDebugPlatform implements AndroidDeviceDebugPlatform {
  final endpoints = <AndroidAdbServiceKind, AndroidAdbEndpoint?>{};
  Completer<AndroidAdbEndpoint?>? pendingConnectEndpoint;
  bool wirelessDebuggingSupported = true;
  bool pairingPromptAllowed = true;
  bool returnToAppSucceeds = true;
  final returnToAppCalls = <String>[];
  int returnPromptHiddenCount = 0;
  final events = <String>[];
  final pairingPromptStatuses = <String>[];
  int pairingPromptHiddenCount = 0;
  // ignore: close_sinks
  final pairingCodes = StreamController<String>.broadcast();

  @override
  Stream<String> get submittedPairingCodes => pairingCodes.stream;

  @override
  Future<bool> showPairingCodePrompt({
    required String status,
    bool busy = false,
  }) async {
    pairingPromptStatuses.add(status);
    return pairingPromptAllowed;
  }

  @override
  Future<void> hidePairingCodePrompt() async {
    pairingPromptHiddenCount++;
    events.add('hide');
  }

  @override
  Future<bool> returnToApp({required String status}) async {
    events.add('return');
    returnToAppCalls.add(status);
    return returnToAppSucceeds;
  }

  @override
  Future<void> hideReturnPrompt() async {
    events.add('hideReturn');
    returnPromptHiddenCount++;
  }

  @override
  bool get supported => true;

  @override
  Future<bool> isWirelessDebuggingSupported() async =>
      wirelessDebuggingSupported;

  @override
  Future<AndroidAdbEndpoint?> discoverEndpoint(
    AndroidAdbServiceKind kind, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (pendingConnectEndpoint case final pending?
        when kind == AndroidAdbServiceKind.connect) {
      return pending.future;
    }
    return endpoints[kind];
  }

  @override
  Future<bool> openDeveloperOptions() async => true;
}

class FakeRemoteAdbCommandRunner implements RemoteAdbCommandRunner {
  bool available = true;
  bool pairingSupported = true;
  RemoteListenerScope listenerScopeResult = RemoteListenerScope.loopback;
  DeviceDebugException? listenerScopeError;
  DeviceDebugException? connectError;
  Exception? disconnectError;
  Completer<RemoteAdbCommandResult>? pendingConnect;
  Completer<RemoteAdbCommandResult>? pendingPair;
  Completer<RemoteAdbCommandResult>? pendingDisconnect;
  final connectResults = <RemoteAdbCommandResult>[];
  RemoteAdbCommandResult pairResult = const RemoteAdbCommandResult(
    exitCode: 0,
    output: 'Successfully paired to 127.0.0.1:41001',
  );
  final pairedCodes = <String>[];
  final connectAddresses = <String>[];
  final disconnectAddresses = <String>[];

  @override
  Future<RemoteAdbCommandResult> connect(
    SshSession session, {
    required String address,
  }) async {
    connectAddresses.add(address);
    if (connectError case final error?) {
      throw error;
    }
    if (pendingConnect case final pending?) {
      return pending.future;
    }
    return connectResults.removeAt(0);
  }

  @override
  Future<RemoteAdbCommandResult> disconnect(
    SshSession session, {
    required String address,
  }) async {
    disconnectAddresses.add(address);
    if (disconnectError case final error?) {
      throw error;
    }
    if (pendingDisconnect case final pending?) {
      return pending.future;
    }
    return const RemoteAdbCommandResult(exitCode: 0, output: 'disconnected');
  }

  @override
  Future<bool> isAvailable(SshSession session) async => available;

  @override
  Future<RemoteListenerScope> listenerScope(
    SshSession session,
    int port,
  ) async {
    if (listenerScopeError case final error?) {
      throw error;
    }
    return listenerScopeResult;
  }

  @override
  Future<bool> supportsPairing(SshSession session) async => pairingSupported;

  @override
  Future<RemoteAdbCommandResult> pair(
    SshSession session, {
    required String address,
    required String pairingCode,
  }) async {
    pairedCodes.add(pairingCode);
    if (pendingPair case final pending?) {
      return pending.future;
    }
    return pairResult;
  }
}
