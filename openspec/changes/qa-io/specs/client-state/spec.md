## ADDED Requirements

### Requirement: Operations without a session run alone
In a compound that does not start with SEQUENCE, EXCHANGE_ID, CREATE_SESSION, BIND_CONN_TO_SESSION, DESTROY_SESSION or DESTROY_CLIENTID SHALL be the only operation; with others behind it, it SHALL answer NFS4ERR_NOT_ONLY_OP and nothing SHALL run. Any other operation there SHALL answer NFS4ERR_OP_NOT_IN_SESSION, and a number the protocol does not define NFS4ERR_OP_ILLEGAL.

#### Scenario: REMOVE behind EXCHANGE_ID
- **WHEN** a client sends EXCHANGE_ID, PUTROOTFH and REMOVE in one compound
- **THEN** barge answers NFS4ERR_NOT_ONLY_OP, and neither the client nor the removal is recorded

### Requirement: Every request gets an answer
A compound barge can decode SHALL be answered with a status, not by closing the connection, except where data already announced cannot be sent. When the reply cannot hold even an error behind SEQUENCE, SEQUENCE SHALL answer NFS4ERR_REP_TOO_BIG, or NFS4ERR_REP_TOO_BIG_TO_CACHE when it does not fit the slot's cache, and SHALL NOT use up the slot's sequence id.

#### Scenario: Long tag
- **WHEN** a client sends a compound with a 5000-byte tag
- **THEN** SEQUENCE answers NFS4ERR_REP_TOO_BIG_TO_CACHE, nothing runs, and the connection stays usable

### Requirement: RPCSEC_GSS refused
barge has AUTH_SYS alone. EXCHANGE_ID with SP4_MACH_CRED SHALL answer NFS4ERR_INVAL, and with SP4_SSV NFS4ERR_ENCR_ALG_UNSUPP. CREATE_SESSION whose callbacks offer RPCSEC_GSS only SHALL answer NFS4ERR_ENCR_ALG_UNSUPP.

#### Scenario: Kerberos callbacks
- **WHEN** a client offers RPCSEC_GSS as the only callback security
- **THEN** CREATE_SESSION answers NFS4ERR_ENCR_ALG_UNSUPP and the connection stays usable
