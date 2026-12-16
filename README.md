Experimental high-performance HTTP/1.1 and WebSocket server for Linux/WSL built with Dart FFI and epoll. Other platforms select a slower `dart:io` implementation intended for local development.

## Asynchronous work without blocking the HTTP handler

`JetWorkerPool.start` initializes a bounded pool before `JetServer.serve()`.
Submit owned request bytes and return the opaque ticket immediately. On Linux,
register `pool.eventSources` so epoll receives worker completions through
nonblocking native sockets. The development worker pool on other platforms
delivers completions through isolate messages and returns an empty
`pool.eventSources` list. `pool.poll(ticket)` returns `waiting`, `data`, `error`,
or null for an unknown/expired ticket. Treat tickets as bearer secrets and
protect their transport.

```dart
Future<JetWorkerHandler> initialize(Object? configuration) async =>
    (Uint8List request) async {
      // Perform asynchronous I/O here, in the worker isolate.
      return request;
    };

// Before entering the server loop:
final pool = await JetWorkerPool.start(initialize: initialize);
final server = JetServer(
  eventSources: pool.eventSources,
  handler: handleRequest, // Synchronous: submit jobs or poll existing tickets.
);
try {
  await server.serve();
} finally {
  await pool.close(); // Only after the server stops using the event sources.
}
```

The Linux implementation retains its blocking epoll loop. The `dart:io`
development implementation is asynchronous, supports HTTP and ordinary
WebSocket messages, and does not support native event sources or custom WebSocket
ping frames. It intentionally does not match Linux performance.

Use top-level/static initializers and sendable configuration. Timeouts cannot
cancel arbitrary Futures: underlying work still counts toward the worker's
concurrency limit until it finishes. Defaults retain up to 256 job records,
including completed results, for 30 seconds after completion, with at most 8 MiB
of result bytes. Tune capacity together with retention; overload rejects new jobs.
Tickets are process-local, non-durable, and need affinity if using multiple server
processes. Retrying a submission can repeat work: use application idempotency for
non-idempotent operations. `workers` does not pin isolates to CPU cores; the pool
also uses a small asynchronous supervisor isolate for worker-exit notifications.

`example/game_server.dart` demonstrates guest-session cookies and validated
WebSocket broadcasts on one port. It is a local demo, not production user
authentication; deployments need HTTPS/WSS and secure cookies.

## Benchmark inside WSL:

Run these from Windows terminal (PowerShell, not Command Prompt):

Install Dart and tools (once):
```bash
wsl -d Ubuntu sh -c "sudo apt-get update -y && sudo apt-get install -y curl gnupg wrk && curl -fsSL https://dl-ssl.google.com/linux/linux_signing_key.pub | sudo gpg --dearmor -o /usr/share/keyrings/dart.gpg && echo 'deb [signed-by=/usr/share/keyrings/dart.gpg] https://storage.googleapis.com/download.dartlang.org/linux/debian stable main' | sudo tee /etc/apt/sources.list.d/dart_stable.list > /dev/null && sudo apt-get update -y && sudo apt-get install -y dart"
```

Check if Dart is installed:
```bash
wsl -d Ubuntu sh -c "dart --version"
```

Build benchmark runner:
```bash
wsl -d Ubuntu sh -c "cd /mnt/c/Users/YourUser/Desktop/jet_server/jet_server/benchmark/jet_vs_shelf && dart pub get && dart compile exe bin/run.dart -o build/run"
```

Run jet_server (first shell, keep open):
```bash
wsl -d Ubuntu sh -c "cd /mnt/c/Users/Wdest/Desktop/jet_server/jet_server/benchmark/jet_vs_shelf && ./build/run --server=jet --port=3001"
```

Run shelf (second shell, keep open):
```bash
wsl -d Ubuntu sh -c "cd /mnt/c/Users/Wdest/Desktop/jet_server/jet_server/benchmark/jet_vs_shelf && ./build/run --server=shelf --port=3002"
```

Benchmark with [wrk](https://github.com/wg/wrk) (third shell):
```bash
wsl -d Ubuntu sh -c "wrk -H 'Connection: keep-alive' -c 256 -t 16 -d 30s http://localhost:3001/"
wsl -d Ubuntu sh -c "wrk -H 'Connection: keep-alive' -c 256 -t 16 -d 30s http://localhost:3002/"
```

Benchmark results:

Now available in [The Benchmarker](https://web-frameworks-benchmark.netlify.app).
