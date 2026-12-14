import 'dart:convert' show base64Url;
import 'dart:collection' show SplayTreeMap;
import 'dart:math' show Random;
import 'dart:typed_data';

enum JetJobState { waiting, data, error }

final class JetJobResult {
  final JetJobState state;
  final Uint8List? data;
  const JetJobResult(this.state, [this.data]);
}

final class _Job {
  final String ticket;
  int expires;
  JetJobResult result = const JetJobResult(JetJobState.waiting);
  _Job(this.ticket, this.expires);
}

/// Bounded, monotonic-time job storage. Tickets are bearer capabilities.
final class JetWorkerJobs {
  final int maximumJobs;
  final int maximumCachedBytes;
  final int timeoutMilliseconds;
  final int retentionMilliseconds;
  final int Function() now;
  final _random = Random.secure();
  final _jobs = <int, _Job>{};
  final _ids = <String, int>{};
  final _expiry = SplayTreeMap<int, List<int>>();
  var _nextId = 0;
  var _cachedBytes = 0;

  JetWorkerJobs({
    required this.now,
    this.maximumJobs = 256,
    this.maximumCachedBytes = 8 * 1024 * 1024,
    this.timeoutMilliseconds = 30_000,
    this.retentionMilliseconds = 30_000,
  }) {
    if (maximumJobs <= 0 ||
        maximumCachedBytes <= 0 ||
        timeoutMilliseconds <= 0 ||
        retentionMilliseconds <= 0) {
      throw ArgumentError();
    }
  }

  (int, String) reserve() {
    _expire();
    if (_jobs.length >= maximumJobs) {
      throw StateError('Worker capacity reached.');
    }
    final ticket = base64Url
        .encode(List.generate(32, (_) => _random.nextInt(256)))
        .replaceAll('=', '');
    final id = ++_nextId;
    _jobs[id] = _Job(ticket, now() + timeoutMilliseconds);
    _schedule(id, _jobs[id]!.expires);
    _ids[ticket] = id;
    return (id, ticket);
  }

  JetJobResult? poll(String ticket) {
    _expire();
    return _jobs[_ids[ticket]]?.result;
  }

  void complete(int id, Uint8List? data) {
    _expire();
    final job = _jobs[id];
    if (job == null || job.result.state != JetJobState.waiting) return;
    if (data == null || _cachedBytes + data.length > maximumCachedBytes) {
      job.result = const JetJobResult(JetJobState.error);
    } else {
      final owned = Uint8List.fromList(data);
      _cachedBytes += owned.length;
      job.result = JetJobResult(JetJobState.data, owned);
    }
    job.expires = now() + retentionMilliseconds;
    _schedule(id, job.expires);
  }

  void failWaiting() {
    for (final id in _jobs.keys.toList()) {
      complete(id, null);
    }
  }

  void _expire() {
    final timestamp = now();
    while (_expiry.isNotEmpty && _expiry.firstKey()! <= timestamp) {
      final deadline = _expiry.firstKey()!;
      final ids = _expiry.remove(deadline)!;
      for (final id in ids) {
        final job = _jobs[id];
        if (job == null || job.expires != deadline) continue;
        if (job.result.state == JetJobState.waiting) {
          job.result = const JetJobResult(JetJobState.error);
          job.expires = timestamp + retentionMilliseconds;
          _schedule(id, job.expires);
        } else {
          _cachedBytes -= job.result.data?.length ?? 0;
          _ids.remove(job.ticket);
          _jobs.remove(id);
        }
      }
    }
  }

  void _schedule(int id, int deadline) {
    (_expiry[deadline] ??= []).add(id);
  }
}

/// Length-prefixed IPC frames tolerate split and coalesced socket reads.
final class JetWorkerFrames {
  final int maximumResultBytes;
  Uint8List _stash = Uint8List(0);
  JetWorkerFrames(this.maximumResultBytes);

  List<(int, Uint8List?)> add(Uint8List chunk) {
    _stash = Uint8List.fromList([..._stash, ...chunk]);
    final results = <(int, Uint8List?)>[];
    var offset = 0;
    final view = ByteData.sublistView(_stash);
    while (_stash.length - offset >= 4) {
      final length = view.getUint32(offset);
      if (length < 9 || length > maximumResultBytes + 9) {
        throw const FormatException('Invalid worker frame.');
      }
      if (_stash.length - offset < length + 4) break;
      final id = view.getUint64(offset + 4);
      final status = _stash[offset + 12];
      if (status > 1 || (status == 1 && length != 9)) {
        throw const FormatException('Invalid worker status.');
      }
      results.add((
        id,
        status == 1
            ? null
            : Uint8List.fromList(
                _stash.sublist(offset + 13, offset + 4 + length),
              ),
      ));
      offset += 4 + length;
    }
    if (offset > 0) _stash = Uint8List.fromList(_stash.sublist(offset));
    return results;
  }

  static Uint8List encode(int id, Uint8List? data) {
    final bytes = Uint8List(13 + (data?.length ?? 0));
    ByteData.sublistView(bytes)
      ..setUint32(0, bytes.length - 4)
      ..setUint64(4, id);
    bytes[12] = data == null ? 1 : 0;
    if (data != null) bytes.setRange(13, bytes.length, data);
    return bytes;
  }
}
