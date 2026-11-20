# Rules
- Behaviour lives in OpenSpec: a change to what barge does starts as an OpenSpec change (`openspec new change <name>`), its delta specs are the record, and archiving it updates `openspec/specs/`. Never edit `openspec/specs/` by hand.
- docs/features.md is the narrative behind the specs: update it only when a reason, a measurement, an origin or a known limit changes, and link the spec instead of restating a requirement.
- keep docs/features.md short, check and fix ambiguities, gaps, contradictions and duplications, within itself and against `openspec/specs/`
