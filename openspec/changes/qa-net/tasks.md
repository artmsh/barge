# Tasks

## 1. Server

- [x] 1.1 Short requests and replies without a shared buffer; the time limit; limits per connection and address; buffers in turn (`src/transport.zig`)
- [x] 1.2 SO_KEEPALIVE on Linux and macOS
- [x] 1.3 Accept errors that pass are logged and waited out
- [x] 1.4 Tests: RP-08, RP-15, RP-16, HX-09, a unit test of the pool; `fuzz.py` with the default buffers
- [x] 1.5 1 MiB READs in the guest before and after

## 2. Install

- [x] 2.1 Exit code 3 from `promote.sh` through `deploy.py` and `install.sh`; the sequence not used up (DL-10)

## 3. Docs

- [x] 3.1 README.md (BUFFERS), docs/features.md, docs/qa/scenarios.md
