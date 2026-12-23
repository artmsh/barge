## MODIFIED Requirements

### Requirement: OPEN create modes
OPEN SHALL create files under UNCHECKED4, GUARDED4, EXCLUSIVE4 and EXCLUSIVE4_1, and SHALL check the grace period before creating. For the exclusive modes, the 8-byte verifier SHALL be kept in the file's atime and mtime, so that a retry past the slot cache succeeds. On a Linux filesystem that has unnamed temporary files, the file SHALL get its name only once the verifier is stored.

#### Scenario: O_EXCL create
- **WHEN** a 4.1 or 4.2 client creates a file with `O_EXCL`
- **THEN** OPEN EXCLUSIVE4_1 creates it

#### Scenario: Exclusive retry
- **WHEN** the same EXCLUSIVE4_1 OPEN is retried after its slot reply was lost
- **THEN** the retry succeeds on the file it already created

#### Scenario: Killed during an exclusive create
- **WHEN** barge is killed on ext4 while it stores the verifier, and the client repeats the OPEN after the restart
- **THEN** the OPEN creates the file

### Requirement: Client-supplied modes are not masked
barge SHALL run with umask 0, so a created object has exactly the mode the client sent. When the kernel withholds a new directory's set-uid, set-gid or sticky bit from the squashed identity, the reply's attrset SHALL leave `mode` out.

#### Scenario: Mode 0644
- **WHEN** a client creates a file with mode 0644
- **THEN** the file on disk has mode 0644

#### Scenario: Sticky directory
- **WHEN** a client creates a directory with mode 01777
- **THEN** the directory has that mode, or the reply's attrset does not name `mode`
