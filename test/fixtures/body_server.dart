import 'dart:typed_data';

import 'package:jet_server/jet_server.dart';

/// Echoes the request body, prefixed with its Content-Length header.
Future<void> main(List<String> arguments) => JetServer(
  port: int.parse(arguments.single),
  onListening: () => print('READY'),
  handler: (request) {
    final bodyStart = findHeadersEnd(request.buffer, 0, request.length);
    final length = request.header('content-length');
    final body = [
      ...request.buffer.sublist(length.start, length.start + length.len),
      58,
      ...request.buffer.sublist(bodyStart, request.length),
    ];
    return Uint8List.fromList([
      ...'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\n\r\n'.codeUnits,
      ...body,
    ]);
  },
).serve();
