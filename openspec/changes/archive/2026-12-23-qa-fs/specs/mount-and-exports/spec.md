## ADDED Requirements

### Requirement: Filesystems mounted below an export
A filesystem or bind mount below an export that the exports table does not name SHALL NOT be served: LOOKUP, OPEN, REMOVE and RENAME of its mount point SHALL answer NFS4ERR_ACCESS without changing anything in it, and READDIR SHALL treat its entry as one whose attributes cannot be read. An export that is a mount point SHALL be reached as any nested export is.

#### Scenario: Disk mounted in a share
- **GIVEN** an ext4 disk mounted at `usb` inside the export `/Media`
- **WHEN** a client looks up `usb` in `/Media`
- **THEN** barge answers NFS4ERR_ACCESS

#### Scenario: The disk exported as well
- **GIVEN** `/Media` and `/Media/usb` are both exported
- **WHEN** a client looks up `usb` in `/Media`
- **THEN** it reaches the disk's own root directory

## MODIFIED Requirements

### Requirement: Host-specific visibility of the pseudo-root
Unless `/` itself is exported to it, a host SHALL see in the pseudo-root only the exports, and the pseudo-directories leading to them, that its host rules permit. An export that does not admit the host but contains one that does SHALL appear to it as a pseudo-directory showing only the way there, also inside an export that admits it, and LOOKUPP from it SHALL lead back to the directory of that export it is in.

#### Scenario: Unpermitted share hidden
- **GIVEN** export `/private` admits only 192.168.88.10
- **WHEN** host 192.168.88.30 lists `/`
- **THEN** `private` is absent from the READDIR reply

#### Scenario: Open export inside a closed one
- **GIVEN** `/Media` admits only 192.168.88.10, and `/Media/icloud` admits 192.168.88.30
- **WHEN** 192.168.88.30 lists `/Media`
- **THEN** it sees `icloud` alone, can enter it, and gets NFS4ERR_NOENT for every other name in `/Media`
