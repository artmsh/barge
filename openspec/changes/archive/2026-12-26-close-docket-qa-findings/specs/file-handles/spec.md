## MODIFIED Requirements

### Requirement: Handles survive restarts
Handles SHALL stay valid across server restarts as long as the server's state directory is kept (`barge.key` and `barge.numbers`) and their export's path is in the exports table, whatever the table's order. In both single-tree and table mode, barge SHALL keep the number of each export path in `barge.numbers`, first written in the table's order, SHALL give a new path a number no path had before, and SHALL refuse to start when it cannot read the file or has used all 255 numbers.

#### Scenario: New binary
- **WHEN** barge restarts with the same `barge.key`
- **THEN** handles issued before the restart are still accepted

#### Scenario: Upgrade from a barge without barge.numbers
- **GIVEN** a state directory with `barge.key` and no `barge.numbers`
- **WHEN** barge starts with the exports table its predecessor had
- **THEN** handles issued by the predecessor are still accepted

#### Scenario: Reordered exports table
- **WHEN** barge restarts with the lines of its exports table in another order
- **THEN** a handle still belongs to its own export and that export's rules, and each export keeps its `fsid`

#### Scenario: Removed export
- **WHEN** barge restarts without an export's line and with a new path in the table
- **THEN** the removed export's handles are answered NFS4ERR_STALE, and accepted again once the line is back

#### Scenario: Switch export modes
- **WHEN** a single-tree export is replaced by a table containing only a different path
- **THEN** its old handles are stale and become valid again when the original export returns

## ADDED Requirements

### Requirement: Handle resolution errors
barge SHALL distinguish permission failures from a missing inode and SHALL validate the inode opened by path on macOS against the handle.

#### Scenario: Unreadable directory
- **WHEN** macOS denies access to the directory named by PUTFH
- **THEN** barge answers ACCESS

#### Scenario: Replaced inode
- **WHEN** a replacement rename makes an unheld handle resolve to a different inode
- **THEN** a metadata read answers STALE
