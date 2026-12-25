## 0.5.3

- Raise the default worker result limit from 4 KB to 1 MB.

## 0.5.2

- Limit request bodies to 512 KB and fix rejections below the limit.

## 0.5.1

- Fix empty request bodies with chunked transfer encoding.
- Fix requests timing out on Linux arm64.

## 0.5.0

- Add a Dart IO server and worker pool for non-Linux development.

## 0.4.0

- Add bounded asynchronous worker jobs with opaque polling tickets, expiration,
  native socketpair completion delivery, and worker exit supervision.
- Add application-owned epoll event sources while retaining synchronous handlers.
- Add worker integration tests and a native worker benchmark.
- Restore the guest-session WebSocket game example required by integration tests.

## 0.3.0

- Add optional WebSocket upgrades on the existing HTTP/epoll server and port.
- Make HTTP header lookup case-insensitive and trim trailing whitespace.

## 0.2.0

- Incremental HTTP parser waits for full headers and body before responding.
- Spurious wakeups no longer kill keep-alive connections.
- Fix epoll_event struct FFI layout to not collapse throughput under concurrency.

## 0.1.0

- Initial version.
