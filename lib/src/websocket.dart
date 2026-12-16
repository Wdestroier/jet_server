import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'http_parser.dart';

/// Returns upgrade options for an accepted route, or null to use HTTP instead.
/// Called only for requests containing Upgrade or Sec-WebSocket headers.
typedef WebSocketUpgradeHandler = WebSocketUpgrade? Function(
  HttpRequest request,
);

/// Callbacks run synchronously in the server's event loop.
/// Messages are either a UTF-8 [String] or an owned binary [Uint8List].
final class WebSocketUpgrade {
  final void Function(JetWebSocket socket, Object message) onMessage;
  final void Function(JetWebSocket socket)? onOpen;
  final void Function(JetWebSocket socket, int code, String reason)? onClose;

  /// Optional subprotocol, which must have been offered by the client.
  final String? protocol;

  /// Maximum incoming message size, including all fragments.
  final int maxMessageSize;

  /// Maximum queued outgoing bytes. Slow readers are disconnected on overflow.
  final int maxBufferedBytes;
  final Duration closeTimeout;

  WebSocketUpgrade({
    required this.onMessage,
    this.onOpen,
    this.onClose,
    this.protocol,
    this.maxMessageSize = 1024 * 1024,
    this.maxBufferedBytes = 1024 * 1024,
    this.closeTimeout = const Duration(seconds: 5),
  }) {
    if (maxMessageSize <= 0) {
      throw ArgumentError.value(maxMessageSize, 'maxMessageSize');
    }
    if (maxBufferedBytes < 125 + 2) {
      throw ArgumentError.value(maxBufferedBytes, 'maxBufferedBytes');
    }
    if (closeTimeout <= Duration.zero) {
      throw ArgumentError.value(closeTimeout, 'closeTimeout');
    }
    if (protocol != null && !_token.hasMatch(protocol!)) {
      throw ArgumentError.value(protocol, 'protocol');
    }
  }
}

/// A server-side WebSocket on the JetServer transport.
///
/// Keep sockets in a room/set to broadcast from callbacks. Sending returns false
/// if the socket is closing, disconnected, or its bounded output queue overflows.
/// The non-Linux development transport is backed by `dart:io`.
abstract interface class JetWebSocket {
  String? get protocol;
  bool get isOpen;
  int get bufferedAmount;

  /// Sends a String, `List<int>`, or reusable [WebSocketMessage].
  /// Prepare a message once when broadcasting the same update to many peers.
  bool send(Object message);
  bool sendText(String message);
  bool sendBinary(List<int> message);

  /// Sends an optional payload of at most 125 bytes. Peers reply with pong.
  bool ping([List<int> payload = const []]);

  /// Begins a close handshake. The UTF-8 reason must be at most 123 bytes.
  void close([int code = 1000, String reason = '']);
}

/// An immutable, pre-encoded message reusable across connections and ticks.
/// Construction copies binary input; later input mutations cannot change it.
final class WebSocketMessage {
  final Uint8List _frame;

  WebSocketMessage.text(String text)
    : _frame = encodeWebSocketFrame(1, utf8.encode(text));

  WebSocketMessage.binary(List<int> bytes)
    : _frame = encodeWebSocketFrame(2, bytes);
}

/// Reads the opcode and payload of a pre-encoded [WebSocketMessage].
(int, Uint8List) webSocketMessageContents(WebSocketMessage message) {
  final frame = message._frame;
  final size = frame[1] & 0x7f;
  final headerSize = switch (size) {
    126 => 4,
    127 => 10,
    _ => 2,
  };
  return (frame[0] & 0x0f, Uint8List.sublistView(frame, headerSize));
}

/// Internal synchronous transport, shared by all sessions in a server worker.
/// Implementations must own queued data before returning from [sendFrame].
abstract interface class WebSocketTransport {
  bool sendFrame(int id, int opcode, List<int> payload);
  bool sendPrepared(int id, Uint8List frame);
  int bufferedAmount(int id);
  void close(int id);
  void abort(int id);
  void closing(WebSocketSession session);
}

int webSocketFrameSize(int size) =>
    size + (size < 126 ? 2 : (size <= 65535 ? 4 : 10));

