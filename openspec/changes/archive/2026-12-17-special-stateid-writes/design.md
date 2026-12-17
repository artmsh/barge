## Context

barge's WRITE took only an open's or a lock's stateid, and its named-attribute WRITE refused the special values outright. RFC 8881 §8.2.3: "When this value [all ones] is used in WRITE or SETATTR, it is treated like the anonymous value." Linux nfsd's `check_special_stateids` lets the bypass value read past everything, and gives a write with either value the grace check and the deny-write share check.

## Goals / Non-Goals

**Goals:**
- The macOS write-back after its last CLOSE succeeds.
- Special stateids gain no access that the file's mode would refuse.

**Non-Goals:**
- Accepting a returned delegation's stateid (dk 1879 fix 3).

## Decisions

### One check for both values on writes
The read path's check gains a write form: no bypass shortcut, then grace (with `barge.deny` present), then the share check for deny-write. nfsd answers NFS4ERR_LOCKED for that share conflict. barge answers NFS4ERR_SHARE_DENIED, as its READ already does.

### The mode decides when no open does
An open's stateid proves that the open was granted write access, so WRITE makes no mode check with one. A special stateid proves nothing, so WRITE makes the data check that ALLOCATE makes, owner override included. SETATTR of size already truncates as the client's identity, so the kernel applies the mode. A named-attribute WRITE asks the file's mode, as its other named checks do.

## Risks / Trade-offs

- **A client without an open can write.** That is what §8.2.3 allows, and the mode and any deny-write open still apply.
