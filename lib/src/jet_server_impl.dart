import 'dart:collection';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as ffi show calloc;

import 'buffer_pool.dart';
import 'chunked_body.dart';
import 'http_parser.dart';
import 'constants.dart';
import 'server_api.dart'
    show JetEventSource, JetServerImplementation, RequestHandler;
import 'syscall.dart' as sys;
import 'websocket.dart';

/// Per-connection receive stash. Holds bytes that arrived but have not yet
/// formed a complete request (fragmentation) or extra pipelined bytes.
final class _Conn {
  Uint8List buf = _emptyBytes;
  int start = 0;
  int end = 0;

  /// Decoding progress of the chunked request at [start], if any.
  ChunkedBody? chunkedBody;

  int get length => end - start;

  void ensure(int needed) {
    if (needed <= buf.length) return;
    var cap = buf.isEmpty ? 8192 : buf.length * 2;
    while (cap < needed) {
      cap *= 2;
    }
    if (cap > (1 << 20)) {
      throw const FormatException('header too large');
    }
    final next = Uint8List(cap);
    next.setRange(0, end - start, buf, start);
    end -= start;
    start = 0;
    buf = next;
  }

  void compact() {
    if (start == 0) return;
    if (start == end) {
      start = 0;
      end = 0;
      return;
    }
    buf.setRange(0, end - start, buf, start);
    end -= start;
    start = 0;
  }
}

final class _Pending {
  final Queue<Uint8List> chunks = Queue<Uint8List>();
  int offset = 0;
  int length = 0;
  bool closeAfter;

  _Pending(Uint8List bytes, {this.closeAfter = false, this.offset = 0}) {
    add(bytes);
    length -= offset;
  }

  void add(Uint8List bytes) {
    chunks.add(bytes);
    length += bytes.length;
  }
}

final class LinuxJetServer implements JetServerImplementation {
  final int port;
  final RequestHandler handler;
  final List<JetEventSource> eventSources;
  final void Function()? onListening;

  /// Optional WebSocket route/authentication hook. Returning null leaves the
  /// request with [handler]. Existing HTTP-only applications are unchanged.
  final WebSocketUpgradeHandler? webSocketHandler;

  final int maxEvents;
  final int backlog;
  final int bufferSize;
  final bool reusePort;
  final bool enableTcpFastOpen;
  final BufferPool _pool;
  final Map<int, WebSocketSession> _closingWebSockets = {};
  final List<int> _retiredFds = [];
  ffi.Pointer<ffi.Uint8> _httpSendPtr = ffi.nullptr;
  late Uint8List _httpSendView;
  late _WebSocketTransport _webSocketTransport;

  LinuxJetServer({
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
    BufferPool? pool,
  }) : _pool = pool ?? BufferPool(bufferSize: bufferSize, capacity: 16) {
    if (!Platform.isLinux) {
      throw UnsupportedError('JetServer targets Linux/WSL only.');
    }
  }

