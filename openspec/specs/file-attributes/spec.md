# file-attributes Specification

## Purpose

Which file attributes barge reports and accepts, so that `ls -l`, `df`, Finder, `touch`, `chmod`, truncate and `cp -p` behave as they did on kernel nfsd.

## Requirements

### Requirement: GETATTR answers only supported attributes
GETATTR SHALL return only the requested attributes barge supports, and its result bitmap SHALL name exactly those it returned.

#### Scenario: Request including unsupported attributes
- **WHEN** a client requests attributes some of which barge does not support
- **THEN** the reply carries the supported subset and a bitmap that matches it

### Requirement: Free-space attributes
GETATTR SHALL report `files_avail`, `files_free`, `files_total`, `space_avail`, `space_free` and `space_total` from the exported filesystem's statfs. `files_avail` SHALL equal `files_free`.

#### Scenario: df shows free space
- **WHEN** a client runs `df` on a barge mount
- **THEN** its size and available columns match the exported filesystem's statfs, not 0

### Requirement: Per-object space used
`space_used` on a file or directory SHALL be the space that object occupies on disk (allocated blocks × 512).

#### Scenario: ls total
- **WHEN** a client runs `ls -l` in a directory
- **THEN** the `total` line sums the files' own allocations

### Requirement: Change attribute follows ctime
The `change` attribute SHALL change whenever the object's ctime changes, including on chmod, link, unlink and rename, which move only the ctime.

#### Scenario: chmod invalidates the client cache
- **WHEN** a file is chmod'ed on the NAS
- **THEN** the next GETATTR returns a different `change`, and a client revalidating sees the new mode

### Requirement: SETATTR of size, mode, owner, group and times
SETATTR SHALL set `size`, `mode`, `owner`, `owner_group`, `time_access_set` and `time_modify_set`. Each time may be set to a given value or to server time.

#### Scenario: truncate
- **WHEN** a client truncates a file to 0
- **THEN** SETATTR size 0 succeeds and the file is empty on disk

#### Scenario: touch
- **WHEN** a Linux client runs `touch` on an existing file
- **THEN** the file's mtime on the NAS changes to the current time

### Requirement: Settable time attributes are advertised
`supported_attrs` SHALL include `time_access_set` and `time_modify_set`, so that clients that strip unadvertised attributes still send them.

#### Scenario: Linux keeps the time attributes
- **WHEN** a Linux client reads `supported_attrs`
- **THEN** both `*_set` time attributes are present

### Requirement: hidden=false is accepted
SETATTR and OPEN createattrs SHALL accept `hidden = false` as a no-op.

#### Scenario: Mac create
- **WHEN** a Mac creates a file and sends `hidden = false` in its attributes
- **THEN** the create succeeds

### Requirement: Numeric owners without squash
Under `no_all_squash`, or with no squash configured, `owner` and `owner_group` SHALL be accepted only as decimal digits, up to 4294967294. Any other value, `user@domain` included, SHALL get NFS4ERR_BADOWNER.

#### Scenario: Named owner refused
- **GIVEN** an export under `no_all_squash`
- **WHEN** a client sets owner `art@local`
- **THEN** SETATTR answers NFS4ERR_BADOWNER

#### Scenario: Sign or underscore
- **GIVEN** an export under `no_all_squash`
- **WHEN** a client sets owner `+501` or `5_01`
- **THEN** SETATTR answers NFS4ERR_BADOWNER and the owner is unchanged

### Requirement: Types of special files
`type` SHALL tell sockets, FIFOs, block devices and character devices apart, and `rawdev` SHALL be a device's major and minor numbers.

#### Scenario: Device node
- **WHEN** a client lists a directory that holds a character device with numbers 1 and 3
- **THEN** its `type` is NF4CHR and its `rawdev` is 1, 3

### Requirement: Times over the whole range
barge SHALL report and accept times before 1970 and after 2038, on 32-bit ARM as well. A time whose nanoseconds are above 999,999,999 SHALL get NFS4ERR_INVAL, with nothing set or created.

#### Scenario: File from 1969
- **WHEN** a file's mtime is one second before 1970 and a client asks for its attributes
- **THEN** `time_modify` is -1 s and barge goes on serving

### Requirement: Mode of a symbolic link
On Linux, which keeps no mode for a symbolic link, SETATTR of `mode` on one SHALL succeed and change neither the link nor what it points to. A macOS build SHALL set the link's own mode.

#### Scenario: Archive extracted by a Mac
- **WHEN** a client sets mode 0755 on a symlink that points out of the export
- **THEN** SETATTR succeeds and the target keeps its mode
