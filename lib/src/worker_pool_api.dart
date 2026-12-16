import 'dart:async';
import 'dart:typed_data';

import 'server_api.dart' show JetEventSource;
import 'worker_jobs.dart' show JetJobResult;

typedef JetWorkerHandler = FutureOr<Uint8List> Function(Uint8List request);
typedef JetWorkerInitializer = FutureOr<JetWorkerHandler> Function(
  Object? configuration,
);

abstract interface class JetWorkerPoolImplementation {
  int get maximumRequestBytes;
  List<JetEventSource> get eventSources;

  String submit(Uint8List request);
  JetJobResult? poll(String ticket);
  Future<void> close();
}
