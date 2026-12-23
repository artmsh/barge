## ADDED Requirements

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

## MODIFIED Requirements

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
