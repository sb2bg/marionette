# 0.12.0 compatibility evidence

The scenarios in `tests/compatibility_072.zig` use trace format version 5,
disk revision 7 and network version 6. The revision protects synced rename
chains and corrects timestamp and streaming-write behavior. Neither scenario
exercises a changed outcome. The compatibility test restores only the disk
and network version fields and disk model trace header before comparing
against `../0.11.0` byte-for-byte.

Identity fields hold synthetic labels, so these are wire-format fixtures, not
executable cross-build replay capsules. Do not regenerate them to make a
refactor pass; a semantic or format change needs its own planned
compatibility change and new fixtures.