  /// Starts the blocking epoll loop. Call from a dedicated isolate for best throughput.
  @override
  Future<void> serve() {
    final serverFd = sys.socketTcp();
    if (serverFd < 0) {
      throw Exception('socket() failed errno=${sys.errnoValue()}');
    }
    sys.setSockOptInt(serverFd, solSocket, soReuseAddr, 1);
    if (reusePort) {
      sys.setSockOptInt(serverFd, solSocket, soReusePort, 1);
    }
    if (enableTcpFastOpen) {
      // Queue length 16 is a sane default; value 1 starves under burst.
      sys.setSockOptInt(serverFd, tcpLevel, tcpFastOpen, 16);
    }
    final rcBind = sys.bindAny(serverFd, port);
    if (rcBind != 0) {
      final e = sys.errnoValue();
      sys.closeFd(serverFd);
      throw Exception('bind(:$port) failed rc=$rcBind errno=$e');
    }
    final rcListen = sys.listenFd(serverFd, backlog);
    if (rcListen != 0) {
      final e = sys.errnoValue();
      sys.closeFd(serverFd);
      throw Exception('listen() failed rc=$rcListen errno=$e');
    }

    final epfd = sys.epollCreate();
    if (epfd < 0) {
      sys.closeFd(serverFd);
      throw Exception('epoll_create1 failed errno=${sys.errnoValue()}');
    }
    sys.epollAdd(epfd, serverFd, epollIn);
    final sources = <int, JetEventSource>{};
    for (final source in eventSources) {
      if (source.descriptor == serverFd ||
          sources.containsKey(source.descriptor) ||
          sys.epollAdd(epfd, source.descriptor, epollIn | epollRdhup) != 0) {
        sys.closeFd(serverFd);
        sys.closeFd(epfd);
        throw StateError('Cannot register event source.');
      }
      sources[source.descriptor] = source;
    }

    final events = sys.allocEvents(maxEvents);

    // Keep a reusable native fast path for small HTTP responses. WebSocket
    // frames and large HTTP responses can be sent directly from Dart storage.
    final recvSize = 64 * 1024;
    final recvPtr = ffi.calloc<ffi.Uint8>(recvSize);
    final recvView = recvPtr.asTypedList(recvSize);
    _httpSendPtr = ffi.calloc<ffi.Uint8>(64 * 1024);
    _httpSendView = _httpSendPtr.asTypedList(64 * 1024);
    final ctlEv = ffi.calloc<ffi.Uint8>(sys.epollEventStride);
    final optCell = ffi.calloc<ffi.Int32>();
    // Upgrades replace their HTTP state rather than retaining it for life.
    final conns = <int, Object>{};
    final pending = <int, _Pending>{};
    _webSocketTransport = _WebSocketTransport(
      this,
      epfd,
      ctlEv,
      conns,
      pending,
    );

    try {
      onListening?.call();
      _loop(
        epfd,
        serverFd,
        events,
        recvPtr,
        recvView,
        recvSize,
        ctlEv,
        optCell,
        conns,
        pending,
        sources,
      );
    } finally {
      for (final fd in conns.keys.toList()) {
        _closeClient(epfd, fd, conns, pending);
      }
      _closeRetiredFds();
      ffi.calloc.free(recvPtr);
      ffi.calloc.free(_httpSendPtr);
      _httpSendPtr = ffi.nullptr;
      _httpSendView = _emptyBytes;
      ffi.calloc.free(ctlEv);
      ffi.calloc.free(optCell);
      sys.freeEvents(events);
      sys.closeFd(serverFd);
      sys.closeFd(epfd);
      _pool.dispose();
    }
    return Future<void>.value();
  }

  void _loop(
    int epfd,
    int serverFd,
    ffi.Pointer<ffi.Uint8> events,
    ffi.Pointer<ffi.Uint8> recvPtr,
    Uint8List recvView,
    int recvSize,
    ffi.Pointer<ffi.Uint8> ctlEv,
    ffi.Pointer<ffi.Int32> optCell,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
    Map<int, JetEventSource> sources,
  ) {
    while (true) {
      var timeout = -1;
      if (_closingWebSockets.isNotEmpty) {
        final now = WebSocketSession.monotonicMilliseconds;
        for (final socket in _closingWebSockets.values) {
          final remaining = socket.closeDeadline! - now;
          final wait = remaining.clamp(0, 0x7fffffff);
          if (timeout < 0 || wait < timeout) timeout = wait;
        }
      }
      final n = sys.epollWait(epfd, events, maxEvents, timeout);
      for (var i = 0; i < n; i++) {
        final mask = sys.loadEventMask(events, i);
        final fd = sys.loadEventFd(events, i);
        if (fd == serverFd) {
          _drainAccept(epfd, ctlEv, optCell, serverFd, conns);
          continue;
        }
        final conn = conns[fd];
        // A callback may have disconnected another client whose event is
        // already in this batch. Do not resurrect that connection.
        if (conn == null) {
          // Ordinary HTTP/WebSocket events retain their original single lookup.
          final source = sources[fd];
          if (source != null && !source.onEvent(mask)) {
            sys.epollDel(epfd, fd);
            sources.remove(fd);
          }
          continue;
        }
        if ((mask & (epollErr | epollHup)) != 0) {
          _closeClient(epfd, fd, conns, pending);
          continue;
        }
        // Flush pending writes first (EPOLLOUT or IN|OUT).
        if ((mask & epollOut) != 0) {
          final done = _flushPending(epfd, fd, ctlEv, conns, pending);
          if (!identical(conns[fd], conn)) continue;
          if (!done && (conn is _Conn || (mask & epollIn) == 0)) {
            continue; // still blocked; keep EPOLLOUT armed.
          }
          // Pending drained: fall through to read if IN is also ready,
          // otherwise re-process any stashed pipelined bytes.
          if ((mask & epollIn) == 0) {
            final c = conns[fd];
            if (c is _Conn && c.length > 0) {
              _processStash(epfd, fd, c, conns, pending, ctlEv);
            }
            continue;
          }
        }
        if ((mask & (epollIn | epollRdhup)) != 0) {
          if (conn is WebSocketSession) {
            _handleWebSocketRead(
              epfd,
              fd,
              conn,
              conns,
              pending,
              recvPtr,
              recvView,
              recvSize,
            );
            continue;
          }
          _handleRead(
            epfd,
            fd,
            conn as _Conn,
            conns,
            pending,
            recvPtr,
            recvView,
            recvSize,
            ctlEv,
          );
        }
      }
      _expireWebSockets(epfd, conns, pending);
      _closeRetiredFds();
    }
  }

