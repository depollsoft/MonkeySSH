import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';

void main() {
  String title({String? label, String? uri}) => acpImageViewerTitle(
    AcpImageContent(bytes: Uint8List(1), uri: uri, label: label),
  );

  test('prefers the label', () {
    expect(title(label: ' Screenshot ', uri: '/tmp/a.png'), 'Screenshot');
  });

  test('takes a literal remote path as written', () {
    expect(title(uri: '/tmp/photo%FF.png'), 'photo%FF.png');
    expect(title(uri: '/tmp/what?#.png'), 'what?#.png');
    expect(title(uri: '~/shots/a b.png'), 'a b.png');
    expect(title(uri: 'C:/shots/capture #1%20.png'), 'capture #1%20.png');
  });

  test('decodes a URI file name', () {
    expect(title(uri: 'file:///tmp/a%20b.png'), 'a b.png');
    expect(title(uri: 'https://example.com/img/c.png?x=1'), 'c.png');
  });

  test('falls back to Image when there is no usable name', () {
    expect(title(), 'Image');
    expect(title(uri: 'data:image/png;base64,AAAA'), 'Image');
    expect(title(uri: 'file:///tmp/photo%FF.png'), 'Image');
    expect(title(uri: 'https://example.com/'), 'Image');
  });
}
