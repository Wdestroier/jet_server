import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:jet_server/jet_server.dart';

const _largeBodySize = 8 * 1024 * 1024;
final _largeHeader = ascii.encode(
  'HTTP/1.1 200 OK\r\nContent-Length: $_largeBodySize\r\nConnection: close\r\n\r\n',
);
final _sharedResponse = Uint8List(_largeHeader.length + _largeBodySize)
  ..setAll(0, _largeHeader);

Future<void> main(List<String> args) async {
  final room = <JetWebSocket>{};
  var overflows = 0;
  var closed = 0;
  await JetServer(
    port: int.parse(args.single),
    reusePort: false,
    handler: (request) {
      final path = _text(request, request.path);
      if (path == '/large') {
        _sharedResponse.fillRange(
          _largeHeader.length,
          _sharedResponse.length,
          97,
        );
        return _sharedResponse;
      }
      if (path == '/mutate') {
        _sharedResponse.fillRange(
          _largeHeader.length,
          _sharedResponse.length,
          98,
        );
      }
      final body = path == '/stats'
          ? jsonEncode({'overflows': overflows, 'closed': closed})
          : 'http ok';
      final status = path == '/denied' ? '403 Forbidden' : '200 OK';
      return Uint8List.fromList(
        ascii.encode(
          'HTTP/1.1 $status\r\nContent-Length: ${body.length}\r\n'
          'Connection: ${request.keepAlive ? 'keep-alive' : 'close'}\r\n\r\n$body',
        ),
      );
    },
    webSocketHandler: (request) {
      final path = _text(request, request.path);
      if (path == '/denied') return null;
      return WebSocketUpgrade(
        protocol: request.header('sec-websocket-protocol').len > 0
            ? 'game.v1'
            : null,
        maxMessageSize: path == '/small' ? 8 : 1024 * 1024,
        maxBufferedBytes: path == '/slow' || path == '/evict'
            ? 256 * 1024
            : 32 * 1024 * 1024,
        closeTimeout: path == '/timeout'
            ? const Duration(milliseconds: 150)
            : const Duration(seconds: 5),
        onOpen: (socket) {
          if (path == '/room' || path == '/evict') room.add(socket);
          if (path == '/welcome') socket.sendText('ready');
        },
        onMessage: (socket, message) {
          if (path == '/throw') throw StateError('application error');
          if (message == 'close') {
            socket.close(1000, 'game over');
          } else if (path == '/burst' || path == '/slow') {
            final payload = Uint8List(128 * 1024);
            final count = path == '/slow' ? 256 : 64;
            for (var i = 0; i < count; i++) {
              payload[0] = i;
              if (!socket.sendBinary(payload)) {
                overflows++;
                break;
              }
            }
            if (path == '/burst') socket.sendText('done');
          } else if (path == '/reentrant-list') {
            socket.sendBinary(
              _ReentrantBytes([1, 2, 3], () {
                socket.sendBinary(Uint8List(125)..fillRange(0, 125, 9));
              }),
            );
          } else if (path == '/reentrant-close') {
            socket.sendBinary(_ReentrantBytes([1, 2, 3], () => socket.close()));
          } else if (path == '/small-burst') {
            final payload = Uint8List(125);
            for (var i = 0; i < 32768; i++) {
              payload[0] = i & 255;
              payload[124] = 255 - (i & 255);
              if (!socket.sendBinary(payload)) break;
            }
            socket.sendText('done');
          } else if (path == '/evict' && message == 'kick') {
            final payload = Uint8List(64 * 1024);
            for (final peer in room.toList()) {
              if (identical(peer, socket)) continue;
              for (var i = 0; i < 1024; i++) {
                if (!peer.sendBinary(payload)) {
                  overflows++;
                  break;
                }
              }
            }
            socket.sendText('kicked');
          } else if (path == '/room') {
            for (final peer in room.toList()) {
              peer.send(message);
            }
          } else {
            socket.send(message);
          }
        },
        onClose: (socket, _, _) {
          room.remove(socket);
          closed++;
        },
      );
    },
  ).serve();
}

String _text(HttpRequest request, Slice slice) =>
    String.fromCharCodes(request.buffer, slice.start, slice.start + slice.len);

final class _ReentrantBytes extends ListBase<int> {
  final List<int> bytes;
  final void Function() beforeRead;
  bool invoked = false;

  _ReentrantBytes(this.bytes, this.beforeRead);

  @override
  int get length => bytes.length;
  @override
  set length(int value) => throw UnsupportedError('Fixed length');
  @override
  int operator [](int index) {
    if (!invoked) {
      invoked = true;
      beforeRead();
    }
    return bytes[index];
  }

  @override
  void operator []=(int index, int value) => bytes[index] = value;
}
