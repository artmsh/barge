## MODIFIED Requirements

### Requirement: Session slot reply cache
Each session SHALL have up to 64 slots: the client's request, capped by the server limit. A retry on the same slot and sequence id with the same arguments SHALL NOT run again. It SHALL get the cached reply if the original set `cachethis`, and NFS4ERR_RETRY_UNCACHED_REP otherwise. A `cachethis` reply over the negotiated cache limit (at most 4 KiB) SHALL get NFS4ERR_REP_TOO_BIG_TO_CACHE.

#### Scenario: Resend of a cached CLOSE
- **WHEN** a client resends a CLOSE sent with `cachethis` on the same slot and sequence id
- **THEN** it receives the cached reply and the close is not run twice

#### Scenario: Resend without cachethis
- **WHEN** a client resends a compound sent without `cachethis`
- **THEN** it gets SEQUENCE followed by RETRY_UNCACHED_REP, and nothing runs twice

#### Scenario: Small negotiated cache
- **WHEN** the client requests a 96-byte cache and asks to cache a larger OPEN create or READ
- **THEN** the reply reports REP_TOO_BIG_TO_CACHE and a retry gets the same refusal without any file creation
