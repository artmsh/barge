## MODIFIED Requirements

### Requirement: Read delegations for read opens
barge SHALL grant read delegations only for opens without write access, and only to a client whose session has a back channel. A write open SHALL NOT receive a delegation. No delegation SHALL be granted while any open of the file, from any client, has write access, including the open an OPEN upgrades. Delegations SHALL be switchable off (`BARGE_DELEGATIONS=0` in `/etc/conf.d/barge`). Delegations exist only in Linux builds.

#### Scenario: Repeated open/read/close
- **WHEN** a client with a back channel opens a file read-only
- **THEN** OPEN returns a read delegation

#### Scenario: Write open
- **WHEN** a client opens a file for writing
- **THEN** OPEN returns no delegation

#### Scenario: Read open by an owner that writes the file
- **GIVEN** a Mac whose processes share one open owner, one of them with the file open for writing
- **WHEN** another of its processes opens the same file for reading, and barge upgrades the open
- **THEN** OPEN returns no delegation

#### Scenario: Another client writes the file
- **GIVEN** client A has the file open for writing
- **WHEN** client B opens it for reading
- **THEN** OPEN returns no delegation to B

#### Scenario: Delegations disabled
- **GIVEN** `BARGE_DELEGATIONS=0`
- **WHEN** any client opens a file
- **THEN** no delegation is granted

### Requirement: Local writes recall delegations
Each delegated file SHALL be guarded so that any open for writing on the NAS (shell, rsync, torrent client) triggers a CB_RECALL to the holder before the writer proceeds. While the holder's own change to the file runs, the guard SHALL be lifted. A NAS writer that still has the file open when that change ends SHALL trigger the recall then.

#### Scenario: NAS-side append
- **WHEN** a process on the NAS opens a delegated file for writing
- **THEN** barge sends CB_RECALL to the holder, and releases its kernel lease when the delegation is returned or revoked

#### Scenario: NAS writer during the holder's write
- **GIVEN** a process on the NAS opens the file for writing while the holder's WRITE runs
- **WHEN** the WRITE ends with that process still holding the file open
- **THEN** barge sends CB_RECALL to the holder

### Requirement: Rename and unlink recall delegations
A rename onto, a rename of, an unlink of, or an attribute change to a delegated file on the NAS SHALL trigger a recall as soon as the inode's change notification arrives. A periodic sweep SHALL catch lost notifications by checking the kernel lease and the ctime, every `min(10, max(1, lease/3))` seconds. A change made on the NAS while the holder's own change to the file runs, or one that leaves the ctime the holder's change left, SHALL count as the holder's and SHALL NOT recall.

#### Scenario: Write-then-rename
- **WHEN** rsync on the NAS renames a new file over a delegated file
- **THEN** barge recalls the delegation, and the client then reads the new file

#### Scenario: Lost notification
- **WHEN** the change notification for a delegated file is lost
- **THEN** the periodic sweep detects the change and recalls within the sweep interval

#### Scenario: NAS chmod during the holder's change
- **WHEN** a process on the NAS changes the file's mode while the holder's WRITE runs
- **THEN** barge does not recall the delegation for it

## ADDED Requirements

### Requirement: The holder's own changes keep its delegation
A change to a delegated file that the client holding the delegation makes through barge SHALL NOT recall that delegation. The changes covered are WRITE, COMMIT, COPY or CLONE into the file, ALLOCATE, DEALLOCATE, SETATTR, an OPEN that truncates it, and RENAME, REMOVE or LINK of it. Linux builds only.

#### Scenario: Holder writes its delegated file
- **GIVEN** a Mac holds a read delegation on `._have` and opens it again for writing
- **WHEN** it sends WRITE, then SETATTR of mtime, on the file
- **THEN** both succeed, no CB_RECALL is sent, and the delegation stays held

#### Scenario: Holder renames its delegated file
- **WHEN** the holder renames the file it holds a delegation on
- **THEN** no CB_RECALL is sent for the rename's change notification

#### Scenario: Another client writes during the holder's write
- **GIVEN** the holder's WRITE to the file is running
- **WHEN** another client sends WRITE to the same file
- **THEN** that WRITE gets NFS4ERR_DELAY and barge recalls the holder's delegation

### Requirement: The holder's named-attribute changes keep its delegation
A change to the named attributes of a delegated file that the holder makes through barge SHALL NOT recall that delegation: creating or truncating one of its named attributes with OPEN, a named-attribute WRITE, SETATTR of a named attribute's size, and REMOVE or RENAME of a named attribute. Another client's such change during the holder's change SHALL be answered NFS4ERR_DELAY and SHALL recall it. Linux builds only.

#### Scenario: Holder writes an extended attribute on a namedattr mount
- **GIVEN** a Mac mounted with `namedattr` holds a read delegation on `have`
- **WHEN** it runs `xattr -w` on `have`, which sends OPEN of a named attribute with create, then WRITE to it
- **THEN** no CB_RECALL is sent and the delegation stays held

### Requirement: Another client's change recalls first
A change through barge to a delegated file, by a client that does not hold the delegation, SHALL be answered NFS4ERR_DELAY and SHALL recall the delegation, also when the change breaks no lease (RENAME, LINK, REMOVE, SETATTR of mode or times, a named-attribute change). OPEN SHALL grant no delegation on a file while any client's change to it runs, nor for a while after a delegation on it was recalled because someone other than its holder changed it. Linux builds only.

#### Scenario: Another client renames the file
- **GIVEN** client A holds a read delegation on a file and is not changing it
- **WHEN** client B renames the file
- **THEN** B's RENAME gets NFS4ERR_DELAY, barge recalls A's delegation, and B's retry succeeds once A has returned it

#### Scenario: Read open during a write-back
- **GIVEN** a client's WRITE with the bypass stateid to a file is running
- **WHEN** a client opens the file for reading
- **THEN** OPEN returns no delegation

#### Scenario: A reader that keeps reopening
- **GIVEN** client A opens, reads and closes a file over and over, and holds a delegation on it
- **WHEN** client B removes the file, and A returns the recalled delegation and opens the file again
- **THEN** A's new OPEN gets no delegation, and B's retried REMOVE succeeds
