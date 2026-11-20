# nas-service Specification

## Purpose

Running barge as the NAS's NFS service: started at boot, configured from one file, with state kept apart from the binary, diagnosable without a restart, and switched over from kernel nfsd without hanging clients.

## Requirements

### Requirement: OpenRC service
barge SHALL run under OpenRC as service `barge`, started at boot. The init script SHALL read `/etc/conf.d/barge` itself, whatever path the script was resolved through.

#### Scenario: Script reached through the release symlink
- **GIVEN** `/etc/init.d/barge` is a symlink into the current release
- **WHEN** the service starts
- **THEN** the settings in `/etc/conf.d/barge` apply

### Requirement: Settings passed as arguments
The init script SHALL pass these `/etc/conf.d/barge` settings to barge as positional arguments, in this order: `BARGE_PORT` (2049), `BARGE_DIR`, `BARGE_WORKERS` (4), `BARGE_SLOTS` (64), `BARGE_LEASE` (90), `BARGE_WRITABLE` (1), `BARGE_BUFFERS`, `BARGE_SQUASH` (501:1000), `BARGE_LOG` (0), `BARGE_DELEGATIONS` (1), `BARGE_CLIENTS` (0). A non-empty `BARGE_EXPORTS` SHALL be exported in barge's environment. The working directory SHALL be `BARGE_STATE`, which defaults to `/var/lib/barge`.

#### Scenario: Changed squash
- **WHEN** `BARGE_SQUASH` is changed in `/etc/conf.d/barge` and the service restarts
- **THEN** barge squashes to the new ids

### Requirement: State and log locations
The service SHALL keep its state (`barge.key`, `barge.clients/`, `barge.deny`) in `/var/lib/barge`, and SHALL log to `/var/log/barge.log`.

#### Scenario: New release installed
- **WHEN** a new release replaces the binary
- **THEN** `/var/lib/barge` is untouched and the next start reuses its key and records

### Requirement: Per-operation log toggled at runtime
Per-operation logging SHALL be off by default on the NAS (`BARGE_LOG=0`), and SIGUSR1 SHALL toggle it without a restart.

#### Scenario: Diagnose live
- **WHEN** an operator sends `kill -USR1` to barge
- **THEN** per-operation logging starts, and a second USR1 stops it, with no grace period started

### Requirement: File-descriptor limit raised at start
At start, barge SHALL raise a soft `RLIMIT_NOFILE` that is below its table budget toward the hard limit, and SHALL log the resulting limit with the table sizes.

#### Scenario: Low default limit
- **GIVEN** a soft limit of 1024 and a higher hard limit
- **WHEN** barge starts
- **THEN** the soft limit is raised, and the log line names it

### Requirement: Cutover without hanging clients
The cutover script SHALL stop laptop-asus's NFS consumers and unmount laptop-asus's and the Mac's NFSv3 shares before it stops kernel nfsd. It SHALL enable and start barge only once port 2049 is free, and SHALL then remount the clients at NFSv4. Rollback steps SHALL be documented in the script.

#### Scenario: Hung-task panic avoided
- **WHEN** `nas/openrc/cutover.sh` runs
- **THEN** no hard mount on laptop-asus is left stalled while neither server is running
