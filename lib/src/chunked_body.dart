import 'dart:convert';
import 'dart:typed_data';

import 'constants.dart' show maximumBodyBytes;
import 'http_parser.dart';

const _maximumLineLength = 8192;

/// Incrementally decodes an HTTP/1.1 chunked body in place. Offsets are
/// relative to the request start, so the receive buffer may be moved between
/// calls, and bytes already decoded are never scanned again.
final class ChunkedBody {
  final int _bodyStart;
  int _bodyEnd;
  int _position;
  int _remaining = 0;
  _ChunkedState _state = _ChunkedState.size;

  ChunkedBody(this._bodyStart) : _bodyEnd = _bodyStart, _position = _bodyStart;

  /// Encoded request length, valid once [decode] returns true.
  int get consumed => _position;

  /// Returns true once the final chunk and the trailers were received. Throws
  /// [FormatException] on malformed input.
  bool decode(Uint8List buffer, int start, int end) {
    while (true) {
      final position = start + _position;
      switch (_state) {
        case _ChunkedState.size:
          final lineEnd = _findLineEnd(buffer, position, end);
          if (lineEnd < 0) return false;
          _remaining = _parseSize(buffer, position, lineEnd);
          if (_bodyEnd - _bodyStart + _remaining > maximumBodyBytes) {
            throw const FormatException('body too large');
          }
          _position = lineEnd + 2 - start;
          _state = _remaining == 0
              ? _ChunkedState.trailers
              : _ChunkedState.data;
        case _ChunkedState.data:
          final available = end - position;
          final count = available < _remaining ? available : _remaining;
          final target = start + _bodyEnd;
          buffer.setRange(target, target + count, buffer, position);
          _bodyEnd += count;
          _position += count;
          _remaining -= count;
          if (_remaining > 0) return false;
          _state = _ChunkedState.dataEnd;
        case _ChunkedState.dataEnd:
          if (end - position < 2) return false;
          if (buffer[position] != 13 || buffer[position + 1] != 10) {
            throw const FormatException('bad chunk termination');
          }
          _position += 2;
          _state = _ChunkedState.size;
        case _ChunkedState.trailers:
          final lineEnd = _findLineEnd(buffer, position, end);
          if (lineEnd < 0) return false;
          _position = lineEnd + 2 - start;
          if (lineEnd == position) return true;
      }
    }
  }

  /// Copies the decoded request, replacing `Transfer-Encoding` with the
  /// resulting `Content-Length`.
  ParsedHttpRequest toRequest(
    Uint8List buffer,
    int start,
    ParsedHttpRequest request, {
    required bool detectUpgrade,
  }) {
    final lineStart = request.transferEncodingStart;
    final lineEnd = _findLineEnd(buffer, lineStart, request.headerEnd) + 2;
    final contentLength = _bodyEnd - _bodyStart;
    final headers = BytesBuilder(copy: false)
      ..add(Uint8List.sublistView(buffer, start, lineStart))
      ..add(Uint8List.sublistView(buffer, lineEnd, request.headerEnd - 2))
      ..add(ascii.encode('Content-Length: $contentLength\r\n\r\n'));
    final headerEnd = headers.length;
    headers.add(
      Uint8List.sublistView(buffer, start + _bodyStart, start + _bodyEnd),
    );
    return parseNetworkRequest(
      headers.takeBytes(),
      0,
      headerEnd,
      detectUpgrade: detectUpgrade,
    );
  }
}

enum _ChunkedState { size, data, dataEnd, trailers }

/// Returns the offset of the next CRLF, or -1 when the line is incomplete.
int _findLineEnd(Uint8List buffer, int start, int end) {
  for (var i = start; i < end; i++) {
    if (i - start > _maximumLineLength) {
      throw const FormatException('chunk line too long');
    }
    if (buffer[i] == 10) throw const FormatException('bad line termination');
    if (buffer[i] != 13) continue;
    if (i + 1 == end) return -1;
    if (buffer[i + 1] != 10) {
      throw const FormatException('bad line termination');
    }
    return i;
  }
  return -1;
}

/// Parses the hexadecimal chunk size, ignoring chunk extensions.
int _parseSize(Uint8List buffer, int start, int end) {
  var size = 0;
  var i = start;
  for (; i < end; i++) {
    final byte = buffer[i];
    final lower = byte | 0x20;
    final int digit;
    if (byte >= 48 && byte <= 57) {
      digit = byte - 48;
    } else if (lower >= 97 && lower <= 102) {
      digit = lower - 87;
    } else {
      break;
    }
    size = size * 16 + digit;
    if (size > maximumBodyBytes) {
      throw const FormatException('chunk too large');
    }
  }
  final hasSize = i > start;
  while (i < end && (buffer[i] == 32 || buffer[i] == 9)) {
    i++;
  }
  if (!hasSize || (i < end && buffer[i] != 59)) {
    throw const FormatException('bad chunk size');
  }
  return size;
}
