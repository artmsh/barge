## ADDED Requirements

### Requirement: Named-attribute writes are serialized
Concurrent writes to the same named attribute SHALL serialize their read-modify-write sequence so bytes from neither write are lost.

#### Scenario: Concurrent named-attribute writes
- **WHEN** two clients write disjoint ranges of one named attribute concurrently
- **THEN** both ranges are present in the final value
