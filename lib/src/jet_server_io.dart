import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'constants.dart' show maximumBodyBytes;
import 'http_parser.dart' show HttpRequest, findHeadersEnd, parseHttpRequest;
import 'server_api.dart'
    show JetEventSource, JetServerImplementation, RequestHandler;
import 'websocket.dart'
    show
        JetWebSocket,
        WebSocketHandshakeException,
        WebSocketMessage,
        WebSocketUpgrade,
        WebSocketUpgradeHandler,
        isWebSocketUpgradeRequest,
        webSocketHandshake,
        webSocketMessageContents;

/// A slower Dart IO server for local development on non-Linux platforms.
final class IoJetServer implements JetServerImplementation {
  final int port;
  final RequestHandler handler;
  final List<JetEventSource> eventSources;
  final void Function()? onListening;
  final WebSocketUpgradeHandler? webSocketHandler;
  final int backlog;

  IoJetServer({
    required this.handler,
    this.eventSources = const [],
    this.onListening,
    this.webSocketHandler,
    this.port = 3000,
    this.backlog = 4096,
  });

  @override
  Future<void> serve() async {
    if (eventSources.isNotEmpty) {
      throw UnsupportedError(
        'Native event sources are only supported by the Linux server.',
      );
    }
    final server = await io.HttpServer.bind(
      io.InternetAddress.anyIPv4,
      port,
      backlog: backlog,
    );
    onListening?.call();
    await for (final request in server) {
      await _handle(request);
    }
  }

  Future<void> _handle(io.HttpRequest request) async {
    try {
      final body = await _readBody(request);
      final jetRequest = _toJetRequest(request, body);
      if (webSocketHandler != null && isWebSocketUpgradeRequest(jetRequest)) {
        final upgrade = webSocketHandler!(jetRequest);
        if (upgrade != null) {
          await _upgradeWebSocket(request, jetRequest, upgrade);
          return;
        }
      }
      final response = handler(jetRequest);
      await _writeResponse(request, response);
    } on _RequestTooLarge {
      request.response
        ..statusCode = io.HttpStatus.requestEntityTooLarge
        ..persistentConnection = false;
      await request.response.close();
    } on Object {
      try {
        request.response
          ..statusCode = io.HttpStatus.internalServerError
          ..persistentConnection = false;
        await request.response.close();
      } on Object {
        // The request may already have started a response.
      }
    }
  }

  Future<Uint8List> _readBody(io.HttpRequest request) async {
    final body = BytesBuilder(copy: false);
    await for (final chunk in request) {
      if (body.length + chunk.length > maximumBodyBytes) {
        throw const _RequestTooLarge();
      }
      body.add(chunk);
    }
    return body.takeBytes();
  }

  HttpRequest _toJetRequest(io.HttpRequest request, Uint8List body) {
    final path =
        request.uri.path +
        (request.uri.hasQuery ? '?${request.uri.query}' : '');
    final headers = StringBuffer()
      ..write('${request.method} $path HTTP/${request.protocolVersion}\r\n');
    var hasConnectionHeader = false;
    var hadContentLength = false;
    request.headers.forEach((name, values) {
      final lowerName = name.toLowerCase();
      if (lowerName == 'content-length') {
        hadContentLength = true;
        return;
      }
      if (lowerName == 'transfer-encoding') {
        return;
      }
      if (lowerName == 'connection') hasConnectionHeader = true;
      for (final value in values) {
        headers.write('$name: $value\r\n');
      }
    });
    if (body.isNotEmpty || hadContentLength) {
      headers.write('Content-Length: ${body.length}\r\n');
    }
    if (!hasConnectionHeader) {
      headers.write(
        'Connection: ${request.persistentConnection ? 'keep-alive' : 'close'}'
        '\r\n',
      );
    }
    headers.write('\r\n');
    final headerBytes = latin1.encode(headers.toString());
    final bytes = Uint8List(headerBytes.length + body.length)
      ..setRange(0, headerBytes.length, headerBytes)
      ..setRange(headerBytes.length, headerBytes.length + body.length, body);
    return parseHttpRequest(bytes, bytes.length);
  }

