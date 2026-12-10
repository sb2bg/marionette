# 0.12.0 compatibility evidence

The scenarios in `tests/compatibility_072.zig` use trace format version 5,
disk model revision 6, and network model version 6. Version 6 bounds
Unix-domain stream buffers. Neither scenario opens a Unix socket, so the only
change from `../0.11.0` is the network options' `model_version`, which the
test restores before comparing the result byte-for-byte.

Identity fields hold synthetic labels, so these are wire-format fixtures, not
executable cross-build replay capsules. Do not regenerate them to make a
refactor pass; a semantic or format change needs its own planned
compatibility change and new fixtures.
