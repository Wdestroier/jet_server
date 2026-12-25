library;

import 'dart:io' show Platform;
import 'dart:typed_data';

import 'src/jet_server_impl.dart' show LinuxJetServer;
import 'src/jet_server_io.dart' show IoJetServer;
import 'src/server_api.dart'
    show JetEventSource, JetServerImplementation, RequestHandler;
import 'src/websocket.dart' show WebSocketUpgradeHandler;
import 'src/worker_pool.dart' show LinuxJetWorkerPool;
import 'src/worker_pool_api.dart'
    show JetWorkerInitializer, JetWorkerPoolImplementation;
import 'src/worker_pool_io.dart' show IoJetWorkerPool;
import 'src/worker_jobs.dart' show JetJobResult;

export 'src/http_parser.dart'
    show
        HttpRequest,
        Slice,
        ParsedRequest,
        findHeadersEnd,
        parseOne,
        parseHttpRequest;
export 'src/server_api.dart' show JetEventSource, RequestHandler;
export 'src/websocket.dart'
    show
        JetWebSocket,
        WebSocketMessage,
        WebSocketUpgrade,
        WebSocketUpgradeHandler;
export 'src/worker_jobs.dart' show JetJobState, JetJobResult;
export 'src/worker_pool_api.dart' show JetWorkerHandler, JetWorkerInitializer;

/// Selects the optimized native server on Linux and the Dart IO server
/// elsewhere. The Dart IO implementation is intended for local development.
final class JetServer {
  final int port;
  final RequestHandler handler;
  final List<JetEventSource> eventSources;
  final void Function()? onListening;
  final WebSocketUpgradeHandler? webSocketHandler;
  final int maxEvents;
  final int backlog;
  final int bufferSize;
  final bool reusePort;
  final bool enableTcpFastOpen;
  final JetServerImplementation _implementation;

  JetServer({
    required this.handler,
    this.eventSources = const [],
    this.onListening,
    this.webSocketHandler,
    this.port = 3000,
    this.maxEvents = 4096,
    this.backlog = 4096,
    this.bufferSize = 8192,
    this.reusePort = true,
    this.enableTcpFastOpen = true,
  }) : _implementation = Platform.isLinux
           ? LinuxJetServer(
               handler: handler,
               eventSources: eventSources,
               onListening: onListening,
               webSocketHandler: webSocketHandler,
               port: port,
               maxEvents: maxEvents,
               backlog: backlog,
               bufferSize: bufferSize,
               reusePort: reusePort,
               enableTcpFastOpen: enableTcpFastOpen,
             )
           : IoJetServer(
               handler: handler,
               eventSources: eventSources,
               onListening: onListening,
               webSocketHandler: webSocketHandler,
               port: port,
               backlog: backlog,
             );

  /// Runs until the server is stopped. The Linux implementation retains its
  /// blocking epoll loop; the Dart IO implementation returns a Future.
  Future<void> serve() => _implementation.serve();
}

/// Selects the native socketpair worker pool on Linux and an isolate-message
/// worker pool on other platforms.
final class JetWorkerPool {
  final JetWorkerPoolImplementation _implementation;

  JetWorkerPool._(this._implementation);

  int get maximumRequestBytes => _implementation.maximumRequestBytes;
  List<JetEventSource> get eventSources => _implementation.eventSources;

  static Future<JetWorkerPool> start({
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
    final implementation = Platform.isLinux
        ? await LinuxJetWorkerPool.start(
            initialize: initialize,
            configuration: configuration,
            workers: workers,
            maximumJobs: maximumJobs,
            maximumRequestBytes: maximumRequestBytes,
            maximumResultBytes: maximumResultBytes,
            maximumCachedBytes: maximumCachedBytes,
            timeout: timeout,
            retention: retention,
          )
        : await IoJetWorkerPool.start(
            initialize: initialize,
            configuration: configuration,
            workers: workers,
            maximumJobs: maximumJobs,
            maximumRequestBytes: maximumRequestBytes,
            maximumResultBytes: maximumResultBytes,
            maximumCachedBytes: maximumCachedBytes,
            timeout: timeout,
            retention: retention,
          );
    return JetWorkerPool._(implementation);
  }

  String submit(Uint8List request) => _implementation.submit(request);

  JetJobResult? poll(String ticket) => _implementation.poll(ticket);

  Future<void> close() => _implementation.close();
}
