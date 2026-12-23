## ADDED Requirements

### Requirement: A superseded install has a result of its own
An install that the NAS rejects because its sequence is not above the high-water mark SHALL end with exit code 3, on the NAS and in CI. It SHALL NOT be reported as deployed, and its sequence SHALL NOT be recorded as used.

#### Scenario: The NAS is ahead
- **WHEN** a manual install has taken the NAS past the sequence CI has recorded
- **THEN** CI's next install changes nothing on the NAS, exits 3, names the file to put the NAS's sequence in, and leaves the recorded sequence as it was
