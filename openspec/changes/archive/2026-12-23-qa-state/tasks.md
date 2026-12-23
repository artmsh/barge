# Tasks

- [x] 1.1 Callbacks written by the connection's thread; the slot freed after a lease; recalls go on with the next session
- [x] 1.2 `barge.boot`; `barge.deny` with the longer lease; grace and a client that restarts in it
- [x] 1.3 OPEN: recall before share access is granted, truncation last, claims and access bits refused
- [x] 1.4 EXCHANGE_ID with another verifier confirmed by CREATE_SESSION
- [x] 1.5 Locks: last byte, one state per lock-owner and open, LOCKT types, old seqids
- [x] 1.6 Tests green on macOS, 64-bit ARM Linux and the NAS's build; `simulate.py` no longer avoids these gaps
- [x] 1.7 docs/features.md: why callbacks leave the lock, why OPEN recalls, the boot number
- [x] 1.8 `openspec validate --strict` and archive