void encodeWebSocketFrameInto(Uint8List frame, int opcode, List<int> payload) {
  final size = payload.length;
  final headerSize = size < 126 ? 2 : (size <= 65535 ? 4 : 10);
  frame[0] = 0x80 | opcode;
  if (headerSize == 2) {
    frame[1] = size;
  } else if (headerSize == 4) {
    frame[1] = 126;
    ByteData.sublistView(frame).setUint16(2, size);
  } else {
    frame[1] = 127;
    ByteData.sublistView(frame).setUint64(2, size);
  }
  frame.setRange(headerSize, headerSize + size, payload);
}

Uint8List encodeWebSocketFrame(int opcode, List<int> payload) {
  final frame = Uint8List(webSocketFrameSize(payload.length));
  encodeWebSocketFrameInto(frame, opcode, payload);
  return frame;
}

final _token = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

/// Internal handshake support; not exported by the package entry point.
bool isWebSocketUpgradeRequest(HttpRequest request) =>
    request.header('upgrade').len != 0 ||
    request.header('sec-websocket-key').len != 0 ||
    request.header('sec-websocket-version').len != 0;

final class WebSocketHandshakeException implements Exception {
  final int statusCode;
  final String message;
  const WebSocketHandshakeException(this.statusCode, this.message);
}

/// Validates RFC 6455 without negotiating compression or other extensions.
Uint8List webSocketHandshake(HttpRequest request, WebSocketUpgrade options) {
  Never bad(String message) => throw WebSocketHandshakeException(400, message);
  String text(Slice slice) => String.fromCharCodes(
    request.buffer,
    slice.start,
    slice.start + slice.len,
  );

  if (text(request.method) != 'GET' || text(request.version) != 'HTTP/1.1') {
    bad('WebSocket upgrades require GET and HTTP/1.1');
  }
  final headers = <String, List<String>>{};
  var pos = request.version.start + request.version.len + 2;
  while (pos < request.length && request.buffer[pos] != 13) {
    final start = pos;
    while (pos < request.length && request.buffer[pos] != 13) {
      final byte = request.buffer[pos];
      if ((byte < 32 && byte != 9) || byte == 127) bad('Invalid header');
      pos++;
    }
    if (pos + 1 >= request.length || request.buffer[pos + 1] != 10) {
      bad('Invalid header termination');
    }
    final line = String.fromCharCodes(request.buffer, start, pos);
    final colon = line.indexOf(':');
    if (colon < 1 || !_token.hasMatch(line.substring(0, colon))) {
      bad('Invalid header name');
    }
    final name = line.substring(0, colon).toLowerCase();
    (headers[name] ??= []).add(line.substring(colon + 1).trim());
    pos += 2;
  }
  String single(String name) {
    final values = headers[name];
    if (values == null || values.length != 1 || values.single.isEmpty) {
      bad('Missing or repeated $name');
    }
    return values.single;
  }

  List<String> tokens(String name) => (headers[name] ?? const <String>[])
      .expand((value) => value.split(','))
      .map((value) => value.trim())
      .toList();

  single('host');
  final connection = tokens('connection').map((s) => s.toLowerCase());
  if (!connection.contains('upgrade') || connection.contains('close')) {
    bad('Missing Connection: Upgrade');
  }
  if (!tokens('upgrade').any((s) => s.toLowerCase() == 'websocket')) {
    bad('Missing Upgrade: websocket');
  }
  if (single('sec-websocket-version') != '13') {
    throw const WebSocketHandshakeException(
      426,
      'Unsupported WebSocket version',
    );
  }
  final key = single('sec-websocket-key');
  try {
    final decoded = base64.decode(key);
    if (decoded.length != 16 || base64.encode(decoded) != key) {
      bad('Invalid WebSocket key');
    }
  } on FormatException {
    bad('Invalid WebSocket key');
  }
  if (headers.containsKey('transfer-encoding') ||
      (headers.containsKey('content-length') &&
          !RegExp(r'^0+$').hasMatch(single('content-length')))) {
    bad('WebSocket upgrades must not have a request body');
  }
  final protocols = tokens('sec-websocket-protocol');
  if (protocols.any((p) => !_token.hasMatch(p)) ||
      protocols.toSet().length != protocols.length) {
    bad('Invalid subprotocol offer');
  }
  if (options.protocol != null && !protocols.contains(options.protocol)) {
    throw ArgumentError('Selected WebSocket subprotocol was not offered');
  }
  final accept = base64.encode(
    sha1
        .convert(
          ascii.encode(
            '$key'
            '258EAFA5-E914-47DA-95CA-C5AB0DC85B11',
          ),
        )
        .bytes,
  );
  return Uint8List.fromList(
    ascii.encode(
      'HTTP/1.1 101 Switching Protocols\r\n'
      'Upgrade: websocket\r\n'
      'Connection: Upgrade\r\n'
      'Sec-WebSocket-Accept: $accept\r\n'
      '${options.protocol == null ? '' : 'Sec-WebSocket-Protocol: ${options.protocol}\r\n'}'
      '\r\n',
    ),
  );
}

