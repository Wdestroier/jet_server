import 'dart:convert';
import 'dart:isolate' show Isolate;
import 'dart:typed_data';

import 'package:jet_server/jet_server.dart';

Future<JetWorkerHandler> initialize(Object? _) async =>
    (Uint8List request) async {
      if (request.first == 254) Isolate.exit();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      if (request.first == 255) throw StateError('private failure');
      return request;
    };

Future<void> main(List<String> arguments) async {
  final workers = await JetWorkerPool.start(initialize: initialize, workers: 2);
  await JetServer(
    port: int.parse(arguments.single),
    eventSources: workers.eventSources,
    onListening: () => print('READY'),
    handler: (request) {
      final path = ascii.decode(
        request.buffer.sublist(
          request.path.start,
          request.path.start + request.path.len,
        ),
      );
      final String body;
      if (path == '/start' || path == '/fail' || path == '/crash') {
        body = workers.submit(
          Uint8List.fromList([
            switch (path) {
              '/fail' => 255,
              '/crash' => 254,
              _ => 42,
            },
          ]),
        );
      } else if (path.startsWith('/poll/')) {
        final result = workers.poll(path.substring(6));
        body = result == null
            ? 'missing'
            : switch (result.state) {
                .waiting => 'waiting',
                .error => 'error',
                .data => 'data:${result.data!.single}',
              };
      } else {
        body = 'healthy';
      }
      return Uint8List.fromList(
        ascii.encode(
          'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\n\r\n$body',
        ),
      );
    },
  ).serve();
}
