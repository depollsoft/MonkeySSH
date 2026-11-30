import 'dart:typed_data';

int _pngCrc(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return crc ^ 0xFFFFFFFF;
}

List<int> _be32(int v) => [
  (v >> 24) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 8) & 0xFF,
  v & 0xFF,
];

List<int> _pngChunk(String type, List<int> data) {
  final body = [...type.codeUnits, ...data];
  return [..._be32(data.length), ...body, ..._be32(_pngCrc(body))];
}

/// A structurally valid PNG whose header declares [width]x[height].
///
/// The pixel data is minimal, so only the declared dimensions are meaningful:
/// enough for code that reads the size from the header before decoding.
Uint8List buildTestPng(int width, int height) => Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  ..._pngChunk('IHDR', [..._be32(width), ..._be32(height), 8, 6, 0, 0, 0]),
  ..._pngChunk('IDAT', [0x78, 0x9C, 0x63, 0x00, 0x00, 0x00, 0x02, 0x00, 0x01]),
  ..._pngChunk('IEND', const []),
]);