  void _expireWebSockets(
    int epfd,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
  ) {
    if (_closingWebSockets.isEmpty) return;
    final now = WebSocketSession.monotonicMilliseconds;
    final expired = _closingWebSockets.entries
        .where((entry) => entry.value.closeDeadline! <= now)
        .map((entry) => entry.key)
        .toList();
    for (final fd in expired) {
      _closeClient(epfd, fd, conns, pending);
    }
  }

  void _drainAccept(
    int epfd,
    ffi.Pointer<ffi.Uint8> ctlEv,
    ffi.Pointer<ffi.Int32> optCell,
    int serverFd,
    Map<int, Object> conns,
  ) {
    // Bound accept work so a connect flood cannot starve established players.
    for (var accepted = 0; accepted < maxEvents; accepted++) {
      final fd = sys.acceptConn(serverFd);
      if (fd < 0) {
        // EAGAIN / EWOULDBLOCK stops the loop.
        break;
      }
      // accept4 already applied SOCK_NONBLOCK; no fcntl round-trip needed.
      // Disable Nagle: tiny benchmark responses must not wait for ACKs.
      sys.setSockOptIntFast(fd, tcpLevel, tcpNoDelay, 1, optCell);
      if (sys.epollAddReuse(epfd, fd, epollIn | epollRdhup, ctlEv) != 0) {
        sys.closeFd(fd);
        continue;
      }
      // Track every accepted descriptor, but allocate receive storage lazily.
      conns[fd] = _Conn();
    }
  }

  void _handleWebSocketRead(
    int epfd,
    int fd,
    WebSocketSession session,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
    ffi.Pointer<ffi.Uint8> recvPtr,
    Uint8List recvView,
    int recvSize,
  ) {
    // Level-triggered epoll re-arms unread data. One bounded read per event
    // prevents a continuously writing peer from monopolizing the game worker.
    final count = sys.recvInto(fd, recvPtr, recvSize);
    if (count > 0) {
      session.addBytes(recvView, 0, count);
    } else if (count == 0 || sys.errnoValue() != eAgain) {
      _closeClient(epfd, fd, conns, pending);
    }
  }

  void _handleRead(
    int epfd,
    int fd,
    _Conn conn,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
    ffi.Pointer<ffi.Uint8> recvPtr,
    Uint8List recvView,
    int recvSize,
    ffi.Pointer<ffi.Uint8> ctlEv,
  ) {
    // While a previous response is still blocked, preserve order: don't
    // consume more input until the pending bytes drain.
    if (pending.containsKey(fd)) {
      return;
    }

    // Drain until EAGAIN (level-triggered, so a short drain is still safe,
    // but a full drain minimizes wakeups).
    while (true) {
      final rc = sys.recvInto(fd, recvPtr, recvSize);
      if (rc > 0) {
        try {
          conn.ensure(conn.end + rc);
        } catch (_) {
          _sendClose(epfd, fd, _tiny400, conns, pending, ctlEv);
          return;
        }
        conn.buf.setRange(conn.end, conn.end + rc, recvView, 0);
        conn.end += rc;
        if (rc < recvSize) {
          // Socket drained for now (heuristic + LT safety: LT re-fires if
          // more arrives, so stopping here is correct).
          break;
        }
        // rc == recvSize: buffer may hold more; loop to EAGAIN.
        // Guard against unbounded single-read growth (slowloris / huge body).
        if (conn.end - conn.start > (1 << 20)) {
          _sendClose(epfd, fd, _tiny400, conns, pending, ctlEv);
          return;
        }
      } else if (rc == 0) {
        _closeClient(epfd, fd, conns, pending);
        return;
      } else {
        final err = sys.errnoValue();
        if (err == eAgain) {
          break;
        }
        _closeClient(epfd, fd, conns, pending);
        return;
      }
    }

    if (conn.length == 0) {
      // Spurious wakeup: must NOT close a healthy keep-alive connection.
      return;
    }

    _processStash(epfd, fd, conn, conns, pending, ctlEv);
  }

