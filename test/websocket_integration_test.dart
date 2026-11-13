import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'websocket_test_utils.dart';

void main() {
  group('HTTP + WebSocket epoll integration', () {
    late Process server;
    late int port;

    setUpAll(() async {
      (server, port) = await _startServer(
        'test/fixtures/websocket_server.dart',
      );
    });

    tearDownAll(() async {
      server.kill(ProcessSignal.sigkill);
      await server.exitCode;
    });

    Future<String> httpGet(String path) async {
      final client = HttpClient();
      try {
        final request = await client.get('127.0.0.1', port, path);
        return await (await request.close()).transform(utf8.decoder).join();
      } finally {
        client.close(force: true);
      }
    }

    Future<_RawPeer> raw({
      String path = '/game',
      String? request,
      List<int> initialFrames = const [],
    }) async {
      final socket = await Socket.connect('127.0.0.1', port);
      final peer = _RawPeer(socket);
      addTearDown(peer.destroy);
      socket.add([
        ...ascii.encode(request ?? upgradeRequest(path: path)),
        ...initialFrames,
      ]);
      await socket.flush();
      return peer;
    }

    test(
      'serves HTTP and standard Dart WebSocket clients on the same port',
      () async {
        expect(await httpGet('/health'), 'http ok');
        final socket = await WebSocket.connect(
          'ws://127.0.0.1:$port/game',
          protocols: ['game.v1'],
        );
        final messages = StreamIterator<Object?>(socket);
        addTearDown(() async {
          await socket.close();
          await messages.cancel();
        });
        expect(socket.protocol, 'game.v1');
        socket.add('move:🎮');
        expect(await messages.moveNext(), isTrue);
        expect(messages.current, 'move:🎮');
        socket.add([0, 1, 255]);
        expect(await messages.moveNext(), isTrue);
        expect(messages.current, [0, 1, 255]);
        expect(await httpGet('/health'), 'http ok');
      },
    );

    test(
      'broadcasts between game peers and cleans up disconnected peers',
      () async {
        final first = await WebSocket.connect('ws://127.0.0.1:$port/room');
        final second = await WebSocket.connect('ws://127.0.0.1:$port/room');
        final a = StreamIterator<Object?>(first);
        final b = StreamIterator<Object?>(second);
        addTearDown(() async {
          await first.close();
          await second.close();
          await a.cancel();
          await b.cancel();
        });
        first.add('player moved');
        expect(await a.moveNext(), isTrue);
        expect(await b.moveNext(), isTrue);
        expect(a.current, 'player moved');
        expect(b.current, 'player moved');
        await second.close(1000, 'left');
        first.add('still playing');
        expect(await a.moveNext(), isTrue);
        expect(a.current, 'still playing');
      },
    );

    test(
      'handles upgrade and first frame coalesced in one TCP write',
      () async {
        final peer = await raw(
          path: '/welcome',
          initialFrames: textFrame('first move'),
        );
        expect(await peer.headers(), startsWith('HTTP/1.1 101'));
        expect(utf8.decode((await peer.frame()).payload), 'ready');
        expect(utf8.decode((await peer.frame()).payload), 'first move');
      },
    );

    test('preserves pipelined HTTP response, handshake, and first frame order', () async {
      final peer = await raw(
        request:
            'GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n${upgradeRequest()}',
        initialFrames: textFrame('after HTTP'),
      );
      expect(await peer.headers(), startsWith('HTTP/1.1 200'));
      expect(ascii.decode(await peer.read(7)), 'http ok');
      expect(await peer.headers(), startsWith('HTTP/1.1 101'));
      expect(utf8.decode((await peer.frame()).payload), 'after HTTP');
    });

    test(
      'accepts fragmented handshake and fragmented messages with ping',
      () async {
        final socket = await Socket.connect('127.0.0.1', port);
        final peer = _RawPeer(socket);
        addTearDown(peer.destroy);
        final request = ascii.encode(upgradeRequest());
        socket.add(request.sublist(0, 20));
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        socket.add(request.sublist(20));
        expect(await peer.headers(), startsWith('HTTP/1.1 101'));
        socket.add([
          ...clientFrame(1, utf8.encode('game '), fin: false),
          ...clientFrame(9, [42]),
          ...clientFrame(0, utf8.encode('started')),
        ]);
        final pong = await peer.frame();
        expect(pong.opcode, 10);
        expect(pong.payload, [42]);
        expect(utf8.decode((await peer.frame()).payload), 'game started');
      },
    );

    test('can reject an upgrade using the existing HTTP handler', () async {
      final peer = await raw(path: '/denied');
      expect(await peer.headers(), startsWith('HTTP/1.1 403'));
    });

    test('invalid key is 400 and unsupported version is 426', () async {
      final invalid = await raw(request: upgradeRequest(key: 'bad'));
      expect(await invalid.headers(), startsWith('HTTP/1.1 400'));
      final old = await raw(request: upgradeRequest(webSocketVersion: '12'));
      final headers = await old.headers();
      expect(headers, startsWith('HTTP/1.1 426'));
      expect(headers, contains('Sec-WebSocket-Version: 13'));
    });

    test(
      'protocol errors and message limits close only the offending connection',
      () async {
        final invalid = await raw();
        await invalid.headers();
        invalid.socket.add(clientFrame(1, [1], masked: false));
        expect((await invalid.frame()).closeCode, 1002);
        await invalid.expectEof();
        final small = await raw(path: '/small');
        await small.headers();
        small.socket.add(textFrame('123456789'));
        expect((await small.frame()).closeCode, 1009);
        expect(await httpGet('/health'), 'http ok');
      },
    );

    test(
      'callback exceptions send 1011 without taking down the server',
      () async {
        final peer = await raw(path: '/throw');
        await peer.headers();
        peer.socket.add(textFrame('trigger'));
        expect((await peer.frame()).closeCode, 1011);
        expect(await httpGet('/health'), 'http ok');
      },
    );

    test('peer-initiated close echoes status and reason before EOF', () async {
      final peer = await raw();
      await peer.headers();
      peer.socket.add(clientFrame(8, [3, 232, ...utf8.encode('bye')]));
      final close = await peer.frame();
      expect(close.closeCode, 1000);
      expect(utf8.decode(close.payload.sublist(2)), 'bye');
      await peer.expectEof();
    });

    test(
      'server-initiated close times out a peer that never acknowledges',
      () async {
        final peer = await raw(path: '/timeout');
        await peer.headers();
        peer.socket.add(textFrame('close'));
        final close = await peer.frame();
        expect(close.closeCode, 1000);
        expect(utf8.decode(close.payload.sublist(2)), 'game over');
        await peer.expectEof();
      },
    );

    test('queued frames remain ordered through partial writes and close', () async {
      final peer = await raw(path: '/burst');
      await peer.headers();
      peer.socket.add([
        ...textFrame('burst'),
        ...clientFrame(8, [3, 232]),
      ]);
      await peer.socket.flush();
      // More than a socket send buffer, deliberately leaving the reader paused.
      await Future<void>.delayed(const Duration(milliseconds: 30));
      for (var i = 0; i < 64; i++) {
        final frame = await peer.frame();
        expect(frame.opcode, 2);
        expect(frame.payload, hasLength(128 * 1024));
        expect(frame.payload.first, i);
        expect(frame.payload.last, 0);
      }
      expect(utf8.decode((await peer.frame()).payload), 'done');
      expect((await peer.frame()).closeCode, 1000);
      await peer.expectEof();
    }, timeout: const Timeout(Duration(seconds: 15)));

    test('custom list getters cannot corrupt shared frame scratch', () async {
      final peer = await raw(path: '/reentrant-list');
      await peer.headers();
      peer.socket.add(textFrame('trigger'));
      expect((await peer.frame()).payload, List.filled(125, 9));
      expect((await peer.frame()).payload, [1, 2, 3]);
    });

    test(
      'a reentrant list getter cannot send data after a close frame',
      () async {
        final peer = await raw(path: '/reentrant-close');
        await peer.headers();
        peer.socket.add(textFrame('trigger'));
        expect((await peer.frame()).closeCode, 1000);
        peer.socket.add(clientFrame(8, [3, 232]));
        await peer.expectEof();
      },
    );

    test('slow reader overflow is bounded and does not stall HTTP', () async {
      final peer = await raw(path: '/slow');
      await peer.headers();
      peer.socket.add(textFrame('flood'));
      await peer.socket.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final stats = jsonDecode(await httpGet('/stats')) as Map<String, dynamic>;
      expect(stats['overflows'], greaterThan(0));
      expect(await httpGet('/health'), 'http ok');
    });

    test(
      'shared small-frame scratch is not retained by blocked writes',
      () async {
        final peer = await raw(path: '/small-burst');
        await peer.headers();
        peer.socket.add([
          ...textFrame('burst'),
          ...clientFrame(8, [3, 232]),
        ]);
        await peer.socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(await httpGet('/health'), 'http ok');
        for (var i = 0; i < 32768; i++) {
          final frame = await peer.frame();
          expect(frame.opcode, 2);
          expect(frame.payload, hasLength(125));
          expect(frame.payload.first, i & 255);
          expect(frame.payload.last, 255 - (i & 255));
        }
        expect(utf8.decode((await peer.frame()).payload), 'done');
        expect((await peer.frame()).closeCode, 1000);
        await peer.expectEof();
      },
      timeout: const Timeout(Duration(seconds: 15)),
    );

    test(
      'HTTP partial writes retain borrowed responses and close after draining',
      () async {
        final peer = await raw(
          request: 'GET /large HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n',
        );
        expect(await peer.headers(), startsWith('HTTP/1.1 200'));
        // The response is larger than the socket buffer, so the remainder must
        // survive another request mutating the application's shared response.
        expect(await httpGet('/mutate'), 'http ok');
        final body = await peer.read(8 * 1024 * 1024);
        expect(body.every((byte) => byte == 97), isTrue);
        await peer.expectEof();
      },
    );
    test('callback-driven eviction does not recycle descriptors within an epoll batch', () async {
      for (var round = 0; round < 3; round++) {
        final peers = <_RawPeer>[];
        for (var i = 0; i < 8; i++) {
          final peer = await raw(path: '/evict');
          // These slow readers are deliberately aborted by the server; their
          // write-side done future is allowed to complete with TCP reset.
          peer.socket.done.ignore();
          await peer.headers();
          peers.add(peer);
        }
        final kicker = await raw(path: '/evict');
        await kicker.headers();
        for (final peer in peers) {
          peer.socket.add(textFrame('queued'));
        }
        kicker.socket.add(textFrame('kick'));
        final freshConnections = Future.wait(
          List.generate(32, (_) => httpGet('/health')),
        );
        expect(utf8.decode((await kicker.frame()).payload), 'kicked');
        expect(await freshConnections, everyElement('http ok'));
        for (final peer in peers) {
          await peer.destroy();
        }
        await kicker.destroy();
      }
      expect(await httpGet('/health'), 'http ok');
    });
  }, skip: !Platform.isLinux ? 'epoll transport requires Linux/WSL' : false);

  test(
    'game example authenticates HTTP sessions and broadcasts WebSocket moves',
    () async {
      final (server, port) = await _startServer('example/game_server.dart');
      addTearDown(() async {
        server.kill(ProcessSignal.sigkill);
        await server.exitCode;
      });
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final denied = await (await client.get(
        '127.0.0.1',
        port,
        '/game',
      )).close();
      expect(denied.statusCode, 401);
      await denied.drain<void>();

      Future<WebSocket> join() async {
        final response = await (await client.post(
          '127.0.0.1',
          port,
          '/session',
        )).close();
        expect(response.statusCode, 201);
        final session = jsonDecode(
          await response.transform(utf8.decoder).join(),
        ) as Map<String, dynamic>;
        expect(session['webSocketPath'], '/game');
        final cookie = response.cookies.single;
        expect(cookie.httpOnly, isTrue);
        return WebSocket.connect(
          'ws://127.0.0.1:$port/game',
          headers: {'Cookie': '${cookie.name}=${cookie.value}'},
        );
      }

      final first = await join();
      final second = await join();
      final a = StreamIterator<Object?>(first);
      final b = StreamIterator<Object?>(second);
      addTearDown(() async {
        await first.close();
        await second.close();
        await a.cancel();
        await b.cancel();
      });
      expect(await a.moveNext(), isTrue);
      expect(await b.moveNext(), isTrue);
      final joined = jsonDecode(a.current as String) as Map<String, dynamic>;
      expect(joined['type'], 'joined');
      first.add(jsonEncode({'type': 'move', 'x': 10, 'y': 20}));
      expect(await a.moveNext(), isTrue);
      expect(await b.moveNext(), isTrue);
      final update = jsonDecode(b.current as String) as Map<String, dynamic>;
      expect(update, {
        'type': 'moved',
        'playerId': joined['playerId'],
        'x': 10,
        'y': 20,
      });
      first.add(jsonEncode({'type': 'move', 'x': 1001, 'y': 20}));
      expect(await a.moveNext(), isFalse);
      expect(first.closeCode, 1008);
    },
    skip: !Platform.isLinux ? 'epoll transport requires Linux/WSL' : false,
  );
}

