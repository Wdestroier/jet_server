import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'server_api.dart' show JetEventSource;
import 'worker_jobs.dart' show JetJobResult, JetWorkerJobs;
import 'worker_pool_api.dart'
    show JetWorkerHandler, JetWorkerInitializer, JetWorkerPoolImplementation;

final class _IoWorker {
  final Isolate isolate;
  final ReceivePort exitPort;
  final Completer<void> exited = Completer<void>();
  SendPort? requests;
  var healthy = true;

  _IoWorker(this.isolate, this.exitPort);
}

/// Dart IO worker pool used by the development server on non-Linux platforms.
final class IoJetWorkerPool implements JetWorkerPoolImplementation {
  final JetWorkerJobs _jobs;
  @override
  final int maximumRequestBytes;
  final List<_IoWorker> _workers = [];
  final ReceivePort _results = ReceivePort();
  var _nextWorker = 0;
  var _closed = false;

  @override
  List<JetEventSource> get eventSources => const [];

  IoJetWorkerPool._(this._jobs, this.maximumRequestBytes) {
    _results.listen((message) {
      final (id, data) = message as (int, Uint8List?);
      _jobs.complete(id, data);
    });
  }

  static Future<IoJetWorkerPool> start({
    required JetWorkerInitializer initialize,
    Object? configuration,
    int workers = 1,
    int maximumJobs = 256,
    int maximumRequestBytes = 4096,
    int maximumResultBytes = 1024 * 1024,
    int maximumCachedBytes = 8 * 1024 * 1024,
    Duration timeout = const Duration(seconds: 30),
    Duration retention = const Duration(seconds: 30),
  }) async {
    if (workers < 1 ||
        maximumRequestBytes < 1 ||
        maximumResultBytes < 1 ||
        maximumResultBytes > 16 * 1024 * 1024) {
      throw ArgumentError();
    }
    final watch = Stopwatch()..start();
    final pool = IoJetWorkerPool._(
      JetWorkerJobs(
        now: () => watch.elapsedMilliseconds,
        maximumJobs: maximumJobs,
        maximumCachedBytes: maximumCachedBytes,
        timeoutMilliseconds: timeout.inMilliseconds,
        retentionMilliseconds: retention.inMilliseconds,
      ),
      maximumRequestBytes,
    );
    try {
      for (var i = 0; i < workers; i++) {
        final ready = ReceivePort();
        final exit = ReceivePort();
        final Isolate isolate;
        try {
          isolate = await Isolate.spawn(_runIoWorker, (
            ready.sendPort,
            pool._results.sendPort,
            initialize,
            configuration,
            maximumResultBytes,
            maximumJobs,
            timeout,
          ), onExit: exit.sendPort);
        } on Object {
          ready.close();
          exit.close();
          rethrow;
        }
        final worker = _IoWorker(isolate, exit);
        pool._workers.add(worker);
        exit.listen((_) {
          worker.healthy = false;
          if (!pool._closed) pool._jobs.failWaiting();
          if (!worker.exited.isCompleted) worker.exited.complete();
        });
        try {
          final message = await Future.any<Object?>([
            ready.first,
            worker.exited.future.then((_) => null),
          ]).timeout(const Duration(seconds: 30));
          if (message is! SendPort) {
            throw StateError('Worker initialization failed.');
          }
          worker.requests = message;
        } finally {
          ready.close();
        }
      }
      return pool;
    } on Object {
      await pool.close();
      rethrow;
    }
  }

  @override
  String submit(Uint8List request) {
    if (_closed || request.length > maximumRequestBytes) {
      throw StateError('Invalid job.');
    }
    final healthy = _workers.where((worker) => worker.healthy).toList();
    if (healthy.isEmpty) throw StateError('Workers unavailable.');
    final (id, ticket) = _jobs.reserve();
    final worker = healthy[_nextWorker++ % healthy.length];
    worker.requests!.send((id, Uint8List.fromList(request)));
    return ticket;
  }

  @override
  JetJobResult? poll(String ticket) => _jobs.poll(ticket);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final worker in _workers) {
      worker.isolate.kill(priority: Isolate.immediate);
      if (!worker.exited.isCompleted) await worker.exited.future;
      worker.exitPort.close();
    }
    _results.close();
  }
}

Future<void> _runIoWorker(
  (SendPort, SendPort, JetWorkerInitializer, Object?, int, int, Duration)
  arguments,
) async {
  final (
    ready,
    results,
    initialize,
    configuration,
    maximumResultBytes,
    maximumJobs,
    timeout,
  ) = arguments;
  final JetWorkerHandler handler;
  try {
    handler = await initialize(configuration);
  } on Object {
    ready.send(null);
    return;
  }
  final requests = ReceivePort();
  var active = 0;
  var buffered = 0;
  var failed = false;

  void respond(int id, Uint8List? data) {
    if (failed) return;
    if (buffered >= maximumJobs) {
      failed = true;
      requests.close();
      return;
    }
    buffered++;
    try {
      results.send((
        id,
        data != null && data.length <= maximumResultBytes ? data : null,
      ));
    } on Object {
      failed = true;
      requests.close();
    } finally {
      buffered--;
    }
  }

  requests.listen((message) {
    final (id, bytes) = message as (int, Uint8List);
    if (failed || active >= maximumJobs) {
      respond(id, null);
      return;
    }
    active++;
    final operation = Future<Uint8List>.sync(() => handler(bytes));
    operation.then(
      (_) => active--,
      onError: (Object _, StackTrace _) => active--,
    );
    operation
        .timeout(timeout)
        .then(
          (data) => respond(id, data),
          onError: (Object _, StackTrace _) => respond(id, null),
        );
  });
  ready.send(requests.sendPort);
}
