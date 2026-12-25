import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart' show calloc;

import 'constants.dart';
import 'server_api.dart' show JetEventSource;
import 'syscall.dart' as sys;
import 'worker_jobs.dart';
import 'worker_pool_api.dart'
    show JetWorkerHandler, JetWorkerInitializer, JetWorkerPoolImplementation;

final class _Worker {
  final Isolate isolate;
  final SendPort requests;
  final Future<dynamic> exited;
  final ReceivePort exitPort;
  final int reader;
  final int writer;
  final JetWorkerFrames frames;
  bool healthy = true;
  _Worker(
    this.isolate,
    this.requests,
    this.exited,
    this.exitPort,
    this.reader,
    this.writer,
    this.frames,
  );
}

/// Async worker isolates with native result sockets, never a main-isolate callback.
final class LinuxJetWorkerPool implements JetWorkerPoolImplementation {
  final JetWorkerJobs _jobs;
  @override
  final int maximumRequestBytes;
  final List<_Worker> _workers;
  final _unclaimed = <(int, int)>[];
  Isolate? _watcher;
  SendPort? _watcherPort;
  ReceivePort? _watcherExit;
  Future<dynamic>? _watcherExited;
  final _scratch = calloc<ffi.Uint8>(64 * 1024);
  var _nextWorker = 0;
  var _closed = false;
  @override
  late final List<JetEventSource> eventSources = [
    for (final worker in _workers)
      JetEventSource(
        descriptor: worker.reader,
        onEvent: (events) => _receive(worker, events),
      ),
  ];

  LinuxJetWorkerPool._(this._jobs, this.maximumRequestBytes, this._workers);