Future<(Process, int)> _startServer(String script) async {
  final reservation = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = reservation.port;
  await reservation.close();
  final server = await Process.start(Platform.resolvedExecutable, [
    script,
    '$port',
  ]);
  final errors = StringBuffer();
  server.stdout.drain<void>();
  server.stderr.transform(utf8.decoder).listen(errors.write);
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (true) {
    try {
      final socket = await Socket.connect('127.0.0.1', port);
      socket.destroy();
      return (server, port);
    } on SocketException {
      if (DateTime.now().isAfter(deadline)) {
        server.kill(ProcessSignal.sigkill);
        await server.exitCode;
        throw StateError('Server failed to start: $errors');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}

final class _RawPeer {
  final Socket socket;
  late final StreamIterator<Uint8List> _chunks = StreamIterator(socket);
  Uint8List _chunk = Uint8List(0);
  int _offset = 0;

  _RawPeer(this.socket);

  Future<Uint8List> read(int count) async {
    final result = Uint8List(count);
    var pos = 0;
    while (pos < count) {
      if (_offset == _chunk.length) {
        if (!await _chunks.moveNext().timeout(const Duration(seconds: 5))) {
          throw StateError('Unexpected EOF ($pos of $count bytes)');
        }
        _chunk = _chunks.current;
        _offset = 0;
      }
      final available = _chunk.length - _offset;
      final take = count - pos < available ? count - pos : available;
      result.setRange(pos, pos + take, _chunk, _offset);
      _offset += take;
      pos += take;
    }
    return result;
  }

  Future<String> headers() async {
    final bytes = <int>[];
    while (true) {
      bytes.add((await read(1)).single);
      final n = bytes.length;
      if (n >= 4 &&
          bytes[n - 4] == 13 &&
          bytes[n - 3] == 10 &&
          bytes[n - 2] == 13 &&
          bytes[n - 1] == 10) {
        return ascii.decode(bytes);
      }
    }
  }

  Future<_Frame> frame() async {
    final header = await read(2);
    expect(header[0] & 0x80, 0x80);
    expect(header[1] & 0x80, 0, reason: 'Server frames must not be masked');
    var length = header[1] & 127;
    if (length == 126) {
      length = ByteData.sublistView(await read(2)).getUint16(0);
    } else if (length == 127) {
      length = ByteData.sublistView(await read(8)).getUint64(0);
    }
    return _Frame(header[0] & 15, await read(length));
  }

  Future<void> expectEof() async {
    expect(_offset, _chunk.length);
    expect(
      await _chunks.moveNext().timeout(const Duration(seconds: 3)),
      isFalse,
    );
  }

  Future<void> destroy() async {
    socket.destroy();
    await _chunks.cancel();
  }
}

final class _Frame {
  final int opcode;
  final Uint8List payload;
  _Frame(this.opcode, this.payload);
  int get closeCode {
    expect(opcode, 8);
    return ByteData.sublistView(payload).getUint16(0);
  }
}
