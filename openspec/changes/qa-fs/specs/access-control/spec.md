## ADDED Requirements

### Requirement: Root without a squash
Where no squash applies and barge runs as root, the mode checks on its operations SHALL let it pass whatever the mode, as root passes them on the NAS. ACCESS SHALL grant execute on a file only if its mode has an execute bit.

#### Scenario: Directory without mode bits
- **GIVEN** a rule with `no_all_squash`
- **WHEN** a client lists a directory of mode 0000 and looks up a name in it
- **THEN** both succeed

## MODIFIED Requirements

### Requirement: Operations run as the squashed identity
Mutating operations and permission checks SHALL run with the matched export and host's ids, so that kernel permission checks follow that identity. RPC credentials SHALL NOT be used. On Linux, WRITE, COPY, CLONE, ALLOCATE and DEALLOCATE on a file with a set-uid or set-gid bit SHALL clear the bits that a write by that identity on the NAS clears.

#### Scenario: Squashed write
- **GIVEN** squash 501:1000
- **WHEN** a client opens for write a file writable only by uid 0
- **THEN** OPEN answers NFS4ERR_ACCESS

#### Scenario: Write to a set-uid program
- **GIVEN** squash 501:1000 and a program of another user, group 1000, mode 06775
- **WHEN** a client writes one byte to it
- **THEN** its mode on the NAS is 0775

### Requirement: Requested owners become squashed ids
On a squashed export, an `owner` or `owner_group` the client asks for, numeric or `user@domain`, SHALL be replaced by the squashed ids. Asking for ids the file already has, before or after that replacement, SHALL change nothing and need no right.

#### Scenario: Mac mv across filesystems
- **WHEN** a Mac sets owner 501 and group 20 on a file it copied in
- **THEN** SETATTR succeeds and the file keeps the squashed owner and group

#### Scenario: The owner a file has
- **GIVEN** squash 501:1000 and a file of uid 1002
- **WHEN** a client sets its owner to 1002
- **THEN** SETATTR succeeds and the owner stays 1002
