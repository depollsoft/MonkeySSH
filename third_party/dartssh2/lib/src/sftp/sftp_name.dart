import 'dart:convert';

import 'package:dartssh2/src/sftp/sftp_file_attrs.dart';
import 'package:dartssh2/src/ssh_message.dart';

class SftpName {
  final String filename;

  final String longname;

  final SftpFileAttrs attr;

  /// Differs between any two files of a folder. [filename] alone doesn't:
  /// bytes that aren't valid UTF-8 all decode to the same character.
  final String identity;

  SftpName({
    required this.filename,
    required this.longname,
    required this.attr,
    String? identity,
  }) : identity = identity ?? filename;

  factory SftpName.readFrom(SSHMessageReader reader) {
    final rawName = reader.readString();
    final filename = utf8.decode(rawName, allowMalformed: true);
    final longname = reader.readUtf8(allowMalformed: true);
    final attr = SftpFileAttrs.readFrom(reader);
    return SftpName(
      filename: filename,
      longname: longname,
      attr: attr,
      // No file name contains a slash, so this can't match a readable one.
      identity:
          filename.contains('\uFFFD') ? '/${latin1.decode(rawName)}' : null,
    );
  }

  void writeTo(SSHMessageWriter writer) {
    writer.writeUtf8(filename);
    writer.writeUtf8(longname);
    attr.writeTo(writer);
  }

  @override
  String toString() {
    return 'SftpName(filename: $filename, longname: $longname, attr: $attr)';
  }
}