// Partial/fragmented messages need this state; idle and normal complete-frame
// connections do not. Release it again as soon as a message is complete.
final class _FrameReader {
  final Uint8List header = Uint8List(14);
  int headerLength = 0;
  int headerNeeded = 2;
  Uint8List? payload;
  int payloadOffset = 0;
  int opcode = 0;
  bool fin = false;
  int fragmentOpcode = 0;
  int messageLength = 0;
  BytesBuilder? fragments;
}

/// Transport-independent protocol engine, internal to the package.
final class WebSocketSession implements JetWebSocket {
  static final Stopwatch _clock = Stopwatch()..start();
  static int get monotonicMilliseconds => _clock.elapsedMilliseconds;

  final WebSocketUpgrade options;
  final WebSocketTransport transport;
  final int id;
  _FrameReader? _reader;
  bool _closing = false;
  bool _closed = false;
  bool _failed = false;
  int _closeCode = 1006;
  String _closeReason = '';
  int? closeDeadline;

  WebSocketSession({
    required this.options,
    required this.transport,
    this.id = 0,
  });

  @override
  String? get protocol => options.protocol;
  @override
  bool get isOpen => !_closing && !_closed;
  bool get isClosed => _closed;
  @override
  int get bufferedAmount => _closed ? 0 : transport.bufferedAmount(id);

  void open() {
    try {
      options.onOpen?.call(this);
    } catch (_) {
      _fail(1011, 'WebSocket callback failed');
    }
  }

  @override
  bool send(Object message) {
    if (message is String) return sendText(message);
    if (message is List<int>) return sendBinary(message);
    if (message is WebSocketMessage) {
      return isOpen &&
          _canQueue(message._frame.length) &&
          transport.sendPrepared(id, message._frame) &&
          _checkBuffered();
    }
    throw ArgumentError.value(
      message,
      'message',
      'Expected String, List<int>, or WebSocketMessage',
    );
  }

  @override
  bool sendText(String message) =>
      isOpen && _sendFrame(1, utf8.encode(message));

  @override
  bool sendBinary(List<int> message) => isOpen && _sendFrame(2, message);

  @override
  bool ping([List<int> payload = const []]) {
    if (payload.length > 125) {
      throw ArgumentError.value(payload.length, 'payload', 'Maximum 125 bytes');
    }
    return isOpen && _sendFrame(9, payload);
  }

  @override
  void close([int code = 1000, String reason = '']) {
    if (!_validCloseCode(code)) throw ArgumentError.value(code, 'code');
    final bytes = utf8.encode(reason);
    if (bytes.length > 123) throw ArgumentError.value(reason, 'reason');
    if (!isOpen) return;
    _beginClosing();
    _sendFrame(8, Uint8List.fromList([code >> 8, code & 255, ...bytes]));
  }

  void _beginClosing() {
    _closing = true;
    closeDeadline = monotonicMilliseconds + options.closeTimeout.inMilliseconds;
    transport.closing(this);
  }

  bool _canQueue(int size) {
    final queued = transport.bufferedAmount(id);
    if (queued > 0 && size > options.maxBufferedBytes - queued) {
      transport.abort(id);
      return false;
    }
    return true;
  }

