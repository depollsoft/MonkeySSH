// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:monkeyssh/data/security/secret_encryption_service.dart';

class PausingSecretEncryptionService extends SecretEncryptionService {
  PausingSecretEncryptionService() : super.forTesting();

  Completer<void> started = Completer<void>();
  Completer<void> resume = Completer<void>();
  int validationCount = 0;
  int decryptCount = 0;

  @override
  bool isValidEncryptedEnvelope(String value) {
    validationCount++;
    return super.isValidEncryptedEnvelope(value);
  }

  bool pauseDecrypt = false;
  bool pauseEncrypt = false;
  bool failNextDecrypt = false;

  void resetPause() {
    started = Completer<void>();
    resume = Completer<void>();
  }

  @override
  Future<String?> decryptNullable(String? value) async {
    decryptCount++;
    final shouldFail = failNextDecrypt;
    if (shouldFail) {
      failNextDecrypt = false;
    }
    if (pauseDecrypt) {
      pauseDecrypt = false;
      final currentStarted = started;
      final currentResume = resume;
      if (!currentStarted.isCompleted) {
        currentStarted.complete();
      }
      await currentResume.future;
    }
    if (shouldFail) {
      throw StateError('transient decrypt failure');
    }
    return super.decryptNullable(value);
  }

  @override
  Future<String?> encryptNullable(String? value) async {
    if (pauseEncrypt) {
      pauseEncrypt = false;
      final currentStarted = started;
      final currentResume = resume;
      if (!currentStarted.isCompleted) {
        currentStarted.complete();
      }
      await currentResume.future;
    }
    return super.encryptNullable(value);
  }
}
