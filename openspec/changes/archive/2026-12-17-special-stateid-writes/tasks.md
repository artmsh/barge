## 1. Special stateids on writes

- [x] 1.1 A write form of the special-stateid check: grace with `barge.deny` present, then deny-write share conflicts (`extended.zig`)
- [x] 1.2 WRITE and SETATTR of size take the anonymous and bypass stateids; WRITE then makes the data check (`files.zig`)
- [x] 1.3 Named-attribute WRITE takes them too and asks the file's mode (`named.zig`)
- [x] 1.4 Tests: WRITE and SETATTR of size after the last CLOSE with either value; the mode, a deny-write open and grace refuse them; a closed open's stateid stays BAD_STATEID; named-attribute READ and WRITE with either value

## 2. Verification and docs

- [x] 2.1 `zig build test` on the Mac; the test binary for arm-linux-musleabi run on the NAS
- [x] 2.2 E2E: the dk 1879 load on a Mac mount without `namedattr` leaves no process in state U and logs no `bad_stateid`
- [x] 2.3 docs/features.md: origin dk 1879, linking the access-control spec