  bool _checkBuffered() {
    if (transport.bufferedAmount(id) > options.maxBufferedBytes) {
      transport.abort(id);
      return false;
    }
    return !_closed;
  }

  bool _sendFrame(int opcode, List<int> payload) =>
      !_closed &&
      _canQueue(webSocketFrameSize(payload.length)) &&
      transport.sendFrame(id, opcode, payload) &&
      _checkBuffered();

  /// Consumes arbitrary transport chunks, without retaining their backing store.
  void addBytes(Uint8List bytes, [int start = 0, int? end]) {
    var pos = start;
    final limit = end ?? bytes.length;
    while (pos < limit && !_closed && !_failed && _closeCode == 1006) {
      // Most game messages are complete, final, masked frames.
      // Decode directly from the shared receive buffer, retaining only the
      // owned application payload, without allocating/copying a header.
      if (_reader == null && limit - pos >= 6) {
        final first = bytes[pos];
        final second = bytes[pos + 1];
        if ((first == 0x81 || first == 0x82) && second >= 128) {
          final marker = second & 127;
          final headerSize = marker < 126 ? 6 : (marker == 126 ? 8 : 14);
          if (limit - pos >= headerSize) {
            var length = marker;
            if (marker == 126) {
              length = (bytes[pos + 2] << 8) | bytes[pos + 3];
              if (length < 126) {
                _fail(1002, 'Non-minimal payload length');
                return;
              }
            } else if (marker == 127) {
              if ((bytes[pos + 2] & 0x80) != 0) {
                _fail(1002, 'Invalid payload length');
                return;
              }
              length = ByteData.sublistView(
                bytes,
                pos + 2,
                pos + 10,
              ).getUint64(0);
              if (length <= 65535) {
                _fail(1002, 'Non-minimal payload length');
                return;
              }
            }
            if (length > options.maxMessageSize) {
              _fail(1009, 'Message too large');
              return;
            }
            if (length <= limit - pos - headerSize) {
              final payload = Uint8List(length);
              final mask = pos + headerSize - 4;
              final m0 = bytes[mask];
              final m1 = bytes[mask + 1];
              final m2 = bytes[mask + 2];
              final m3 = bytes[mask + 3];
              final source = pos + headerSize;
              var i = 0;
              for (; i + 4 <= length; i += 4) {
                payload[i] = bytes[source + i] ^ m0;
                payload[i + 1] = bytes[source + i + 1] ^ m1;
                payload[i + 2] = bytes[source + i + 2] ^ m2;
                payload[i + 3] = bytes[source + i + 3] ^ m3;
              }
              for (; i < length; i++) {
                payload[i] = bytes[source + i] ^ bytes[mask + (i & 3)];
              }
              pos += length + headerSize;
              _deliver(first & 15, payload);
              continue;
            }
          }
        }
      }
      final reader = _reader ??= _FrameReader();
      final header = reader.header;
      if (reader.payload == null) {
        final count = math.min(
          reader.headerNeeded - reader.headerLength,
          limit - pos,
        );
        header.setRange(
          reader.headerLength,
          reader.headerLength + count,
          bytes,
          pos,
        );
        reader.headerLength += count;
        pos += count;
        if (reader.headerLength < reader.headerNeeded) continue;
        if (reader.headerNeeded == 2) {
          reader.fin = (header[0] & 0x80) != 0;
          reader.opcode = header[0] & 15;
          final length = header[1] & 127;
          if ((header[0] & 0x70) != 0 ||
              (header[1] & 0x80) == 0 ||
              !const [0, 1, 2, 8, 9, 10].contains(reader.opcode) ||
              (reader.opcode >= 8 && (!reader.fin || length > 125)) ||
              (reader.opcode == 0 && reader.fragmentOpcode == 0) ||
              ((reader.opcode == 1 || reader.opcode == 2) &&
                  reader.fragmentOpcode != 0)) {
            _fail(1002, 'Invalid WebSocket frame');
            return;
          }
          reader.headerNeeded =
              6 + (length == 126 ? 2 : (length == 127 ? 8 : 0));
          continue;
        }
        final marker = header[1] & 127;
        var length = marker;
        if (marker == 126) {
          length = ByteData.sublistView(header).getUint16(2);
          if (length < 126) {
            _fail(1002, 'Non-minimal payload length');
            return;
          }
        } else if (marker == 127) {
          final data = ByteData.sublistView(header);
          // Check the high bit before reading into Dart's signed 64-bit int.
          if ((header[2] & 0x80) != 0) {
            _fail(1002, 'Invalid payload length');
            return;
          }
          length = data.getUint64(2);
          if (length <= 65535) {
            _fail(1002, 'Non-minimal payload length');
            return;
          }
        }
        if (reader.opcode < 8 &&
            length > options.maxMessageSize - reader.messageLength) {
          _fail(1009, 'Message too large');
          return;
        }
        reader.payload = Uint8List(length);
        reader.payloadOffset = 0;
      }
      final payload = reader.payload!;
      final count = math.min(
        payload.length - reader.payloadOffset,
        limit - pos,
      );
      final mask = reader.headerNeeded - 4;
      for (var i = 0; i < count; i++) {
        payload[reader.payloadOffset + i] =
            bytes[pos + i] ^ header[mask + ((reader.payloadOffset + i) & 3)];
      }
      pos += count;
      reader.payloadOffset += count;
      if (reader.payloadOffset == payload.length) {
        reader.payload = null;
        reader.headerLength = 0;
        reader.headerNeeded = 2;
        _frame(reader, payload);
        if (reader.fragmentOpcode == 0) _reader = null;
      }
    }
  }

