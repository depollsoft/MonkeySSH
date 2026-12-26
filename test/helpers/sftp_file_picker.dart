// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

/// File dialogs for the SFTP screens: they pick [files] or [directoryUri], and
/// save to [saveDestination] unless told to fail. Null means cancelled.
class SftpFilePicker extends FilePickerPlatform {
  List<PlatformFile> files = [];
  Uri? directoryUri;
  Completer<void>? pickDirectoryGate;
  Uri? saveDestination;
  Uint8List? savedBytes;
  Uint8List? streamSavedBytes;
  int streamSaveChunkCount = 0;
  final savedNames = <String>[];
  String? savedMimeType;
  bool supportsStreamSave = false;
  bool failSave = false;
  Completer<void>? streamOpenGate;
  Exception? pickError;
  Exception? saveError;

  @override
  bool get supportsSaveFileFromStream => supportsStreamSave;

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    if (pickError != null) {
      throw pickError!;
    }
    return files;
  }

  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    savedNames.add(fileName);
    savedMimeType = mimeType;
    savedBytes = bytes;
    if (saveError != null) {
      throw saveError!;
    }
    if (failSave) {
      throw const FileSystemException('provider rejected save');
    }
    if (saveDestination?.scheme == 'file') {
      await File.fromUri(saveDestination!).writeAsBytes(bytes);
    }
    return saveDestination;
  }

  @override
  Future<Uri?> saveFileFromStream({
    required String fileName,
    required Stream<Uint8List> data,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    savedNames.add(fileName);
    savedMimeType = mimeType;
    if (saveError != null) {
      throw saveError!;
    }
    if (failSave) {
      throw const FileSystemException('provider rejected save');
    }
    await streamOpenGate?.future;
    if (saveDestination == null) {
      return null;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in data) {
      streamSaveChunkCount++;
      builder.add(chunk);
    }
    final collected = builder.takeBytes();
    streamSavedBytes = collected;
    if (saveDestination?.scheme == 'file') {
      await File.fromUri(saveDestination!).writeAsBytes(collected);
    }
    return saveDestination;
  }

  // The platform default builds the URI for `defaultTargetPlatform`, which
  // tests override, while the app reads it back with the host's path style. A
  // real picker's URI always matches the host.
  @override
  Future<Uri?> pickDirectory({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    await pickDirectoryGate?.future;
    return directoryUri;
  }
}