  Future<void> _writeResponse(
    io.HttpRequest request,
    Uint8List wireResponse,
  ) async {
    final response = request.response;
    final headerEnd = findHeadersEnd(wireResponse, 0, wireResponse.length);
    if (headerEnd < 0) throw const FormatException('Invalid HTTP response.');
    final headerText = latin1.decode(wireResponse.sublist(0, headerEnd));
    final lines = headerText.substring(0, headerText.length - 4).split('\r\n');
    final status = lines.first.split(' ');
    if (status.length < 2) throw const FormatException('Invalid status line.');
    response.statusCode = int.parse(status[1]);
    var persistentConnection = request.persistentConnection;
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon < 1) throw const FormatException('Invalid response header.');
      final name = line.substring(0, colon).trim();
      final value = line.substring(colon + 1).trim();
      switch (name.toLowerCase()) {
        case 'connection':
          if (value
              .toLowerCase()
              .split(',')
              .any((token) => token.trim() == 'close')) {
            persistentConnection = false;
          }
        case 'content-length':
        case 'transfer-encoding':
        case 'date':
        case 'server':
          break;
        default:
          response.headers.add(name, value);
      }
    }
    response.persistentConnection = persistentConnection;
    final body = Uint8List.sublistView(wireResponse, headerEnd);
    response.contentLength = body.length;
    if (request.method != 'HEAD' && body.isNotEmpty) response.add(body);
    await response.close();
  }

  Future<void> _upgradeWebSocket(
    io.HttpRequest request,
    HttpRequest jetRequest,
    WebSocketUpgrade upgrade,
  ) async {
    final response = request.response;
    try {
      webSocketHandshake(jetRequest, upgrade);
    } on WebSocketHandshakeException catch (error) {
      response
        ..statusCode = error.statusCode
        ..persistentConnection = false;
      if (error.statusCode == io.HttpStatus.upgradeRequired) {
        response.headers.set('sec-websocket-version', '13');
      }
      await response.close();
      return;
    }
    try {
      final socket = await io.WebSocketTransformer.upgrade(
        request,
        protocolSelector: (_) => upgrade.protocol,
      );
      _IoWebSocket(socket, upgrade).listen();
    } on Object {
      try {
        response
          ..statusCode = io.HttpStatus.badRequest
          ..persistentConnection = false;
        await response.close();
      } on Object {
        // The transformer may already have started the handshake response.
      }
    }
  }
}

final class _RequestTooLarge implements Exception {
  const _RequestTooLarge();
}

final class _IoWebSocket implements JetWebSocket {
  final io.WebSocket _socket;
  final WebSocketUpgrade _options;
  var _bufferedAmount = 0;
  var _closed = false;
  var _finished = false;

  _IoWebSocket(this._socket, this._options);

  @override
  String? get protocol => _socket.protocol;

  @override
  bool get isOpen => !_closed && _socket.readyState == io.WebSocket.open;

  @override
  int get bufferedAmount => _bufferedAmount;

  void listen() {
    try {
      _options.onOpen?.call(this);
    } on Object {
      close(1011, 'Callback failed');
    }
    _socket.listen(
      _receive,
      onDone: () => _finish(
        _socket.closeCode ?? io.WebSocketStatus.normalClosure,
        _socket.closeReason ?? '',
      ),
      onError: (Object _, StackTrace _) =>
          _finish(io.WebSocketStatus.internalServerError, 'Connection failed'),
      cancelOnError: true,
    );
  }

  void _receive(Object? message) {
    if (!isOpen) return;
    final size = switch (message) {
      final String text => utf8.encode(text).length,
      final List<int> bytes => bytes.length,
      _ => _options.maxMessageSize + 1,
    };
    if (size > _options.maxMessageSize) {
      close(1009, 'Message too large');
      return;
    }
    try {
      _options.onMessage(this, message!);
    } on Object {
      close(1011, 'Callback failed');
    }
  }

  @override
  bool send(Object message) {
    if (!isOpen) return false;
    if (message is WebSocketMessage) {
      final (opcode, payload) = webSocketMessageContents(message);
      if (opcode == 1) return sendText(utf8.decode(payload));
      return sendBinary(payload);
    }
    if (message is String) return sendText(message);
    if (message is List<int>) return sendBinary(message);
    throw ArgumentError.value(message, 'message');
  }

  @override
  bool sendText(String message) {
    if (!isOpen) return false;
    final size = utf8.encode(message).length;
    if (!_reserve(size)) return false;
    try {
      _socket.add(message);
      return true;
    } on Object {
      return false;
    } finally {
      _releaseLater(size);
    }
  }

  @override
  bool sendBinary(List<int> message) {
    if (!isOpen) return false;
    final bytes = Uint8List.fromList(message);
    if (!_reserve(bytes.length)) return false;
    try {
      _socket.add(bytes);
      return true;
    } on Object {
      return false;
    } finally {
      _releaseLater(bytes.length);
    }
  }

  @override
  bool ping([List<int> payload = const []]) => false;

  @override
  void close([int code = 1000, String reason = '']) {
    if (!isOpen) return;
    _closed = true;
    unawaited(_socket.close(code, reason));
  }

  bool _reserve(int bytes) {
    if (bytes + _bufferedAmount > _options.maxBufferedBytes) return false;
    _bufferedAmount += bytes;
    return true;
  }

  void _releaseLater(int bytes) {
    scheduleMicrotask(() {
      _bufferedAmount -= bytes;
    });
  }

  void _finish(int code, String reason) {
    if (_finished) return;
    _closed = true;
    _finished = true;
    try {
      _options.onClose?.call(this, code, reason);
    } on Object {
      // The development transport has no additional close action.
    }
  }
}