  void _frame(_FrameReader reader, Uint8List payload) {
    if (reader.opcode == 8) {
      if (payload.length == 1) {
        _fail(1002, 'Invalid close payload');
        return;
      }
      var code = 1005;
      var reason = '';
      if (payload.length >= 2) {
        code = (payload[0] << 8) | payload[1];
        if (!_validCloseCode(code)) {
          _fail(1002, 'Invalid close code');
          return;
        }
        try {
          reason = utf8.decode(payload.sublist(2));
        } on FormatException {
          _fail(1007, 'Invalid close reason');
          return;
        }
      }
      _closeCode = code;
      _closeReason = reason;
      if (!_closing) {
        _beginClosing();
        if (!_sendFrame(8, payload)) return;
      }
      transport.close(id);
      return;
    }
    if (reader.opcode == 9) {
      _sendFrame(10, payload);
      return;
    }
    if (reader.opcode == 10) return;
    if (_closing) return;
    final type = reader.opcode == 0 ? reader.fragmentOpcode : reader.opcode;
    if (!reader.fin || reader.opcode == 0) {
      (reader.fragments ??= BytesBuilder(copy: false)).add(payload);
      reader.messageLength += payload.length;
      if (!reader.fin) {
        reader.fragmentOpcode = type;
        return;
      }
      payload = reader.fragments!.takeBytes();
      reader.fragments = null;
      reader.messageLength = 0;
      reader.fragmentOpcode = 0;
    }
    _deliver(type, payload);
  }

  void _deliver(int type, Uint8List payload) {
    if (_closing || _closed) return;
    Object message = payload;
    if (type == 1) {
      try {
        message = utf8.decode(payload);
      } on FormatException {
        _fail(1007, 'Invalid text encoding');
        return;
      }
    }
    try {
      options.onMessage(this, message);
    } catch (_) {
      _fail(1011, 'WebSocket callback failed');
    }
  }

  void _fail(int code, String reason) {
    if (_closed || _failed) return;
    _failed = true;
    if (!_closing) {
      _beginClosing();
      _sendFrame(
        8,
        Uint8List.fromList([code >> 8, code & 255, ...utf8.encode(reason)]),
      );
    }
    if (!_closed) transport.close(id);
  }

  /// Called exactly once when the transport closes, including EOF/errors.
  void finish() {
    if (_closed) return;
    _closed = true;
    _reader = null;
    try {
      options.onClose?.call(this, _closeCode, _closeReason);
    } catch (_) {
      // User cleanup must not tear down other clients or the epoll loop.
    }
  }
}

bool _validCloseCode(int code) =>
    (code >= 1000 &&
        code <= 1014 &&
        code != 1004 &&
        code != 1005 &&
        code != 1006) ||
    (code >= 3000 && code <= 4999);
