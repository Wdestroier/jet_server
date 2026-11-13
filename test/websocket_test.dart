import 'dart:convert';
import 'dart:typed_data';

import 'package:jet_server/jet_server.dart';
import 'package:jet_server/src/websocket.dart';
import 'package:test/test.dart';

import 'websocket_test_utils.dart';

void main() {
  group('WebSocket handshake', () {
    final options = WebSocketUpgrade(onMessage: (_, _) {});
    Uint8List handshake(String raw, [WebSocketUpgrade? selected]) =>
        webSocketHandshake(_request(raw), selected ?? options);
    Matcher status(int code) => isA<WebSocketHandshakeException>().having(
      (e) => e.statusCode,
      'statusCode',
      code,
    );

    test('matches the RFC 6455 accept example', () {
      expect(
        ascii.decode(handshake(upgradeRequest())),
        'HTTP/1.1 101 Switching Protocols\r\n'
        'Upgrade: websocket\r\n'
        'Connection: Upgrade\r\n'
        'Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n',
      );
    });

    test('accepts case-insensitive header names, tokens and whitespace', () {
      final raw = upgradeRequest(connection: 'keep-alive, uPgRaDe')
          .replaceAll('Upgrade: websocket', 'uPgRaDe:\tWebSocket \t')
          .replaceAll('Sec-WebSocket-Key:', 'sec-websocket-key:')
          .replaceAll('Connection:', 'connection:');
      final request = _request(raw);
      expect(isWebSocketUpgradeRequest(request), isTrue);
      expect(request.header('SEC-WEBSOCKET-KEY').len, 24);
      expect(ascii.decode(handshake(raw)), startsWith('HTTP/1.1 101'));
    });

    test('selects only an offered subprotocol and declines extensions', () {
      final response = ascii.decode(
        handshake(
          upgradeRequest(
            extraHeaders:
                'Sec-WebSocket-Protocol: game.v1, chat\r\n'
                'Sec-WebSocket-Extensions: permessage-deflate\r\n',
          ),
          WebSocketUpgrade(onMessage: (_, _) {}, protocol: 'game.v1'),
        ),
      );
      expect(response, contains('Sec-WebSocket-Protocol: game.v1\r\n'));
      expect(response, isNot(contains('Sec-WebSocket-Extensions')));
      expect(
        () => handshake(
          upgradeRequest(),
          WebSocketUpgrade(onMessage: (_, _) {}, protocol: 'game.v1'),
        ),
        throwsArgumentError,
      );
    });

    for (final entry in <String, String>{
      'POST': upgradeRequest(method: 'POST'),
      'HTTP/1.0': upgradeRequest(version: 'HTTP/1.0'),
      'missing upgrade token': upgradeRequest(connection: 'keep-alive'),
      'connection close': upgradeRequest(connection: 'Upgrade, close'),
      'wrong upgrade': upgradeRequest().replaceAll('websocket\r\n', 'h2c\r\n'),
      'short key': upgradeRequest(key: 'aGVsbG8='),
      'invalid base64': upgradeRequest(key: '!!!!!!!!!!!!!!!!!!!!!!!!'),
      'unpadded key': upgradeRequest(key: 'dGhlIHNhbXBsZSBub25jZQ'),
      'missing host': upgradeRequest().replaceAll('Host: localhost\r\n', ''),
      'duplicate key': upgradeRequest(
        extraHeaders: 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n',
      ),
      'request body': upgradeRequest(extraHeaders: 'Content-Length: 1\r\n'),
      'transfer encoding': upgradeRequest(
        extraHeaders: 'Transfer-Encoding: chunked\r\n',
      ),
      'invalid protocol': upgradeRequest(
        extraHeaders: 'Sec-WebSocket-Protocol: not a token\r\n',
      ),
      'duplicate protocol': upgradeRequest(
        extraHeaders: 'Sec-WebSocket-Protocol: game, game\r\n',
      ),
      'invalid header name': upgradeRequest(
        extraHeaders: 'Bad Name: value\r\n',
      ),
    }.entries) {
      test('rejects ${entry.key}', () {
        expect(() => handshake(entry.value), throwsA(status(400)));
      });
    }

    test('reports unsupported WebSocket version as 426', () {
      expect(
        () => handshake(upgradeRequest(webSocketVersion: '12')),
        throwsA(status(426)),
      );
    });

    test('HTTP without upgrade headers is not intercepted', () {
      expect(
        isWebSocketUpgradeRequest(
          _request('GET / HTTP/1.1\r\nHost: x\r\n\r\n'),
        ),
        isFalse,
      );
    });
  });

  group('WebSocket protocol', () {
    test(
      'decodes text, binary and empty messages in a single transport chunk',
      () {
        final h = _Harness();
        h.receive([
          ...textFrame('hello 🎮'),
          ...clientFrame(2, [0, 255, 1]),
          ...textFrame(''),
          ...clientFrame(2, []),
        ]);
        expect(h.messages, [
          'hello 🎮',
          [0, 255, 1],
          '',
          <int>[],
        ]);
      },
    );

    for (final size in [0, 1, 125, 126, 65535, 65536]) {
      test('receives and sends binary payload length $size', () {
        final h = _Harness();
        final payload = List<int>.generate(size, (i) => i & 255);
        h.receive(clientFrame(2, payload));
        expect(h.messages.single, payload);
        expect(h.socket.sendBinary(payload), isTrue);
        expect(h.frames.single[0], 0x82);
        expect(h.frames.single[1] & 0x80, 0);
        expect(serverPayload(h.frames.single), payload);
        expect(h.socket.send(WebSocketMessage.binary(payload)), isTrue);
        expect(serverPayload(h.frames.last), payload);
      });
    }

    test('handles every header/mask/payload arriving one byte at a time', () {
      final h = _Harness();
      final bytes = clientFrame(2, List<int>.generate(256, (i) => i));
      for (final byte in bytes) {
        h.receive([byte]);
      }
      expect(h.messages.single, List<int>.generate(256, (i) => i));
    });

    test('reassembles UTF-8 fragments with an interleaved ping', () {
      final h = _Harness();
      final text = utf8.encode('🎮 start');
      h.receive(clientFrame(1, text.sublist(0, 2), fin: false));
      h.receive(clientFrame(9, [1, 2, 3]));
      h.receive(clientFrame(0, text.sublist(2, 4), fin: false));
      h.receive(clientFrame(0, text.sublist(4)));
      expect(h.messages, ['🎮 start']);
      expect(h.frames.single[0], 0x8a);
      expect(serverPayload(h.frames.single), [1, 2, 3]);
    });

    test('reassembles binary fragments, then starts a new message', () {
      final h = _Harness();
      h.receive([
        ...clientFrame(2, [1], fin: false),
        ...clientFrame(0, [2, 3]),
        ...clientFrame(2, [4]),
      ]);
      expect(h.messages, [
        [1, 2, 3],
        [4],
      ]);
    });

    test('does not retain mutable receive buffers', () {
      final h = _Harness();
      final frame = clientFrame(2, [42]);
      h.socket.addBytes(frame);
      frame.fillRange(0, frame.length, 0);
      expect(h.messages.single, [42]);
    });

    test('fast and fragmented paths agree at every small frame split', () {
      for (final length in [0, 1, 2, 3, 4, 5, 63, 64, 124, 125, 126]) {
        final payload = List<int>.generate(length, (i) => (i * 37) & 255);
        final frame = clientFrame(2, payload);
        for (var split = 0; split <= frame.length; split++) {
          final h = _Harness();
          h.receive(frame.sublist(0, split));
          h.receive(frame.sublist(split));
          h.receive(clientFrame(2, [255, 0, 1]));
          expect(h.messages, [
            payload,
            [255, 0, 1],
          ], reason: '$length / $split');
          expect(h.finished, isFalse);
        }
      }
    });

    test('fast messages remain owned and ignore data after a peer close', () {
      final h = _Harness();
      final first = clientFrame(2, [1, 2, 3, 4, 5]);
      h.socket.addBytes(first);
      first.fillRange(0, first.length, 0);
      h.receive([
        ...clientFrame(2, [6, 7]),
        ...clientFrame(8, [3, 232]),
        ...clientFrame(2, [8]),
      ]);
      expect(h.messages, [
        [1, 2, 3, 4, 5],
        [6, 7],
      ]);
    });

    test('extended frames agree across header and payload boundaries', () {
      for (final length in [126, 127, 1024, 65535, 65536]) {
        final payload = List<int>.generate(length, (i) => (i * 37) & 255);
        final frame = clientFrame(2, payload);
        for (final split in [1, 2, 3, 5, 7, 8, 10, 13, 14, frame.length - 1]) {
          final h = _Harness();
          h.socket.addBytes(frame, 0, split);
          h.socket.addBytes(frame, split);
          h.receive(textFrame('next'));
          expect(h.messages, [payload, 'next'], reason: '$length / $split');
        }
      }
    });

    test(
      'prepared broadcasts copy input and encode once for multiple peers',
      () {
        final bytes = Uint8List.fromList([1, 2, 3]);
        final binary = WebSocketMessage.binary(bytes);
        final text = WebSocketMessage.text('game 🎮');
        bytes.fillRange(0, bytes.length, 255);
        final a = _Harness();
        final b = _Harness();
        expect(a.socket.send(binary), isTrue);
        expect(b.socket.send(binary), isTrue);
        expect(identical(a.frames.single, b.frames.single), isTrue);
        expect(serverPayload(a.frames.single), [1, 2, 3]);
        expect(a.socket.send(text), isTrue);
        expect(utf8.decode(serverPayload(a.frames.last)), 'game 🎮');
        a.socket.finish();
        expect(a.socket.send(binary), isFalse);
      },
    );

    test('prepared broadcasts obey the same backpressure limit', () {
      final h = _Harness(maxBufferedBytes: 127)..queued = 126;
      expect(h.socket.send(WebSocketMessage.binary([1])), isFalse);
      expect(h.finished, isTrue);
      expect(h.frames, isEmpty);
    });

    test('consumes only the specified region of a reusable receive buffer', () {
      final h = _Harness();
      final frame = textFrame('move');
      final buffer = Uint8List.fromList([255, 255, ...frame, 255, 255]);
      h.socket.addBytes(buffer, 2, buffer.length - 2);
      buffer.fillRange(0, buffer.length, 0);
      expect(h.messages, ['move']);
      expect(h.finished, isFalse);
    });

    test('pong is ignored and ping is answered even with an empty payload', () {
      final h = _Harness();
      h.receive([
        ...clientFrame(10, [1]),
        ...clientFrame(9, []),
      ]);
      expect(h.messages, isEmpty);
      expect(h.frames.single, [0x8a, 0]);
    });

    for (final entry in <String, List<int>>{
      'unmasked frame': clientFrame(1, [1], masked: false),
      'reserved bit': clientFrame(1, [1], rsv: 0x40),
      'reserved opcode': clientFrame(3, []),
      'fragmented control': clientFrame(9, [], fin: false),
      'oversized control': clientFrame(9, List.filled(126, 0)),
      'unexpected continuation': clientFrame(0, []),
      'overlapping message': [
        ...clientFrame(1, [], fin: false),
        ...textFrame('x'),
      ],
      'nonminimal 16-bit length': clientFrame(2, [1], lengthMarker: 126),
      'nonminimal 64-bit length': clientFrame(2, [1], lengthMarker: 127),
      '64-bit length high bit': [
        0x82,
        0xff,
        0x80,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        1,
        2,
        3,
        4,
      ],
      'one-byte close': clientFrame(8, [0]),
      'invalid close code': clientFrame(8, [3, 237]), // 1005 is wire-reserved.
      'reserved close code': clientFrame(8, [7, 208]), // 2000
    }.entries) {
      test('rejects ${entry.key} with 1002', () {
        final h = _Harness();
        h.receive(entry.value);
        expect(h.sentCloseCode, 1002);
        expect(h.finished, isTrue);
        expect(h.messages, isEmpty);
      });
    }

    test('invalid text and close reason use 1007', () {
      for (final frame in [
        clientFrame(1, [0xff]),
        clientFrame(8, [3, 232, 0xff]),
      ]) {
        final h = _Harness();
        h.receive(frame);
        expect(h.sentCloseCode, 1007);
      }
    });

    test('checks complete and fragmented messages against the size limit', () {
      final h = _Harness(maxMessageSize: 3);
      h.receive(clientFrame(2, [1, 2], fin: false));
      h.receive(clientFrame(0, [3, 4]));
      expect(h.sentCloseCode, 1009);
      final single = _Harness(maxMessageSize: 3);
      single.receive(clientFrame(2, [1, 2, 3, 4]));
      expect(single.sentCloseCode, 1009);
      final huge = _Harness();
      huge.receive([0x82, 0xff, 0, 0, 0, 1, 0, 0, 0, 0, 1, 2, 3, 4]);
      expect(huge.sentCloseCode, 1009);
    });

    test('echoes a peer close and notifies cleanup exactly once', () {
      final h = _Harness();
      h.receive(clientFrame(8, [3, 232, ...utf8.encode('done')]));
      expect(h.frames.single[0], 0x88);
      expect(h.sentCloseCode, 1000);
      expect(h.closed, [(1000, 'done')]);
      h.socket.finish();
      expect(h.closed, hasLength(1));
      expect(h.socket.isOpen, isFalse);
      expect(h.socket.sendText('too late'), isFalse);
    });

    test(
      'accepts an empty peer close without sending reserved status 1005',
      () {
        final h = _Harness();
        h.receive(clientFrame(8, []));
        expect(h.frames.single, [0x88, 0]);
        expect(h.closed, [(1005, '')]);
      },
    );

    test('local close waits for a peer response and sets a deadline', () {
      final h = _Harness();
      h.socket.close(1000, 'bye');
      expect(h.finished, isFalse);
      expect(h.socket.isOpen, isFalse);
      expect(
        h.socket.closeDeadline,
        greaterThan(WebSocketSession.monotonicMilliseconds),
      );
      h.receive(clientFrame(8, [3, 232]));
      expect(h.frames, hasLength(1));
      expect(h.closed, [(1000, '')]);
    });

    test('answers ping while waiting for a close acknowledgement', () {
      final h = _Harness();
      h.socket.close();
      h.receive(clientFrame(9, [42]));
      expect(h.frames, hasLength(2));
      expect(h.frames.last, [0x8a, 1, 42]);
      expect(h.finished, isFalse);
    });

    test('EOF is reported as abnormal close', () {
      final h = _Harness();
      h.socket.finish();
      expect(h.closed, [(1006, '')]);
      expect(h.socket.bufferedAmount, 0);
    });

    test('application callback failures use 1011', () {
      final h = _Harness(onMessage: (_, _) => throw StateError('oops'));
      h.receive(textFrame('start'));
      expect(h.sentCloseCode, 1011);
      final open = _Harness(onOpen: (_) => throw StateError('oops'));
      open.socket.open();
      expect(open.sentCloseCode, 1011);
    });

    test('cleanup callback failures are contained', () {
      final h = _Harness(onClose: (_, _, _) => throw StateError('oops'));
      expect(h.socket.finish, returnsNormally);
    });

    test('bounded queue overflow disconnects a slow reader', () {
      final h = _Harness(maxBufferedBytes: 127);
      h.queued = 126;
      expect(h.socket.sendText('x'), isFalse);
      expect(h.finished, isTrue);
      expect(h.frames, isEmpty);
      expect(h.closed, [(1006, '')]);
    });

    test('a large frame is allowed when the transport sends immediately', () {
      final h = _Harness(maxBufferedBytes: 127);
      expect(h.socket.sendBinary(List.filled(1024, 1)), isTrue);
      expect(h.finished, isFalse);
    });

    test(
      'validates outbound messages, control payloads, and close arguments',
      () {
        final h = _Harness();
        expect(h.socket.send('hello'), isTrue);
        expect(utf8.decode(serverPayload(h.frames.last)), 'hello');
        expect(h.socket.send([1, 2]), isTrue);
        expect(h.socket.ping([3]), isTrue);
        expect(h.frames.last[0], 0x89);
        expect(() => h.socket.send(42), throwsArgumentError);
        expect(() => h.socket.ping(List.filled(126, 0)), throwsArgumentError);
        expect(() => h.socket.close(1006), throwsArgumentError);
        expect(
          () => h.socket.close(1000, List.filled(62, 'é').join()),
          throwsArgumentError,
        );
      },
    );

    test('validates configuration, including subprotocol header injection', () {
      expect(
        () => WebSocketUpgrade(onMessage: (_, _) {}, maxMessageSize: 0),
        throwsArgumentError,
      );
      expect(
        () => WebSocketUpgrade(onMessage: (_, _) {}, maxBufferedBytes: 1),
        throwsArgumentError,
      );
      expect(
        () =>
            WebSocketUpgrade(onMessage: (_, _) {}, closeTimeout: Duration.zero),
        throwsArgumentError,
      );
      expect(
        () => WebSocketUpgrade(
          onMessage: (_, _) {},
          protocol: 'x\r\nInjected: yes',
        ),
        throwsArgumentError,
      );
    });
  });
}

