import 'dart:convert';
import 'dart:typed_data';

Uint8List clientFrame(
  int opcode,
  List<int> payload, {
  bool fin = true,
  bool masked = true,
  int rsv = 0,
  int? lengthMarker,
}) {
  final size = payload.length;
  final marker =
      lengthMarker ?? (size < 126 ? size : (size <= 65535 ? 126 : 127));
  final extended = marker == 126 ? 2 : (marker == 127 ? 8 : 0);
  final headerSize = 2 + extended + (masked ? 4 : 0);
  final result = Uint8List(headerSize + size);
  result[0] = (fin ? 128 : 0) | rsv | opcode;
  result[1] = (masked ? 128 : 0) | marker;
  final data = ByteData.sublistView(result);
  if (marker == 126) data.setUint16(2, size);
  if (marker == 127) data.setUint64(2, size);
  const mask = [0x37, 0xfa, 0x21, 0x3d];
  if (masked) result.setRange(2 + extended, headerSize, mask);
  for (var i = 0; i < size; i++) {
    result[headerSize + i] = payload[i] ^ (masked ? mask[i & 3] : 0);
  }
  return result;
}

Uint8List serverPayload(Uint8List frame) {
  final marker = frame[1] & 127;
  return Uint8List.sublistView(
    frame,
    marker < 126 ? 2 : (marker == 126 ? 4 : 10),
  );
}

String upgradeRequest({
  String path = '/game',
  String method = 'GET',
  String version = 'HTTP/1.1',
  String key = 'dGhlIHNhbXBsZSBub25jZQ==',
  String webSocketVersion = '13',
  String connection = 'keep-alive, Upgrade',
  String extraHeaders = '',
}) =>
    '$method $path $version\r\n'
    'Host: localhost\r\n'
    'Upgrade: websocket\r\n'
    'Connection: $connection\r\n'
    'Sec-WebSocket-Key: $key\r\n'
    'Sec-WebSocket-Version: $webSocketVersion\r\n'
    '$extraHeaders\r\n';

Uint8List textFrame(String message) => clientFrame(1, utf8.encode(message));
