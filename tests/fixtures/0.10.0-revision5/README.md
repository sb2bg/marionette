# 0.10.0 workloads under disk revision 5

The 0.10.0 scenarios in `tests/compatibility_072.zig`, recorded under disk
model revision 5 with trace format version 5. Revision 5 is the first of the
two revisions that ship in 0.11; `../0.11.0` holds the second. Revision 5
checks room for a whole write before zero-filling a gap past end of file, and
directory handles stat the directory they opened. Neither scenario reaches those paths, so the only change from
`../0.10.0` is the disk revision in the model event and the replay identity.
The tests restore revision 4 and compare the result byte-for-byte with
`../0.10.0`.

Identity fields hold synthetic labels, so these are wire-format fixtures, not
executable cross-build replay capsules. Do not regenerate them to make a
refactor pass; a semantic or format change needs its own planned
compatibility change and new fixtures.
