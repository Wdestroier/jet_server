import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

const _head = 'POST / HTTP/1.1\r\nHost: x\r\n';
const _chunked = '${_head}Transfer-Encoding: chunked\r\n';

void main() {
  group('request bodies', () {
    late Process server;
    late int port;

    setUpAll(() async {
      final reservation = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      port = reservation.port;
      await reservation.close();
      server = await Process.start(Platform.resolvedExecutable, [
        'run',
        'test/fixtures/body_server.dart',
        '$port',
      ]);
      await server.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line == 'READY')
          .timeout(const Duration(seconds: 60));
    });

    tearDownAll(() async {
      server.kill(ProcessSignal.sigkill);
      await server.exitCode;
    });

    /// Sends the parts separately, followed by a closing GET request.
    Future<String> exchange(List<String> parts) async {
      final socket = await Socket.connect('127.0.0.1', port);
      socket.setOption(SocketOption.tcpNoDelay, true);
      final response = latin1.decodeStream(socket);
      for (final part in parts) {
        socket.write(part);
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      socket.write('GET / HTTP/1.1\r\nConnection: close\r\n\r\n');
      await socket.flush();
      try {
        return await response.timeout(const Duration(seconds: 10));
      } finally {
        socket.destroy();
      }
    }

    test('match for Content-Length and chunked framing', () async {
      final expected = await exchange([
        '${_head}Content-Length: 5\r\n\r\nhello',
      ]);
      expect(expected, contains('\r\n\r\n5:hello'));
      const request =
          '$_chunked\r\n2;a=b\r\nhe\r\n03\r\nllo\r\n0\r\nX: y\r\n\r\n';
      expect(await exchange([request]), expected);
      expect(await exchange(request.split('')), expected);
      expect(await exchange([request * 2]), contains('5:helloHTTP/1.1 200'));
    });

    test('support empty bodies and bodies up to 512 KB', () async {
      final body = 'a' * (512 * 1024);
      expect(
        await exchange([
          '$_chunked\r\n${body.length.toRadixString(16)}\r\n$body\r\n0\r\n\r\n',
        ]),
        contains('524288:$body'),
      );
      expect(
        await exchange(['${_head}Content-Length: 524288\r\n\r\n$body']),
        contains('524288:$body'),
      );
      expect(
        await exchange(['$_chunked\r\n0\r\n\r\n']),
        contains('\r\n\r\n0:'),
      );
    });

    test('reject malformed or ambiguous framing', () async {
      for (final request in [
        '$_chunked\r\nxyz\r\n',
        '$_chunked\r\n1\r\nabc\r\n',
        '$_chunked\r\nfffffffffffffffff\r\n',
        '$_chunked\r\n80001\r\n',
        '${_head}Content-Length: 524289\r\n\r\n',
        '${_head}Content-Length: 18446744073709551000\r\n\r\n',
        '${_chunked}Content-Length: 5\r\n\r\n0\r\n\r\n',
        '$_chunked$_chunked\r\n0\r\n\r\n',
        '${_head}Transfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n',
      ]) {
        expect(await exchange([request]), startsWith('HTTP/1.1 400'));
      }
    });
  }, skip: Platform.isLinux ? false : 'Requires the Linux server.');
}
