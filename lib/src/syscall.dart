import 'dart:ffi' as ffi;
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as ffi show calloc;

import 'constants.dart';

@pragma('vm:prefer-inline')
int _errno() => _errnoLocation().value;

final ffi.Pointer<ffi.Int32> Function() _errnoLocation = () {
  final libc = _openLibc();
  // glibc exposes __errno_location; musl uses __errno_location as well.
  return libc.lookupFunction<
    ffi.Pointer<ffi.Int32> Function(),
    ffi.Pointer<ffi.Int32> Function()
  >('__errno_location', isLeaf: true);
}();

ffi.DynamicLibrary _openLibc() {
  if (!Platform.isLinux) {
    throw UnsupportedError('This server targets Linux/WSL only.');
  }
  try {
    return ffi.DynamicLibrary.open('libc.so.6');
  } catch (_) {
    return ffi.DynamicLibrary.process();
  }
}

final ffi.DynamicLibrary _libc = _openLibc();

final class InAddr extends ffi.Struct {
  @ffi.Uint32()
  external int sAddr;
}

final class SockAddrIn extends ffi.Struct {
  @ffi.Uint16()
  external int sinFamily;

  @ffi.Uint16()
  external int sinPort;

  external InAddr sinAddr;

  @ffi.Array.multi([8])
  external ffi.Array<ffi.Uint8> sinZero;
}

final class EpollData extends ffi.Union {
  @ffi.Int32()
  external int fd;

  external ffi.Pointer<ffi.Void> ptr;

  @ffi.Uint64()
  external int u64;
}

/// NOTE: Linux packs `struct epoll_event` into 12 bytes on x86, but other
/// targets such as arm64 use natural alignment (16 bytes, data at offset 8).
/// Dart FFI structs always use natural alignment, which silently corrupts
/// events on x86-64. We therefore NEVER use [EpollEvent] for the events array:
/// the array is handled as raw bytes with the layout of the current ABI (see
/// [epollEventStride], [loadEventMask], [loadEventFd], [storeCtlEvent]).
final class EpollEvent extends ffi.Struct {
  @ffi.Uint32()
  external int events;

  external EpollData data;
}

final bool _packedEpollEvent =
    ffi.Abi.current() == ffi.Abi.linuxX64 ||
    ffi.Abi.current() == ffi.Abi.linuxIA32;

/// Kernel stride of `struct epoll_event`.
final int epollEventStride = _packedEpollEvent ? 12 : 16;

/// Kernel offset of `epoll_event.data`.
final int epollEventDataOffset = _packedEpollEvent ? 4 : 8;

typedef _SocketNative = ffi.Int32 Function(ffi.Int32, ffi.Int32, ffi.Int32);
typedef _SocketDart = int Function(int, int, int);

typedef _BindNative = ffi.Int32 Function(
  ffi.Int32,
  ffi.Pointer<SockAddrIn>,
  ffi.Uint32,
);
typedef _BindDart = int Function(int, ffi.Pointer<SockAddrIn>, int);

typedef _ListenNative = ffi.Int32 Function(ffi.Int32, ffi.Int32);
typedef _ListenDart = int Function(int, int);

typedef _Accept4Native = ffi.Int32 Function(
  ffi.Int32,
  ffi.Pointer<SockAddrIn>,
  ffi.Pointer<ffi.Uint32>,
  ffi.Int32,
);
typedef _Accept4Dart = int Function(
  int,
  ffi.Pointer<SockAddrIn>,
  ffi.Pointer<ffi.Uint32>,
  int,
);

typedef _CloseNative = ffi.Int32 Function(ffi.Int32);
typedef _CloseDart = int Function(int);

typedef _SetSockOptNative = ffi.Int32 Function(
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Pointer<ffi.Void>,
  ffi.Uint32,
);
typedef _SetSockOptDart = int Function(
  int,
  int,
  int,
  ffi.Pointer<ffi.Void>,
  int,
);

typedef _RecvNative = ffi.IntPtr Function(
  ffi.Int32,
  ffi.Pointer<ffi.Void>,
  ffi.UintPtr,
  ffi.Int32,
);
typedef _RecvDart = int Function(int, ffi.Pointer<ffi.Void>, int, int);

typedef _SendNative = ffi.IntPtr Function(
  ffi.Int32,
  ffi.Pointer<ffi.Void>,
  ffi.UintPtr,
  ffi.Int32,
);
typedef _SendDart = int Function(int, ffi.Pointer<ffi.Void>, int, int);

typedef _FcntlNative = ffi.Int32 Function(ffi.Int32, ffi.Int32, ffi.Int32);
typedef _FcntlDart = int Function(int, int, int);

typedef _EpollCreateNative = ffi.Int32 Function(ffi.Int32);
typedef _EpollCreateDart = int Function(int);

typedef _EpollCtlNative = ffi.Int32 Function(
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Pointer<ffi.Void>,
);
typedef _EpollCtlDart = int Function(int, int, int, ffi.Pointer<ffi.Void>);

