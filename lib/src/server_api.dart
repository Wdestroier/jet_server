import 'dart:typed_data';

import 'http_parser.dart' show HttpRequest;

/// An application-owned native descriptor serviced by the Linux event loop.
final class JetEventSource {
  final int descriptor;
  final bool Function(int events) onEvent;

  const JetEventSource({required this.descriptor, required this.onEvent});
}

typedef RequestHandler = Uint8List Function(HttpRequest req);

abstract interface class JetServerImplementation {
  Future<void> serve();
}
