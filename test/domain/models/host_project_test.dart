import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';

void main() {
  test('decode skips malformed, duplicate and unsafe entries in order', () {
    for (final raw in [null, '', 'oops', '{}', 'null', '[1, false]']) {
      expect(decodeHostProjects(raw), isEmpty);
    }
    final projects = decodeHostProjects(r'''
    [
      {"name":" web ", "directory":" ~/web "},
      {"name":"web", "directory":"/duplicate"},
      {"name":true,"directory":"~/bad"},
      {"name":"no directory"},
      {"name":"   ","directory":"/bad"},
      {"name":"bad\nname","directory":"/bad"},
      {"name":"control","directory":"~/one\u0000two"},
      {"name":"api","directory":"~/api"}
    ]''');
    expect(projects, [
      const HostProject(name: 'web', directory: '~/web'),
      const HostProject(name: 'api', directory: '~/api'),
    ]);
    expect(decodeHostProjects(encodeHostProjects(projects)), projects);
    expect(encodeHostProjects([]), isNull);
  });

  test('project names respect the 128-byte UTF-8 boundary', () {
    expect(validateProjectName('é' * 64, []), isNull);
    expect(validateProjectName('é' * 65, []), isNotNull);
    expect(validateProjectName('app', ['app']), isNotNull);
    expect(validateProjectName('v1.2', []), isNull);
    for (final name in ['v1.2', 'app:2', 'a;b']) {
      expect(
        validateProjectName(name, [], backend: RemoteMuxBackend.tmux),
        isNotNull,
      );
    }
  });
}
