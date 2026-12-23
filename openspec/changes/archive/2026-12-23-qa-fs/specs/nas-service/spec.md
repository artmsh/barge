## MODIFIED Requirements

### Requirement: State and log locations
The service SHALL keep its state (`barge.key`, `barge.numbers`, `barge.clients/`, `barge.deny`) in `/var/lib/barge`, and SHALL log to `/var/log/barge.log`.

#### Scenario: New release installed
- **WHEN** a new release replaces the binary
- **THEN** `/var/lib/barge` is untouched and the next start reuses its key and records
