import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('Dart IO fallback serves HTTP, worker jobs, and WebSockets', () async {
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final port = reservation.port;
    await reservation.close();
    final process = await Process.start(Platform.resolvedExecutable, [
      'run',
      'test/fixtures/io_server.dart',
      '$port',
    ]);
    final errors = process.stderr.transform(utf8.decoder).join();
    final client = HttpClient();
    try {
      await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line == 'READY')
          .timeout(const Duration(seconds: 20));

      Future<String> get(String path) async {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port$path'),
        );
        final response = await request.close();
        expect(response.statusCode, 200);
        return utf8.decodeStream(response);
      }

      expect(await get('/health'), 'healthy');
      final ticket = await get('/start');
      expect(ticket, matches(r'^[A-Za-z0-9_-]{43}$'));
      var result = 'waiting';
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (result == 'waiting' && DateTime.now().isBefore(deadline)) {
        result = await get('/poll/$ticket');
        if (result == 'waiting') {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      expect(result, 'data:42');

      final socket = await WebSocket.connect(
        'ws://127.0.0.1:$port/echo',
        protocols: ['dev.v1'],
      );
      expect(socket.protocol, 'dev.v1');
      final messages = StreamIterator<Object?>(socket);
      addTearDown(() async {
        await socket.close();
        await messages.cancel();
      });
      socket.add('hello');
      expect(await messages.moveNext(), isTrue);
      expect(messages.current, 'hello');
    } finally {
      client.close(force: true);
      process.kill();
      await process.exitCode;
      expect(await errors, isEmpty);
    }
  }, skip: Platform.isLinux ? 'The Linux server is tested separately.' : false);
}