  /// Parses and responds to every complete pipelined request in [conn].
  void _processStash(
    int epfd,
    int fd,
    _Conn conn,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
    ffi.Pointer<ffi.Uint8> ctlEv,
  ) {
    if (pending.containsKey(fd)) return;
    while (true) {
      // A blocked send returns immediately below. No pending-map lookup is
      // needed for every subsequent request in a pipeline.
      final start = conn.start;
      final end = conn.end;
      if (start == end) {
        conn.start = 0;
        conn.end = 0;
        return;
      }
      final headerEnd = findHeadersEnd(conn.buf, start, end);
      if (headerEnd < 0) {
        if (end - start > 64 * 1024) {
          _sendClose(epfd, fd, _tiny400, conns, pending, ctlEv);
          return;
        }
        conn.compact();
        return; // wait for more bytes.
      }
      ParsedHttpRequest parsed;
      try {
        parsed = parseNetworkRequest(
          conn.buf,
          start,
          headerEnd,
          detectUpgrade: webSocketHandler != null,
        );
      } catch (_) {
        _sendClose(epfd, fd, _tiny400, conns, pending, ctlEv);
        return;
      }
      var total = headerEnd + parsed.contentLength;
      if (parsed.isChunked) {
        final body = conn.chunkedBody ??= ChunkedBody(headerEnd - start);
        try {
          if (!body.decode(conn.buf, start, end)) {
            conn.compact();
            return; // wait for more chunks.
          }
          parsed = body.toRequest(
            conn.buf,
            start,
            parsed,
            detectUpgrade: webSocketHandler != null,
          );
        } catch (_) {
          _sendClose(epfd, fd, _tiny400, conns, pending, ctlEv);
          return;
        }
        total = start + body.consumed;
        conn.chunkedBody = null;
      }
      if (end < total) {
        // Body fragmented: wait for the rest. Cap abuse at 1MB.
        if (total - start > (1 << 20)) {
          _sendClose(epfd, fd, _tiny400, conns, pending, ctlEv);
          return;
        }
        try {
          conn.ensure(total - start + (end - start));
        } catch (_) {
          _sendClose(epfd, fd, _tiny400, conns, pending, ctlEv);
          return;
        }
        conn.compact();
        return;
      }

      // The parser returns a request implementing both interfaces. Reuse it
      // instead of allocating a second object and copying all the slices.
      final req = parsed;
      if (parsed.hasUpgradeHeaders &&
          _tryUpgrade(epfd, fd, conn, req, total, conns, pending, ctlEv)) {
        return;
      }
      Uint8List response;
      try {
        response = handler(req);
      } catch (_) {
        _sendClose(epfd, fd, _tiny500, conns, pending, ctlEv);
        return;
      }

      // Consume before sending so pipelined remainder survives a blocked send.
      conn.start = total;

      final st = _sendAll(
        epfd,
        fd,
        response,
        parsed.keepAlive,
        conns,
        pending,
        ctlEv,
      );
      if (st == _SendResult.closed) {
        return; // fd gone.
      }
      if (st == _SendResult.blocked) {
        return; // EPOLLOUT armed; remainder stays in conn.
      }
      // Sent fully.
      if (!parsed.keepAlive) {
        // RFC: ignore any pipelined bytes after a close-delimited response.
        _closeClient(epfd, fd, conns, pending);
        return;
      }
      // Loop: another pipelined request may already be in the buffer.
    }
  }

  // Keep closure creation and handshake processing out of the HTTP hot path.
  bool _tryUpgrade(
    int epfd,
    int fd,
    _Conn conn,
    HttpRequest request,
    int total,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
    ffi.Pointer<ffi.Uint8> ctlEv,
  ) {
    WebSocketUpgrade? upgrade;
    Uint8List handshake;
    try {
      upgrade = webSocketHandler!(request);
      if (upgrade == null) return false;
      handshake = webSocketHandshake(request, upgrade);
    } on WebSocketHandshakeException catch (error) {
      _sendClose(
        epfd,
        fd,
        error.statusCode == 426 ? _tiny426 : _tiny400,
        conns,
        pending,
        ctlEv,
      );
      return true;
    } catch (_) {
      _sendClose(epfd, fd, _tiny500, conns, pending, ctlEv);
      return true;
    }
    conn.start = total;
    final session = WebSocketSession(
      options: upgrade,
      transport: _webSocketTransport,
      id: fd,
    );
    conns[fd] = session;
    final result = _sendAll(
      epfd,
      fd,
      handshake,
      true,
      conns,
      pending,
      ctlEv,
      owned: true,
    );
    if (result == _SendResult.closed) return true;
    session.open();
    if (!session.isClosed) _consumeWebSocketStash(conn, session);
    return true;
  }

