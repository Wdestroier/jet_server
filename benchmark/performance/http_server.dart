import 'dart:typed_data';

import 'package:jet_server/jet_server.dart';

// Intentionally uses only the pre-WebSocket API, so the exact same handler can
// be compiled against both the baseline revision and the working tree.
Future<void> main(List<String> arguments) async {
  await JetServer(handler: respond, port: int.parse(arguments.single)).serve();
}

final _largeResponse = _response(Uint8List(256 * 1024));

Uint8List respond(HttpRequest request) {
  if (request.path.len == 6 && request.buffer[request.path.start + 1] == 108) {
    return _largeResponse; // /large: exercises responses larger than scratch.
  }
  // Match the existing benchmark's per-request response construction, rather
  // than benchmarking only a cached response or changing the application work.
  const body = 'hello from jet';
  final headers =
      'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nConnection: keep-alive\r\nContent-Type: text/plain\r\n\r\n';
  return Uint8List(headers.length + body.length)
    ..setAll(0, headers.codeUnits)
    ..setAll(headers.length, body.codeUnits);
}

Uint8List _response(Uint8List body) {
  final headers =
      'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\n'
      'Connection: keep-alive\r\nContent-Type: application/octet-stream\r\n\r\n';
  return Uint8List(headers.length + body.length)
    ..setAll(0, headers.codeUnits)
    ..setAll(headers.length, body);
}
