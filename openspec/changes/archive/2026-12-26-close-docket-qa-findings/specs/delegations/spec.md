## MODIFIED Requirements

### Requirement: Rename and unlink recall delegations
A NAS rename of or onto a delegated file, unlink or attribute change SHALL trigger recall on notification. A sweep SHALL check the kernel lease and inode every `min(10, max(1, lease/3))` seconds for missed changes. Neither SHALL recall during the holder's own change. Only attribute notifications and sweeps SHALL ignore an unchanged inode snapshot taken at grant or after the holder's last change.

#### Scenario: Write-then-rename
- **WHEN** rsync on the NAS renames a new file over a delegated file
- **THEN** barge recalls the delegation, and the client then reads the new file

#### Scenario: Lost notification
- **WHEN** the change notification for a delegated file is lost
- **THEN** the periodic sweep detects the change and recalls within the sweep interval

#### Scenario: NAS chmod during the holder's change
- **WHEN** a process on the NAS changes the file's mode while the holder's WRITE runs
- **THEN** barge does not recall the delegation for it

#### Scenario: What the record compares
- **WHEN** the file's change time, modification time, link count, mode, owner or group differs from the record
- **THEN** barge recalls the delegation

#### Scenario: NAS chmod right after the holder's change
- **WHEN** a process on the NAS changes the file's mode after the holder's SETATTR ended, within the same change-time tick
- **THEN** barge recalls the delegation, because the mode differs from the record
#### Scenario: Notification from before the grant
- **GIVEN** the file's mode was changed on the NAS just before a client opened it and got a delegation
- **WHEN** that change's notification arrives after the grant
- **THEN** barge does not recall the delegation

#### Scenario: Same-tick NAS rename
- **WHEN** a move notification arrives outside the holder’s change and the inode snapshot is unchanged
- **THEN** barge recalls the delegation

### Requirement: Only real changes recall
COMMIT SHALL recall nothing. Before recall, REMOVE, RENAME and LINK SHALL return NOTDIR for a non-directory or ACCESS if mode bits deny the squashed client. RENAME of a missing name SHALL return NOENT before recall. The kernel decides unsquashed access, sticky-bit and ACL checks. These access checks apply on both builds. Only Linux grants delegations.

#### Scenario: Another client's COMMIT
- **WHEN** client B sends COMMIT for a file client A holds a delegation on
- **THEN** the COMMIT succeeds and A's delegation stays held

#### Scenario: REMOVE the directory refuses
- **GIVEN** client A holds a delegation on a file in a directory whose mode lets client B only read and search it
- **WHEN** B removes the file
- **THEN** B gets NFS4ERR_ACCESS and A's delegation stays held

#### Scenario: RENAME of nothing
- **GIVEN** client A holds a delegation on `f`
- **WHEN** client B renames `missing` to `f`
- **THEN** B gets NFS4ERR_NOENT and A's delegation stays held

#### Scenario: Unsquashed root
- **WHEN** the kernel allows root to remove a name in a directory without search bits
- **THEN** the unsquashed operation can succeed
