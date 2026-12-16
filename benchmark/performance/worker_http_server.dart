import 'dart:convert' show ascii;
import 'dart:typed_data' show Uint8List;

import 'package:jet_server/jet_server.dart';

import 'http_server.dart' show respond;

Future<JetWorkerHandler> initialize(Object? configuration) async =>
    (Uint8List bytes) async {
      await Future<void>.delayed(Duration(milliseconds: configuration as int));
      return bytes;
    };

// Compare GET / against http_server.dart with identical native response work.
// /start and /poll/<ticket> exercise complete operations separately from req/s.
Future<void> main(List<String> arguments) async {
  final pool = await JetWorkerPool.start(
    initialize: initialize,
    configuration: 100,
    workers: arguments.length > 1 ? int.parse(arguments[1]) : 1,
  );
  await JetServer(
    port: int.parse(arguments.first),
    eventSources: pool.eventSources,
    handler: arguments.contains('--transport-only')
        ? respond
        : (request) {
            if (request.path.len == 1) return respond(request);
            final path = ascii.decode(
              request.buffer.sublist(
                request.path.start,
                request.path.start + request.path.len,
              ),
            );
            String body;
            if (path == '/start') {
              try {
                body = pool.submit(Uint8List.fromList([42]));
              } on Object {
                body = 'busy';
              }
            } else if (path.startsWith('/poll/')) {
              final result = pool.poll(path.substring(6));
              body = result == null ? 'missing' : result.state.name;
            } else {
              return respond(request);
            }
            return Uint8List.fromList(
              ascii.encode(
                'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\n\r\n$body',
              ),
            );
          },
  ).serve();
}
