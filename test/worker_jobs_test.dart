import 'dart:typed_data';

import 'package:jet_server/src/worker_jobs.dart';
import 'package:test/test.dart';

void main() {
  test('jobs are opaque capabilities with waiting/data/error and bounded retention', () {
    var now = 0;
    final jobs = JetWorkerJobs(
      now: () => now,
      maximumJobs: 2,
      timeoutMilliseconds: 100,
      retentionMilliseconds: 50,
    );
    final (id, ticket) = jobs.reserve();
    expect(ticket, matches(r'^[A-Za-z0-9_-]{43}$'));
    expect(jobs.poll(ticket)!.state, JetJobState.waiting);
    expect(jobs.poll('other'), isNull);
    final payload = Uint8List.fromList([42]);
    jobs.complete(id, payload);
    payload[0] = 0;
    expect(jobs.poll(ticket)!.data, [42]);
    jobs.complete(id, Uint8List.fromList([99]));
    expect(jobs.poll(ticket)!.data, [42]);
    now = 50;
    expect(jobs.poll(ticket), isNull);
  });

  test('timeouts and late results do not resurrect a job', () {
    var now = 0;
    final jobs = JetWorkerJobs(
      now: () => now,
      timeoutMilliseconds: 10,
      retentionMilliseconds: 5,
    );
    final (id, ticket) = jobs.reserve();
    now = 10;
    expect(jobs.poll(ticket)!.state, JetJobState.error);
    jobs.complete(id, Uint8List.fromList([42]));
    expect(jobs.poll(ticket)!.state, JetJobState.error);
    now = 15;
    expect(jobs.poll(ticket), isNull);
  });

  test('capacity and aggregate result bytes are enforced and reclaimed', () {
    var now = 0;
    final jobs = JetWorkerJobs(
      now: () => now,
      maximumJobs: 2,
      maximumCachedBytes: 2,
      retentionMilliseconds: 10,
    );
    final (first, _) = jobs.reserve();
    final (second, ticket) = jobs.reserve();
    expect(jobs.reserve, throwsStateError);
    jobs.complete(first, Uint8List.fromList([1, 2]));
    jobs.complete(second, Uint8List.fromList([3]));
    expect(jobs.poll(ticket)!.state, JetJobState.error);
    now = 10;
    final (third, next) = jobs.reserve();
    jobs.complete(third, Uint8List.fromList([4, 5]));
    expect(jobs.poll(next)!.data, [4, 5]);
  });

  test('failure does not overwrite completed results', () {
    final jobs = JetWorkerJobs(now: () => 0);
    final (id, ticket) = jobs.reserve();
    jobs.complete(id, Uint8List.fromList([1]));
    final (_, waiting) = jobs.reserve();
    jobs.failWaiting();
    expect(jobs.poll(ticket)!.data, [1]);
    expect(jobs.poll(waiting)!.state, JetJobState.error);
  });

  test('IPC decoder handles every split point and multiple frames', () {
    final first = JetWorkerFrames.encode(7, Uint8List.fromList([42, 3]));
    final second = JetWorkerFrames.encode(8, null);
    final bytes = Uint8List.fromList([...first, ...second]);
    for (var split = 0; split <= bytes.length; split++) {
      final decoder = JetWorkerFrames(16);
      final frames = [
        ...decoder.add(Uint8List.sublistView(bytes, 0, split)),
        ...decoder.add(Uint8List.sublistView(bytes, split)),
      ];
      expect(frames.length, 2);
      expect(frames.first.$1, 7);
      expect(frames.first.$2, [42, 3]);
      expect(frames.last.$1, 8);
      expect(frames.last.$2, isNull);
    }
  });

  test('IPC frame sizes and status are checked before accepting results', () {
    expect(
      () => JetWorkerFrames(1).add(JetWorkerFrames.encode(1, Uint8List(2))),
      throwsFormatException,
    );
    final bad = JetWorkerFrames.encode(1, null)..[12] = 9;
    expect(() => JetWorkerFrames(16).add(bad), throwsFormatException);
  });
}
