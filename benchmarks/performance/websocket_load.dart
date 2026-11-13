import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// Without RATE, send the next message after each echo (closed loop).
// With RATE, send that many messages/second/connection, in synchronized bursts.
// Compile separately: client CPU is not server throughput in isolation.
Future<void> main(List<String> arguments) async {
  if (arguments.length < 4 || arguments.length > 5) {
    stderr.writeln(
      'Usage: websocket_load URL CONNECTIONS SECONDS BYTES [RATE]',
    );
    exitCode = 64;
    return;
  }
  final url = arguments[0];
  final connections = int.parse(arguments[1]);
  final seconds = int.parse(arguments[2]);
  final payload = Uint8List(int.parse(arguments[3]));
  final rate = arguments.length == 5 ? int.parse(arguments[4]) : null;
  if (connections < 1 || seconds < 1 || (rate != null && rate < 1)) {
    throw ArgumentError('Connections, seconds and rate must be positive');
  }
  var count = 0;
  var sent = 0;
  var active = false;
  var stopping = false;
  final watch = Stopwatch();
  final latencies = <int>[];
  final scheduled = <Queue<int>>[];
  final sockets = <WebSocket>[];
  final subscriptions = <StreamSubscription<dynamic>>[];
  Object? failure;
  try {
    for (var i = 0; i < connections; i++) {
      final pending = Queue<int>();
      final socket = await WebSocket.connect(url)
          .timeout(const Duration(seconds: 10));
      sockets.add(socket);
      subscriptions.add(
        socket.listen(
          (dynamic message) {
            if (message is! List<int> ||
                message.length != payload.length ||
                message.any((byte) => byte != 0)) {
              failure = StateError('Invalid echo');
              return;
            }
            if (active) {
              count++;
              if (rate != null) {
                if (pending.isEmpty) {
                  failure = StateError('Unexpected echo');
                  return;
                }
                latencies.add(
                  watch.elapsedMicroseconds - pending.removeFirst(),
                );
              }
            }
            if (rate == null && !stopping) socket.add(payload);
          },
          onError: (Object error) {
            failure = error;
          },
          onDone: () {
            if (!stopping) {
              failure = StateError('Connection closed during load');
            }
          },
        ),
      );
      // The queue belongs to this connection, preserving the scheduled send time
      // even if an echo takes longer than a pacing interval.
      if (rate != null) scheduled.add(pending);
    }
    if (rate == null) {
      for (final socket in sockets) {
        socket.add(payload);
      }
      await Future<void>.delayed(const Duration(seconds: 1));
      active = true;
      watch.start();
      await Future<void>.delayed(Duration(seconds: seconds));
    } else {
      active = true;
      watch.start();
      for (var tick = 0; tick < seconds * rate && failure == null; tick++) {
        final target = tick * 1000000 ~/ rate;
        await _waitUntil(watch, target);
        for (var i = 0; i < sockets.length; i++) {
          scheduled[i].add(target);
          sockets[i].add(payload);
          sent++;
        }
      }
      await _waitUntil(watch, seconds * 1000000);
    }
    final elapsed = watch.elapsedMicroseconds;
    if (rate != null) {
      // Count all replies, but never hide late replies by extending the offered
      // load duration. Latency includes client scheduling delay (no omission).
      final deadline = elapsed + 5000000;
      while (count < sent &&
          failure == null &&
          watch.elapsedMicroseconds < deadline) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      if (count != sent) {
        failure ??= StateError('Missing echoes: $count / $sent');
      }
      if (elapsed > seconds * 1020000) {
        failure ??= StateError(
          'Load generator could not maintain the requested rate',
        );
      }
    }
    watch.stop();
    active = false;
    if (count == 0) throw StateError('No WebSocket echoes received');
    latencies.sort();
    stdout.writeln(
      jsonEncode({
        'messages': count,
        'seconds': elapsed / 1000000,
        'messages_per_second': count * 1000000 / elapsed,
        'connections': connections,
        'payload_bytes': payload.length,
        if (rate != null) ...{
          'requested_rate_per_connection': rate,
          'sent': sent,
          'missing': sent - count,
          'p99_scheduled_latency_ms':
              latencies[(latencies.length * .99).ceil() - 1] / 1000,
          'max_scheduled_latency_ms': latencies.last / 1000,
        },
        'error': failure?.toString(),
      }),
    );
    if (failure != null) throw failure!;
  } finally {
    stopping = true;
    await Future.wait(sockets.map((socket) => socket.close()))
        .timeout(const Duration(seconds: 10));
    await Future.wait(
      subscriptions.map((subscription) => subscription.cancel()),
    );
  }
}

Future<void> _waitUntil(Stopwatch watch, int microseconds) async {
  while (watch.elapsedMicroseconds < microseconds) {
    await Future<void>.delayed(
      Duration(microseconds: microseconds - watch.elapsedMicroseconds),
    );
  }
}
