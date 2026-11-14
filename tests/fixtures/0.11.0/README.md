# 0.11.0 compatibility evidence

The scenarios in `tests/compatibility_072.zig` under disk model revision 3.
These workloads contain neither mixed torn/length operations nor tracked
crash-point requests, so only `disk.model`'s version and the artifact identity's
`disk_version` change from `../0.10.0`. The tests verify those are the only
byte differences and compare freshly captured artifacts against this set.

The model revision rejects older capsules rather than changing their replay
ordering. The synthetic identity fields make these wire-format evidence,
not executable cross-build replay capsules. Keep the historical fixtures.
