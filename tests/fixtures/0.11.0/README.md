# 0.11.0 compatibility evidence

The scenarios in `tests/compatibility_072.zig` use trace format version 5
and disk model revision 6. Revision 6 damages every byte of a corrupt sector
and tears a torn write at a seeded sector boundary. Neither scenario corrupts
a sector or tears a write, so the only change from `../0.10.1` is the disk
revision in the model event and the replay identity. The tests restore
revision 5 and compare the result byte-for-byte with `../0.10.1`.

Identity fields hold synthetic labels, so these are wire-format fixtures, not
executable cross-build replay capsules. Do not regenerate them to make a
refactor pass; a semantic or format change needs its own planned
compatibility change and new fixtures.
