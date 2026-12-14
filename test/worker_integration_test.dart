import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test(
    'native epoll receives worker completions while health remains responsive',
    () async {
      final reservation = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reservation.port;
      await reservation.close();
      final fixture = Platform.environment['JET_WORKER_FIXTURE_EXECUTABLE'];
      final process = await Process.start(
        fixture ?? Platform.resolvedExecutable,
        fixture == null
            ? ['run', 'test/fixtures/worker_server.dart', '$port']
            : ['$port'],
      );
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

        final ticket = await get('/start');
        final failure = await get('/fail');
        expect(await get('/poll/$ticket'), 'waiting');
        expect(
          await get('/health').timeout(const Duration(seconds: 1)),
          'healthy',
        );
        Future<String> finished(String id) async {
          final watch = Stopwatch()..start();
          while (watch.elapsed < const Duration(seconds: 5)) {
            final result = await get('/poll/$id');
            if (result != 'waiting') return result;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          fail('Worker did not complete.');
        }

        expect(await finished(ticket), 'data:42');
        expect(await finished(failure), 'error');
        final crashed = await get('/crash');
        expect(await finished(crashed), 'error');
        expect(await get('/health'), 'healthy');
        expect(await get('/poll/unknown'), 'missing');
      } finally {
        client.close(force: true);
        process.kill();
        await process.exitCode;
        final error = await errors;
        expect(error, isEmpty);
      }
    },
    skip: !Platform.isLinux ? 'Native socketpair/epoll requires Linux.' : false,
  );
}