  void _consumeWebSocketStash(_Conn conn, WebSocketSession session) {
    final bytes = conn.buf;
    final start = conn.start;
    final end = conn.end;
    conn.buf = _emptyBytes;
    conn.start = 0;
    conn.end = 0;
    session.addBytes(bytes, start, end);
  }

  _SendResult _sendAll(
    int epfd,
    int fd,
    Uint8List data,
    bool keepAlive,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
    ffi.Pointer<ffi.Uint8> ctlEv, {
    bool owned = false,
  }) {
    if (data.isEmpty) {
      return _SendResult.ok;
    }
    if (!owned && data.length <= _httpSendView.length) {
      return _sendSmallHttp(epfd, fd, data, keepAlive, conns, pending, ctlEv);
    }
    var off = 0;
    while (off < data.length) {
      final rc = sys.sendBytes(
        fd,
        off == 0 ? data : Uint8List.sublistView(data, off),
      );
      if (rc > 0) {
        off += rc;
        continue;
      }
      final err = sys.errnoValue();
      if (err == eAgain) {
        // HTTP handlers may reuse/mutate their response buffer on the next
        // request. Protocol-owned frames can instead retain their storage.
        final tail = owned
            ? data
            : Uint8List.fromList(Uint8List.sublistView(data, off));
        pending[fd] = _Pending(
          tail,
          closeAfter: !keepAlive,
          offset: owned ? off : 0,
        );
        sys.epollModReuse(epfd, fd, epollIn | epollOut | epollRdhup, ctlEv);
        return _SendResult.blocked;
      }
      _closeClient(epfd, fd, conns, pending);
      return _SendResult.closed;
    }
    return _SendResult.ok;
  }

  _SendResult _sendSmallHttp(
    int epfd,
    int fd,
    Uint8List data,
    bool keepAlive,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
    ffi.Pointer<ffi.Uint8> ctlEv,
  ) {
    _httpSendView.setRange(0, data.length, data);
    var offset = 0;
    while (offset < data.length) {
      final sent = sys.sendBufAt(
        fd,
        _httpSendPtr,
        offset,
        data.length - offset,
      );
      if (sent > 0) {
        offset += sent;
      } else if (sys.errnoValue() == eAgain) {
        pending[fd] = _Pending(
          Uint8List.fromList(Uint8List.sublistView(data, offset)),
          closeAfter: !keepAlive,
        );
        sys.epollModReuse(epfd, fd, epollIn | epollOut | epollRdhup, ctlEv);
        return _SendResult.blocked;
      } else {
        _closeClient(epfd, fd, conns, pending);
        return _SendResult.closed;
      }
    }
    return _SendResult.ok;
  }

  /// Returns true when the pending queue fully drained.
  bool _flushPending(
    int epfd,
    int fd,
    ffi.Pointer<ffi.Uint8> ctlEv,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
  ) {
    final p = pending[fd];
    if (p == null) {
      return true;
    }
    while (p.chunks.isNotEmpty) {
      final bytes = p.chunks.first;
      final rc = sys.sendBytes(
        fd,
        p.offset == 0 ? bytes : Uint8List.sublistView(bytes, p.offset),
      );
      if (rc > 0) {
        p.offset += rc;
        p.length -= rc;
        if (p.offset == bytes.length) {
          p.chunks.removeFirst();
          p.offset = 0;
        }
        continue;
      }
      final err = sys.errnoValue();
      if (err == eAgain) {
        return false; // stay armed.
      }
      _closeClient(epfd, fd, conns, pending);
      return false;
    }
    pending.remove(fd);
    if (p.closeAfter) {
      _closeClient(epfd, fd, conns, pending);
      return false;
    }
    sys.epollModReuse(epfd, fd, epollIn | epollRdhup, ctlEv);
    return true;
  }

