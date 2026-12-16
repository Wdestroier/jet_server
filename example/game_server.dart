import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:jet_server/jet_server.dart';

// Local demonstration of guest sessions, not a production login service.
final _clock = Stopwatch()..start();
final _random = Random.secure();
final _sessions = <String, (int playerId, int expires)>{};
final _players = <JetWebSocket, int>{};
var _nextPlayer = 0;
const _maximumPlayers = 1024;
const _sessionLifetime = 30 * 60 * 1000;

Future<void> main(List<String> arguments) async {
  await JetServer(
    port: arguments.isEmpty ? 3000 : int.parse(arguments.single),
    reusePort: false,
    handler: (request) {
      final path = _text(request, request.path);
      if (path == '/session' && _text(request, request.method) == 'POST') {
        if (!_sameOrigin(request)) return _response(request, '403 Forbidden');
        _sessions.removeWhere(
          (_, session) => session.$2 <= _clock.elapsedMilliseconds,
        );
        if (_sessions.length >= _maximumPlayers) {
          return _response(request, '503 Service Unavailable');
        }
        final token = base64Url
            .encode(List.generate(32, (_) => _random.nextInt(256)))
            .replaceAll('=', '');
        _sessions[token] = (
          ++_nextPlayer,
          _clock.elapsedMilliseconds + _sessionLifetime,
        );
        return _response(
          request,
          '201 Created',
          body: jsonEncode({'webSocketPath': '/game'}),
          headers:
              'Set-Cookie: jet_session=$token; HttpOnly; SameSite=Strict; Path=/; Max-Age=1800\r\n',
        );
      }
      return _response(
        request,
        path == '/game' ? '401 Unauthorized' : '404 Not Found',
      );
    },
    webSocketHandler: (request) {
      if (_text(request, request.path) != '/game' || !_sameOrigin(request)) {
        return null;
      }
      final session = _session(request);
      if (session == null || _players.length >= _maximumPlayers) return null;
      return WebSocketUpgrade(
        maxMessageSize: 4096,
        maxBufferedBytes: 64 * 1024,
        onOpen: (socket) {
          _players[socket] = session.$1;
          socket.sendText(
            jsonEncode({'type': 'joined', 'playerId': session.$1}),
          );
        },
        onMessage: (socket, message) {
          if (message is! String || session.$2 <= _clock.elapsedMilliseconds) {
            socket.close(1008);
            return;
          }
          final Object? decoded;
          try {
            decoded = jsonDecode(message);
          } on FormatException {
            socket.close(1008);
            return;
          }
          if (decoded is! Map<String, dynamic> || decoded['type'] != 'move') {
            socket.close(1008);
            return;
          }
          final x = decoded['x'];
          final y = decoded['y'];
          if (x is! num ||
              y is! num ||
              !x.isFinite ||
              !y.isFinite ||
              x.abs() > 1000 ||
              y.abs() > 1000) {
            socket.close(1008);
            return;
          }
          final update = WebSocketMessage.text(
            jsonEncode({
              'type': 'moved',
              'playerId': session.$1,
              'x': x,
              'y': y,
            }),
          );
          for (final peer in _players.keys.toList()) {
            peer.send(update);
          }
        },
        onClose: (socket, _, _) => _players.remove(socket),
      );
    },
  ).serve();
}

(int, int)? _session(HttpRequest request) {
  final tokens = _text(request, request.header('cookie'))
      .split(';')
      .map((part) => part.trim())
      .where((part) => part.startsWith('jet_session='))
      .toList();
  if (tokens.length != 1) return null;
  final token = tokens.single.substring('jet_session='.length);
  final session = _sessions[token];
  if (session == null || session.$2 <= _clock.elapsedMilliseconds) return null;
  return session;
}

bool _sameOrigin(HttpRequest request) {
  final origin = _text(request, request.header('origin'));
  if (origin.isEmpty) return true;
  final uri = Uri.tryParse(origin);
  return uri != null &&
      uri.scheme == 'http' &&
      uri.authority == _text(request, request.header('host')) &&
      uri.path.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      uri.userInfo.isEmpty;
}

String _text(HttpRequest request, Slice slice) =>
    String.fromCharCodes(request.buffer, slice.start, slice.start + slice.len);

Uint8List _response(
  HttpRequest request,
  String status, {
  String body = '',
  String headers = '',
}) {
  final bytes = utf8.encode(body);
  return Uint8List.fromList([
    ...ascii.encode(
      'HTTP/1.1 $status\r\nContent-Length: ${bytes.length}\r\n'
      'Content-Type: application/json\r\nCache-Control: no-store\r\n'
      'Connection: ${request.keepAlive ? 'keep-alive' : 'close'}\r\n$headers\r\n',
    ),
    ...bytes,
  ]);
}