typedef _EpollWaitNative = ffi.Int32 Function(
  ffi.Int32,
  ffi.Pointer<ffi.Void>,
  ffi.Int32,
  ffi.Int32,
);
typedef _EpollWaitDart = int Function(int, ffi.Pointer<ffi.Void>, int, int);

typedef _HtonsNative = ffi.Uint16 Function(ffi.Uint16);
typedef _HtonsDart = int Function(int);

final _SocketDart _socket = _libc.lookupFunction<_SocketNative, _SocketDart>(
  'socket',
);
final _BindDart _bind = _libc.lookupFunction<_BindNative, _BindDart>('bind');
final _ListenDart _listen = _libc.lookupFunction<_ListenNative, _ListenDart>(
  'listen',
);
final _Accept4Dart _accept4 = _libc
    .lookupFunction<_Accept4Native, _Accept4Dart>('accept4', isLeaf: true);
final _CloseDart _close = _libc.lookupFunction<_CloseNative, _CloseDart>(
  'close',
);
final _SetSockOptDart _setsockopt = _libc
    .lookupFunction<_SetSockOptNative, _SetSockOptDart>('setsockopt');
final _RecvDart _recv = _libc.lookupFunction<_RecvNative, _RecvDart>(
  'recv',
  isLeaf: true,
);
final _SendDart _send = _libc.lookupFunction<_SendNative, _SendDart>('send');
final _FcntlDart _fcntl = _libc.lookupFunction<_FcntlNative, _FcntlDart>(
  'fcntl',
);
final _EpollCreateDart _epollCreate1 = _libc
    .lookupFunction<_EpollCreateNative, _EpollCreateDart>('epoll_create1');
final _EpollCtlDart _epollCtl = _libc
    .lookupFunction<_EpollCtlNative, _EpollCtlDart>('epoll_ctl', isLeaf: true);
final _EpollWaitDart _epollWait = _libc
    .lookupFunction<_EpollWaitNative, _EpollWaitDart>('epoll_wait');
final _HtonsDart _htons = _libc.lookupFunction<_HtonsNative, _HtonsDart>(
  'htons',
);

final _socketpair = _libc
    .lookupFunction<
      ffi.Int32 Function(
        ffi.Int32,
        ffi.Int32,
        ffi.Int32,
        ffi.Pointer<ffi.Int32>,
      ),
      int Function(int, int, int, ffi.Pointer<ffi.Int32>)
    >('socketpair');
final _shutdown = _libc
    .lookupFunction<
      ffi.Int32 Function(ffi.Int32, ffi.Int32),
      int Function(int, int)
    >('shutdown');

void shutdownWriter(int fd) {
  _shutdown(fd, 1);
}

/// Nonblocking local IPC endpoints, shared by isolates in the same process.
(int, int) socketPair() {
  final descriptors = ffi.calloc<ffi.Int32>(2);
  try {
    if (_socketpair(
          1,
          sockStream | sockNonBlock | sockCloExec,
          0,
          descriptors,
        ) !=
        0) {
      throw StateError('socketpair() failed errno=${errnoValue()}');
    }
    return (descriptors[0], descriptors[1]);
  } finally {
    ffi.calloc.free(descriptors);
  }
}

@pragma('vm:always-consider-inlining')
int closeFd(int fd) => _close(fd);

@pragma('vm:always-consider-inlining')
int socketTcp() => _socket(afInet, sockStream | sockNonBlock | sockCloExec, 0);

@pragma('vm:always-consider-inlining')
int htons(int port) => _htons(port);

int bindAny(int fd, int port) {
  final addr = ffi.calloc<SockAddrIn>();
  addr.ref
    ..sinFamily = afInet
    ..sinPort = htons(port)
    ..sinAddr.sAddr = inaddrAny;
  for (var i = 0; i < 8; i++) {
    addr.ref.sinZero[i] = 0;
  }
  final rc = _bind(fd, addr, ffi.sizeOf<SockAddrIn>());
  ffi.calloc.free(addr);
  return rc;
}

int listenFd(int fd, int backlog) => _listen(fd, backlog);

@pragma('vm:always-consider-inlining')
int setNonBlocking(int fd) {
  final flags = _fcntl(fd, fGetFl, 0);
  if (flags < 0) return flags;
  return _fcntl(fd, fSetFl, flags | oNonBlock);
}

int setSockOptInt(int fd, int level, int opt, int value) {
  final ptr = ffi.calloc<ffi.Int32>();
  ptr.value = value;
  final rc = _setsockopt(fd, level, opt, ptr.cast(), ffi.sizeOf<ffi.Int32>());
  ffi.calloc.free(ptr);
  return rc;
}

/// Fast variant reusing a caller-provided Int32 cell (avoids malloc per call).
@pragma('vm:always-consider-inlining')
int setSockOptIntFast(
  int fd,
  int level,
  int opt,
  int value,
  ffi.Pointer<ffi.Int32> cell,
) {
  cell.value = value;
  return _setsockopt(fd, level, opt, cell.cast(), ffi.sizeOf<ffi.Int32>());
}

