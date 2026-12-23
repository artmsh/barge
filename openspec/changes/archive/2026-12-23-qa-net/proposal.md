## Why

The QA run of dk 2088 stopped barge for everyone from one client. All connections share 4 request-and-reply buffers, and a worker held one while a request arrived and while its reply left. Four connections that stopped in the middle of a request, or one client with a few unread 1 MiB READs (a laptop that goes to sleep), held all of them until TCP gave the connection up. Running out of file descriptors ended the accept loop and the process. A client that vanished without a word kept its connection, its 5 threads and its memory for good. And an install the NAS had refused as superseded was reported as deployed.

## What Changes

- One client no longer stops the others, whatever it stops doing. A shared buffer is taken later and given back earlier, a connection that holds one and moves no byte for 10 s is closed, and neither one connection nor one address can hold them all.
- BUFFERS 0 means WORKERS + 2 buffers, not WORKERS.
- A silent connection is probed by TCP keepalive.
- When accept runs out of descriptors or memory, barge logs it and goes on serving.
- An install refused as superseded has its own result, exit code 3, up to `tools/ci/install.sh`.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `read-path`: a stalled client does not stop the others.
- `nas-service`: vanished clients, and running out of descriptors.
- `delivery`: the result of a superseded install.

## Impact

- `src/transport.zig`, `src/main.zig`; Linux and macOS builds alike.
- About 4 MiB more address space with the default settings; resident only as far as it is used.
- `nas/openrc/promote.sh`, `tools/ci/deploy.py`, `tools/ci/install.sh`.
- README.md, docs/features.md, docs/qa/scenarios.md.
