// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:monkeyssh/presentation/controllers/acp_inline_terminal_controller.dart';

final class FakeInlineProcess implements AcpInlineTerminalProcess {
  final outputController = StreamController<List<int>>.broadcast();
  final exit = Completer<int?>();
  final written = <List<int>>[];
  final resizes = <(int, int)>[];
  bool stopped = false;
  bool closed = false;

  @override
  Stream<List<int>> get output => outputController.stream;

  @override
  Future<int?> get exitStatus => exit.future;

  @override
  void write(List<int> bytes) => written.add(bytes);

  @override
  void resize(int columns, int rows) => resizes.add((columns, rows));

  @override
  void stop() {
    stopped = true;
    close();
  }

  @override
  void close() {
    closed = true;
    if (!exit.isCompleted) exit.complete(null);
  }

  void emit(String text) => outputController.add(utf8.encode(text));

  String get writtenText =>
      utf8.decode(written.expand((chunk) => chunk).toList());
}
