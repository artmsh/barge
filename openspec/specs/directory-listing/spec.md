# directory-listing Specification

## Purpose

READDIR that stays correct while the directory changes underneath it and never silently drops entries, whatever the paths' length.

## Requirements

### Requirement: Stable READDIR cookies
On Linux, each READDIR entry's cookie SHALL be the filesystem's own directory offset for that entry, so that a listing resumed from a cookie neither skips nor repeats entries when other entries are removed meanwhile.

#### Scenario: rm -r while listing
- **WHEN** a client removes entries it has already listed and then continues READDIR from the last cookie
- **THEN** every remaining entry is returned exactly once

### Requirement: Unreadable entries reported, not dropped
When the client asked for `rdattr_error`, an entry whose attributes barge cannot obtain SHALL still be returned with `rdattr_error` set, rather than omitted. Without `rdattr_error`, READDIR SHALL fail with that error. Entries that vanish between listing and stat (NOENT, NOTDIR) SHALL be skipped.

#### Scenario: Entry that fails to stat
- **WHEN** READDIR asking for `rdattr_error` meets an entry whose attributes cannot be read
- **THEN** the entry appears in the reply with `rdattr_error` set

#### Scenario: Entry removed mid-listing
- **WHEN** an entry is removed between listing the directory and reading its attributes
- **THEN** it is left out and the READDIR succeeds

### Requirement: No limit on path length
On Linux, listing, lookup and handle creation SHALL work for any path the filesystem accepts, and handle size SHALL NOT depend on path length. Names of 256 bytes or more SHALL get NFS4ERR_NAMETOOLONG.

#### Scenario: Deep photo library
- **WHEN** a client lists a directory whose entries have paths longer than 128 bytes
- **THEN** every entry is returned with a usable file handle
