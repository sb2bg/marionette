# 0.11.0 compatibility evidence

The scenarios in `tests/compatibility_072.zig` use trace format version 5
and disk model revision 6. Revision 6 damages every byte of a corrupt sector
and tears a torn write at a seeded sector boundary. Neither scenario corrupts
a sector or tears a write, so the reduced scenario's only change from
`../0.10.0-revision5` is the disk revision in the model event and the replay identity.

0.11 also removed `legacy_v0`, so the process scenario's two hosts now run
`tcp_v1`. Its trace gains the `network.model` event and one
`tcp.machine_crash host=<n>` per host at the disk crash, and its network
options name the model. The test restores revision 5, removes those events,
renumbers the rest, restores the old options, and compares the result
byte-for-byte with `../0.10.0-revision5`.

Identity fields hold synthetic labels, so these are wire-format fixtures, not
executable cross-build replay capsules. Do not regenerate them to make a
refactor pass; a semantic or format change needs its own planned
compatibility change and new fixtures.