int acceptConn(int serverFd) {
  return _accept4(
    serverFd,
    ffi.nullptr.cast(),
    ffi.nullptr.cast(),
    sockCloExec | sockNonBlock,
  );
}

@pragma('vm:always-consider-inlining')
int epollCreate() => _epollCreate1(0);

/// Kernel-layout scratch reuse: caller passes a preallocated buffer
/// of at least [epollEventStride] bytes.
@pragma('vm:always-consider-inlining')
int epollAddReuse(
  int epfd,
  int fd,
  int events,
  ffi.Pointer<ffi.Uint8> scratch,
) {
  storeCtlEvent(scratch, events, fd);
  return _epollCtl(epfd, epollCtlAdd, fd, scratch.cast());
}

@pragma('vm:always-consider-inlining')
int epollModReuse(
  int epfd,
  int fd,
  int events,
  ffi.Pointer<ffi.Uint8> scratch,
) {
  storeCtlEvent(scratch, events, fd);
  return _epollCtl(epfd, epollCtlMod, fd, scratch.cast());
}

int epollAdd(int epfd, int fd, int events) {
  final scratch = ffi.calloc<ffi.Uint8>(epollEventStride);
  storeCtlEvent(scratch, events, fd);
  final rc = _epollCtl(epfd, epollCtlAdd, fd, scratch.cast());
  ffi.calloc.free(scratch);
  return rc;
}

int epollMod(int epfd, int fd, int events) {
  final scratch = ffi.calloc<ffi.Uint8>(epollEventStride);
  storeCtlEvent(scratch, events, fd);
  final rc = _epollCtl(epfd, epollCtlMod, fd, scratch.cast());
  ffi.calloc.free(scratch);
  return rc;
}

int epollDel(int epfd, int fd) =>
    _epollCtl(epfd, epollCtlDel, fd, ffi.nullptr.cast());

int epollWait(
  int epfd,
  ffi.Pointer<ffi.Uint8> events,
  int maxEvents,
  int timeoutMs,
) {
  return _epollWait(epfd, events.cast(), maxEvents, timeoutMs);
}

/// Writes a kernel-layout control event (events u32, fd i32, zero u32).
@pragma('vm:always-consider-inlining')
void storeCtlEvent(ffi.Pointer<ffi.Uint8> scratch, int events, int fd) {
  scratch.cast<ffi.Uint32>().value = events;
  (scratch + epollEventDataOffset).cast<ffi.Int32>().value = fd;
  (scratch + epollEventDataOffset + 4).cast<ffi.Uint32>().value = 0;
}

/// Reads the events mask of batch entry [i].
@pragma('vm:always-consider-inlining')
int loadEventMask(ffi.Pointer<ffi.Uint8> base, int i) =>
    (base + i * epollEventStride).cast<ffi.Uint32>().value;

/// Reads the fd of batch entry [i].
@pragma('vm:always-consider-inlining')
int loadEventFd(ffi.Pointer<ffi.Uint8> base, int i) =>
    (base + epollEventDataOffset + i * epollEventStride)
        .cast<ffi.Int32>()
        .value;

@pragma('vm:always-consider-inlining')
int recvInto(int fd, ffi.Pointer<ffi.Uint8> buf, int len) =>
    _recv(fd, buf.cast(), len, 0);

int sendBuf(
  int fd,
  ffi.Pointer<ffi.Uint8> buf,
  int len, {
  int flags = msgNoSignal,
}) => _send(fd, buf.cast(), len, flags);

/// Send from [offset] within the native buffer.
@pragma('vm:always-consider-inlining')
int sendBufAt(
  int fd,
  ffi.Pointer<ffi.Uint8> base,
  int offset,
  int len, {
  int flags = msgNoSignal,
}) => _send(fd, (base + offset).cast(), len, flags);

// Only use leaf calls for nonblocking operations. In particular epoll_wait
// must remain non-leaf so it does not hold up GC while waiting for clients.
@ffi.Native<
  ffi.IntPtr Function(ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.UintPtr, ffi.Int32)
>(symbol: 'send', isLeaf: true)
external int _sendBytes(
  int fd,
  ffi.Pointer<ffi.Uint8> bytes,
  int length,
  int flags,
);

/// The VM pins the typed data for this leaf call. No scratch copy or native
/// allocation is needed, and the kernel never retains the pointer after send.
@pragma('vm:prefer-inline')
int sendBytes(int fd, Uint8List bytes) =>
    _sendBytes(fd, bytes.address, bytes.length, msgNoSignal);

/// Sends a prefix of reusable scratch storage without allocating a view.
@pragma('vm:prefer-inline')
int sendBytesLength(int fd, Uint8List bytes, int length) =>
    _sendBytes(fd, bytes.address, length, msgNoSignal);

int errnoValue() => _errno();

ffi.Pointer<ffi.Uint8> allocEvents(int count) =>
    ffi.calloc<ffi.Uint8>(count * epollEventStride);

void freeEvents(ffi.Pointer<ffi.Uint8> ptr) => ffi.calloc.free(ptr);
