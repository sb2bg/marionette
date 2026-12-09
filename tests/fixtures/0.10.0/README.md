# 0.10.0 compatibility evidence

The scenarios in `tests/compatibility_072.zig` use trace format version 5.
Each decision event names its choice site. The disk model is revision 4:
an internal sector read for a partial write no longer draws transient faults.
The runner's teardown of managed processes after the scenario records
`process.kill reason=run_end` instead of `reason=manual`, so fault coverage
no longer counts it. These two scenarios do not inject read faults. The tests
restore the previous trace header, decision layout, disk revision, and
teardown reason and compare the result byte-for-byte with
`../0.8.3-revision3`.

Identity fields hold synthetic labels, so these are wire-format fixtures, not
executable cross-build replay capsules. Do not regenerate them to make a
refactor pass; a semantic or format change needs its own planned
compatibility change and new fixtures.
