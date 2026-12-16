import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jet_server/jet_server.dart';

Future<JetWorkerHandler> initialize(Object? _) async =>
    (Uint8List request) async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return Uint8List.fromList(request);
    };

Future<void> main(List<String> arguments) async {
  final workers = await JetWorkerPool.start(initialize: initialize);
  try {
    await JetServer(
      port: int.parse(arguments.single),
      eventSources: workers.eventSources,
      onListening: () => stdout.writeln('READY'),
      handler: (request) {
        final path = _text(request, request.path);
        final String body;
        if (path == '/start') {
          body = workers.submit(Uint8List.fromList([42]));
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
            'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\n'
            'Connection: keep-alive\r\n\r\n$body',
          ),
        );
      },
      webSocketHandler: (request) => WebSocketUpgrade(
        protocol: 'dev.v1',
        onMessage: (socket, message) => socket.send(message),
      ),
    ).serve();
  } finally {
    await workers.close();
  }
}

String _text(HttpRequest request, Slice slice) =>
    String.fromCharCodes(request.buffer, slice.start, slice.start + slice.len);