  static Future<LinuxJetWorkerPool> start({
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
    final jobs = JetWorkerJobs(
      now: () => watch.elapsedMilliseconds,
      maximumJobs: maximumJobs,
      maximumCachedBytes: maximumCachedBytes,
      timeoutMilliseconds: timeout.inMilliseconds,
      retentionMilliseconds: retention.inMilliseconds,
    );
    final pool = LinuxJetWorkerPool._(jobs, maximumRequestBytes, []);
    try {
      final readyWatcher = ReceivePort();
      final exitWatcher = ReceivePort();
      pool._watcherExit = exitWatcher;
      pool._watcherExited = exitWatcher.first.catchError((Object _) => null);
      try {
        pool._watcher = await Isolate.spawn(
          _watchWorkers,
          readyWatcher.sendPort,
          onExit: exitWatcher.sendPort,
        );
        pool._watcherPort = await readyWatcher.first.timeout(
          const Duration(seconds: 30),
        ) as SendPort;
      } finally {
        readyWatcher.close();
      }
      for (var i = 0; i < workers; i++) {
        final (reader, writer) = sys.socketPair();
        pool._unclaimed.add((reader, writer));
        final ready = ReceivePort();
        final exit = ReceivePort();
        final exited = exit.first.catchError((Object _) => null);
        Isolate? isolate;
        try {
          final registered = ReceivePort();
          try {
            pool._watcherPort!.send((writer, registered.sendPort));
            await registered.first.timeout(const Duration(seconds: 30));
          } finally {
            registered.close();
          }
          isolate = await Isolate.spawn(_runWorker, (
            ready.sendPort,
            initialize,
            configuration,
            writer,
            maximumResultBytes,
            maximumJobs,
            timeout,
          ), onExit: exit.sendPort);
          isolate.addOnExitListener(pool._watcherPort!, response: writer);
          final port = await Future.any([ready.first, exited.then((_) => null)])
              .timeout(const Duration(seconds: 30));
          if (port is! SendPort) {
            throw StateError('Worker initialization failed.');
          }
          pool._workers.add(
            _Worker(
              isolate,
              port,
              exited,
              exit,
              reader,
              writer,
              JetWorkerFrames(maximumResultBytes),
            ),
          );
          pool._unclaimed.removeLast();
        } on Object {
          isolate?.kill(priority: Isolate.immediate);
          if (isolate != null) await exited;
          exit.close();
          rethrow;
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
    worker.requests.send((id, Uint8List.fromList(request)));
    return ticket;
  }

  @override
  JetJobResult? poll(String ticket) => _jobs.poll(ticket);

  bool _receive(_Worker worker, int events) {
    if (!worker.healthy) return false;
    try {
      // Bound IPC work per epoll turn so completions cannot starve HTTP clients.
      for (var read = 0; read < 16; read++) {
        final count = sys.recvInto(worker.reader, _scratch, 64 * 1024);
        if (count == 0) throw StateError('Worker disconnected.');
        if (count < 0) {
          final error = sys.errnoValue();
          if (error == 4) continue;
          if (error == 11) break;
          throw StateError('Worker receive failed.');
        }
        for (final (id, data) in worker.frames.add(
          Uint8List.fromList(_scratch.asTypedList(count)),
        )) {
          _jobs.complete(id, data);
        }
      }
      if ((events & (epollErr | epollHup | epollRdhup)) != 0) {
        throw StateError('Worker disconnected.');
      }
    } on Object {
      worker.healthy = false;
      _jobs.failWaiting();
    }
    return worker.healthy;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final worker in _workers) {
      worker.isolate.kill(priority: Isolate.immediate);
      await worker.exited;
    }
    _watcher?.kill(priority: Isolate.immediate);
    if (_watcher != null && _watcherExited != null) await _watcherExited;
    _watcherExit?.close();
    // The watcher must also exit before descriptor numbers can be recycled.
    for (final worker in _workers) {
      sys.closeFd(worker.reader);
      sys.closeFd(worker.writer);
      worker.exitPort.close();
    }
    for (final (reader, writer) in _unclaimed) {
      sys.closeFd(reader);
      sys.closeFd(writer);
    }
    calloc.free(_scratch);
  }
}

/// This isolate remains asynchronous even while the HTTP isolate blocks in epoll.
void _watchWorkers(SendPort ready) {
  final notifications = ReceivePort();
  final writers = <int>{};
  notifications.listen((message) {
    if (message is (int, SendPort)) {
      writers.add(message.$1);
      message.$2.send(null);
    } else if (message is int && writers.remove(message)) {
      sys.shutdownWriter(message);
    }
  });
  ready.send(notifications.sendPort);
}

Future<void> _runWorker(
  (SendPort, JetWorkerInitializer, Object?, int, int, int, Duration) arguments,
) async {
  final (ready, initialize, configuration, writer, maxBytes, maxJobs, timeout) =
      arguments;
  final JetWorkerHandler handler;
  try {
    handler = await initialize(configuration);
  } on Object {
    ready.send(null);
    return;
  }
  final requests = ReceivePort();
  var writing = Future<void>.value();
  var active = 0;
  var failed = false;
  var buffered = 0;
  void respond(int id, Uint8List? data) {
    if (failed) return;
    if (buffered >= maxJobs) {
      failed = true;
      sys.shutdownWriter(writer);
      requests.close();
      return;
    }
    buffered++;
    final frame = JetWorkerFrames.encode(id, data);
    writing = writing
        .then((_) async {
          if (failed) return;
          final native = calloc<ffi.Uint8>(frame.length);
          try {
            native.asTypedList(frame.length).setAll(0, frame);
            var offset = 0;
            while (offset < frame.length) {
              final count = sys.sendBuf(
                writer,
                native + offset,
                frame.length - offset,
              );
              if (count > 0) {
                offset += count;
              } else if (count < 0 && sys.errnoValue() == 4) {
                continue;
              } else if (count < 0 && sys.errnoValue() == 11) {
                await Future<void>.delayed(const Duration(milliseconds: 1));
              } else {
                throw StateError('Worker send failed.');
              }
            }
          } finally {
            calloc.free(native);
            buffered--;
          }
        })
        .catchError((Object _) {
          failed = true;
          sys.shutdownWriter(writer);
          requests.close();
        });
  }

  requests.listen((message) {
    final (id, bytes) = message as (int, Uint8List);
    if (failed || active >= maxJobs) {
      respond(id, null);
      return;
    }
    active++;
    final operation = Future<Uint8List>.sync(() => handler(bytes));
    // Timeouts cannot cancel arbitrary Futures: keep underlying concurrency bounded.
    operation.then(
      (_) {
        active--;
      },
      onError: (Object _, StackTrace _) {
        active--;
      },
    );
    operation
        .timeout(timeout)
        .then(
          (data) => respond(id, data.length <= maxBytes ? data : null),
          onError: (Object _, StackTrace _) => respond(id, null),
        );
  });
  ready.send(requests.sendPort);
}