HttpRequest _request(String raw) {
  final buffer = Uint8List.fromList(ascii.encode(raw));
  final end = findHeadersEnd(buffer, 0, buffer.length);
  final parsed = parseOne(buffer, 0, end);
  return HttpRequest(
    buffer: buffer,
    length: buffer.length,
    method: parsed.method,
    path: parsed.path,
    version: parsed.version,
    keepAlive: parsed.keepAlive,
  );
}

final class _Harness implements WebSocketTransport {
  final messages = <Object>[];
  final frames = <Uint8List>[];
  final closed = <(int, String)>[];
  late final WebSocketSession socket;
  int queued = 0;
  bool finished = false;

  _Harness({
    int maxMessageSize = 1024 * 1024,
    int maxBufferedBytes = 1024 * 1024,
    void Function(JetWebSocket, Object)? onMessage,
    void Function(JetWebSocket)? onOpen,
    void Function(JetWebSocket, int, String)? onClose,
  }) {
    socket = WebSocketSession(
      options: WebSocketUpgrade(
        maxMessageSize: maxMessageSize,
        maxBufferedBytes: maxBufferedBytes,
        onMessage: onMessage ?? (_, message) => messages.add(message),
        onOpen: onOpen,
        onClose: (socket, code, reason) {
          closed.add((code, reason));
          onClose?.call(socket, code, reason);
        },
      ),
      transport: this,
    );
  }

  @override
  bool sendFrame(int id, int opcode, List<int> payload) =>
      sendPrepared(id, encodeWebSocketFrame(opcode, payload));

  @override
  bool sendPrepared(int id, Uint8List frame) {
    frames.add(frame);
    return true;
  }

  @override
  int bufferedAmount(int id) => queued;

  @override
  void close(int id) => finish();

  @override
  void abort(int id) => finish();

  @override
  void closing(WebSocketSession session) {}

  void finish() {
    finished = true;
    socket.finish();
  }

  void receive(List<int> bytes) => socket.addBytes(Uint8List.fromList(bytes));
  int get sentCloseCode {
    final payload = serverPayload(frames.lastWhere((f) => f[0] == 0x88));
    return (payload[0] << 8) | payload[1];
  }
}