  void _sendClose(
    int epfd,
    int fd,
    Uint8List data,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
    ffi.Pointer<ffi.Uint8> ctlEv,
  ) {
    final st = _sendAll(epfd, fd, data, false, conns, pending, ctlEv);
    if (st == _SendResult.ok) {
      _closeClient(epfd, fd, conns, pending);
    }
    // blocked -> closeAfter pending will close on drain; closed -> already gone.
  }

  void _closeClient(
    int epfd,
    int fd,
    Map<int, Object> conns,
    Map<int, _Pending> pending,
  ) {
    final conn = conns.remove(fd);
    if (conn == null) return;
    // Unregister now but defer descriptor reuse until this entire batch has
    // drained: epoll_ctl(DEL) cannot retract events already copied by epoll_wait.
    if (epfd >= 0) {
      sys.epollDel(epfd, fd);
    }
    _retiredFds.add(fd);
    pending.remove(fd);
    _closingWebSockets.remove(fd);
    if (conn is WebSocketSession) conn.finish();
  }

  void _closeRetiredFds() {
    for (final fd in _retiredFds) {
      sys.closeFd(fd);
    }
    _retiredFds.clear();
  }
}

/// All established sessions share this transport and its small-frame scratch.
/// Fast sends allocate no frame; only blocked/large writes need owned storage.
final class _WebSocketTransport implements WebSocketTransport {
  final LinuxJetServer server;
  final int epfd;
  final ffi.Pointer<ffi.Uint8> ctlEv;
  final Map<int, Object> conns;
  final Map<int, _Pending> pending;
  final Uint8List scratch = Uint8List(4096);

  _WebSocketTransport(
    this.server,
    this.epfd,
    this.ctlEv,
    this.conns,
    this.pending,
  );

  @override
  int bufferedAmount(int id) => pending[id]?.length ?? 0;

  @override
  bool sendFrame(int id, int opcode, List<int> payload) {
    final length = webSocketFrameSize(payload.length);
    // Only typed data is guaranteed not to call application getters while
    // copying. A custom List can re-enter send(), so give it owned storage and
    // re-check connection/queue state after encoding, before touching the wire.
    if (payload is! Uint8List ||
        length > scratch.length ||
        pending.containsKey(id)) {
      final frame = encodeWebSocketFrame(opcode, payload);
      final connection = conns[id];
      if (connection is! WebSocketSession ||
          (opcode < 8 && !connection.isOpen)) {
        return false;
      }
      return sendPrepared(id, frame);
    }
    encodeWebSocketFrameInto(scratch, opcode, payload);
    final sent = sys.sendBytesLength(id, scratch, length);
    if (sent == length) return true;
    if (sent < 0 && sys.errnoValue() != eAgain) {
      abort(id);
      return false;
    }
    // Never retain shared scratch: slow readers own only the unsent suffix.
    final offset = sent < 0 ? 0 : sent;
    pending[id] = _Pending(
      Uint8List.fromList(Uint8List.sublistView(scratch, offset, length)),
    );
    sys.epollModReuse(epfd, id, epollIn | epollOut | epollRdhup, ctlEv);
    return true;
  }

  @override
  bool sendPrepared(int id, Uint8List frame) {
    final queued = pending[id];
    if (queued != null) {
      queued.add(frame);
      return true;
    }
    return server._sendAll(
          epfd,
          id,
          frame,
          true,
          conns,
          pending,
          ctlEv,
          owned: true,
        ) !=
        _SendResult.closed;
  }

  @override
  void close(int id) {
    final queued = pending[id];
    if (queued == null) {
      abort(id);
    } else {
      queued.closeAfter = true;
    }
  }

  @override
  void abort(int id) => server._closeClient(epfd, id, conns, pending);

  @override
  void closing(WebSocketSession session) =>
      server._closingWebSockets[session.id] = session;
}

enum _SendResult { ok, blocked, closed }

final Uint8List _emptyBytes = Uint8List(0);

final Uint8List _tiny400 = Uint8List.fromList(
  'HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
      .codeUnits,
);

final Uint8List _tiny500 = Uint8List.fromList(
  'HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
      .codeUnits,
);

final Uint8List _tiny426 = Uint8List.fromList(
  'HTTP/1.1 426 Upgrade Required\r\nSec-WebSocket-Version: 13\r\n'
          'Content-Length: 0\r\nConnection: close\r\n\r\n'
      .codeUnits,
);
