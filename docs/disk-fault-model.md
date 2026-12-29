# Disk Fault Model

Marionette's simulated disk is an in-memory, deterministic fault model. It is
not an emulator for a particular filesystem or block device. Storage code
should normally use `std.Io` through `env.io()`; `mar.Disk` is the lower-level
capability underneath that backend.

## Portable v2

The current contract is `portable_v2`, model revision `8`. Its constants are
`mar.disk_semantic_contract` and `mar.disk_semantic_version`. Each simulated
disk records a `disk.model` event containing the contract, version, sector
size, tear model, reorder model, and lifecycle policy
(`lifecycle=identity_pending`). Replay capsules record the version, and replay
or reduction of a capsule recorded under another version fails with
`error.IncompatibleDiskModel`.

Data durability and namespace durability are separate. A file is an identity
(its inode) bound to a name; data belongs to the identity and names belong to
directories.

The contract guarantees:

- A successful write or `setLength` is visible immediately but remains pending
  on the file's identity until that file is synced. Rename, delete, and
  `setLength` never commit pending data.
- Creating a file, renaming it, and deleting it are namespace changes, pending
  until the parent directory is synced (both parents for a cross-directory
  rename). An empty creation is a namespace change with no data, so a parent
  sync alone makes the empty file durable.
- A torn pending write lands a prefix of whole sectors, never a byte prefix.
  The tear point is a seeded choice (`disk.fault.crash_torn_sectors`) of at
  least one sector and fewer than all of them. A one-sector write cannot tear,
  so a torn roll lands none of it, and a two-sector write has one tear point
  and draws nothing. `disk.crash_write result=torn` reports `landed_len`.
  A pending `setLength` is never torn: it lands or is lost.
- A successful reorder roll reverses all surviving pending data operations for
  that crash, including torn prefixes. Torn writes keep their `torn`
  classification; the other surviving operations are `reordered`.
- Crash faults affect only pending data and namespace changes. Unrelated
  durable state remains exact.
- `corruptSector` destructively changes existing logical media: every byte
  of that sector reads damaged, at its own offset, until an operation issued
  after the corruption replaces the whole sector. Such a write (or a length
  change that removes the sector) hides the damage while pending and repairs
  it once synced; a crash that loses it brings the damage back. A write that
  covers only part of the sector, including an unaligned `std.Io` write,
  writes the damaged remainder back.
- A corrupt-read fault changes only the returned bytes, all of them. The
  `std.Io` adapter's own page fill for an unaligned write (`Disk.Read.internal`)
  rolls no read-error or corrupt-read fault, so a transient fault never
  becomes durable.
- A crash resolves namespace changes first, newest to oldest, then the pending
  data of each identity that survived, in issue order. Data of an identity
  that did not survive (a lost creation, a kept delete, a kept replacement) is
  reported `orphaned` and consumes no fault decision. When rollback would
  collide with a later surviving create, the later entry wins.
- A crash and its trace/process notification are atomic. Allocation or trace
  failure restores the pre-crash media, liveness, random stream, and trace so
  the same crash can be retried exactly.

Only successful `sync` and `syncDir` calls support a portable crash-survival
claim. In particular, `rename` cannot stand in for a missing file sync.

Revision 2 applied torn prefixes before pending length changes, which could
erase a later write even without a reorder fault. Revision 3 preserves their
issue order unless a reorder fault reverses the surviving operations.
Revision 4 excludes the sector adapter’s internal read for a partial write
from read-error and corrupt-read injection. Application reads still draw
both faults. Revisions 5 and 6 ship in 0.11. Revision 5 checks room for a
whole write before zero-filling a gap past end of file, and directory handles
stat the directory they opened rather than whatever their path now names.
Revision 6 damages every byte of a corrupt sector and tears a torn write at a
seeded sector boundary. Revision 7 preserves the earlier moves needed
by a synced rename, reports accepted prefixes on partial writes, and
timestamps files on the storage domain's real clock. Revision 8 fixes
concurrent file and Unix socket creation, preserves open files across unlink
and replacement, and orders directory iteration by name. Replay earlier
capsules on their original pinned builds.

### Crash outcomes

| Sequence before the crash | Lost namespace change | Kept namespace change |
| --- | --- | --- |
| Write new data, rename over `final`, no parent sync | `final` is the replaced identity with its durable data and any of its own surviving pending data | `final` is the new identity; its unsynced data may be lost |
| Write, rename, parent sync, no file sync | — | `final` exists; its unsynced data may be lost |
| Unsynced data, then delete | the file returns with its durable data and any surviving pending data | the identity and its pending data are gone |
| Delete, recreate, file sync | the new identity is gone and the old one returns | the new identity with its synced data |
| `setLength` | — | the new length lands with the identity's other surviving data, or is lost, leaving the earlier durable length and bytes |

Once a delete or replacement is durable, a crash cannot restore the removed
file. Until then, a sync through an open handle can still affect the data
recovered if the directory change is lost.

### `portable_v1`

`portable_v1` (version 1) was the contract through 0.8.2. It committed a
path's pending writes before `setLength`, `delete`, or `rename`, and an empty
creation existed only as a zero-length pending write, so a lost-write crash
removed it even after a parent sync. Both behaviors masked missing-sync bugs.
Artifacts recorded under it are rejected by later builds and replay only on
their pinned build.

### Crash profiles

`mar.CrashProfile` names the crash-time semantics a durability check uses:

| Profile | Lost data | Torn data | Reorder | Lost namespace |
| --- | --- | --- | --- | --- |
| `clean` | never | never | never | never |
| `lost_write` | always | never | never | always |
| `torn_write` | never | always | never | never |
| `mixed` | 1/4 | 1/4 | 1/4 | 1/2 |

`clean` is a deliberate clean crash: processes stop, nothing pending is lost.
`lost_write` loses everything unsynced and exposes both a missing file sync
and a missing parent-directory sync. `control.disk.setCrashProfile(profile)`
replaces only the crash-time rates and records
`disk.crash_profile name=<profile> lost_write=<rate> torn_write=<rate> reordered_write=<rate> lost_metadata=<rate>`;
`control.disk.crashWith(profile)` applies a profile and crashes.
`DiskFaultOptions.withCrashProfile` resolves the same rates without a disk.

Crash-point sweeps require a profile (`.{ .profile = .lost_write }`), record
it as the `marionette.crash_profile` run attribute, and apply it when the
scenario arms its point, so a capsule replays the same crash semantics. A
sweep can also require effects (`.require = .data`, `.metadata`, or
`.data_and_metadata`) and fails with `error.CrashEffectRequirementUnmet` when
every point passed without producing them. `mar.crashEffects(trace)` and the
sweep result distinguish an injected crash, a crash with eligible pending
state, and a crash that changed pending state:

```zig
var result = try mar.sweepCrashPoints(config, .{ .profile = .lost_write, .require = .metadata });
defer result.deinit();
// result.points, result.injected, result.eligible, result.effective, result.effects
```

Sweep counts and requirements include only the sweep's tracked requests.
Unrelated crashes in setup or recovery and replacement requests do not count;
`crashEffects(trace)` still counts every crash in the supplied trace.
## Storage Domains

A storage domain is one simulated disk: one namespace and one crash domain.
With a network, each host has its own domain by default
(`SimNetworkOptions.storage = .per_host`), so hosts can use the same local
paths independently. `shared_storage_hosts` is a bit mask of hosts that share
one domain and fail together; `.storage = .shared` puts every host on one
domain, the layout before 0.11. Capsules record the layout, and options
recorded without one decode as `.shared`.

`control.diskFor(host)` returns the `DiskControl` of a host's domain;
`control.disk` is host 0's, and `envForNode(host).disk` is the host's own.
Crashing a domain is that domain's power loss: only its pending state is
resolved, only its hosts' processes stop, and only their sockets vanish.
Process restart remains a separate operation. Other domains keep their
durable and pending storage and their processes keep running.

With more than one domain, every disk event leads with `domain=<id>`, where
the id is the lowest host in the domain, and each domain's `disk.model` event
ends with `hosts=<mask>`. A single-domain trace is unchanged. Crash-point
sweeps take `.host` to crash that host's domain and record it as the
`marionette.crash_host` run attribute.

## Capabilities

One `mar.SimDisk` provides two views over the same state:

- `mar.Disk` exposes reads, writes, sync, metadata, and file lifecycle
  operations to the application.
- `mar.DiskControl` lets the harness configure faults, corrupt sectors, and
  crash or restart the disk.

Application code should receive `env.io()` or, for direct model tests,
`env.disk`. Harness-only operations are available through
`world.simulate(...).control.disk`.

Logical file paths never address the host filesystem. They contain non-empty
`/`-separated components and reject `.`, `..`, empty components, backslashes,
NUL, and host absolute or drive roots. `.` names the logical root directory
for `syncDir`.

The `World` owns the clock, random stream, global event index, and trace. Disk
code must not use wall-clock time, host randomness, pointer identity, hash-map
iteration order, or host filesystem state as model inputs.

## Operations and ordering

Every operation receives a deterministic id. Ready operations are ordered by
`(ready_at, op_id)`. Operations are synchronous to application code: a call
may advance simulated time before returning.

Successful writes and length changes are pending and visible to later reads.
File `sync` commits the identity's pending data, whatever name it now has.
`syncDir` commits creates, deletes, and renames for that logical directory. A
newly created file becomes durable by syncing the file and then its parent
directory; an empty one needs only the parent sync. A cross-directory rename
requires syncing both parents. In revision 7 a durable rename also commits
the earlier namespace changes that brought that identity to its source.
For example, after `old → d/tmp → d/final`, syncing `d` protects `d/final`
even if the original source parent has not been synced. Later moves and
unsynced file contents are independent.

Code that uses `std.Io` syncs a directory the way it would on POSIX: open the
directory as a file and sync it.

```zig
var directory = try std.Io.Dir.cwd().openFile(io, ".", .{ .allow_directory = true });
defer directory.close(io);
try directory.sync(io); // the simulated backend runs `syncDir` for it
```

So durable application code needs only `std.Io`, not the `Disk` capability.

`Disk.deleteDir` and `Dir.deleteDir` remove an empty directory; the removal is
pending until its parent is synced, like a file delete. Because a directory is
removed only once empty, a removal that becomes durable, by a parent sync or by
surviving a crash, makes the changes that emptied it durable too: a crash never
restores a file into a directory it keeps removed, or moves one back into it.
Changes made after the removal, in a directory recreated at the same path, still
need that directory's own sync.

An open file handle keeps its inode when another process deletes its name
or renames a replacement over it. The old handle reports zero links and
`realPath` returns `FileNotFound`. Reads, writes, truncation, metadata
changes and file sync still act on the old inode. If a crash rolls back the
removal, data synced through that handle survives with the restored file.

An open that waits for a file lock keeps the inode it looked up. Reusing
the name while the opener waits cannot redirect it to a different file.
The inode continues to count toward disk capacity even after a directory
sync makes the removal durable. Closing the last handle frees that space
once all pending opens have completed or been canceled.

Simulated `std.Io` directory readers resume after the last name returned,
in bytewise order. Deleting entries already returned leaves the remaining
entries reachable. A name added before the cursor appears on the next
iteration after reset.

A handle names the directory it opened, not its path. Once that directory is
removed, nothing resolves by name through the handle (`FileNotFound`), it lists
no entries, and setting its permissions or times, or syncing it, succeeds
without touching a directory recreated at the same path, as on a host.

Files and directories carry a modification and an access time. Writes and
length changes move the modification time; reads do not move the access time,
as on a `noatime` mount. `File.setTimestamps`, `Dir.setTimestamps`, and
`Disk.setTimes` set either time without making pending writes durable: a set
time overrides earlier writes, and later writes move the modification time
again. Timestamps survive a crash, as they do on a real machine, even when the
data that set them is lost. Current times come from the storage domain’s [clock](clocks.md).
Explicit times before the Unix epoch return `Unexpected`.
Permissions follow the same rules: `File.setPermissions`,
`Dir.setFilePermissions`, the `permissions` given when creating a file or
directory, and `Disk.setMode` set the mode `stat` reports. Modes are recorded,
not enforced.

`setLength` extension is zero-filled by the disk authority. It is one pending
data operation, not a series of independently fallible sector writes.
Extension allocates like a write, so under `capacity_bytes` it fails with
`NoSpaceLeft`; `File.setLength` reports that as `FileTooBig`. A write that
starts past end of file zero-fills the gap only after checking room for the
gap and the payload together, so a gap and payload that cannot fit leave no gap behind.
An application write can span several disk operations. If a later sector or
vector runs out of space after earlier bytes were accepted, `std.Io` reports
that prefix and advances the streaming cursor. A subsequent write with no
room for progress returns `NoSpaceLeft`.

A directory handle stats the directory it opened. If that directory is
removed and its path reused, the old handle reports `AccessDenied`.

## Faults

`DiskFaultOptions` configures deterministic rates for:

- read and write I/O errors;
- corrupt reads;
- lost pending writes;
- sector-prefix torn pending writes;
- reordered pending writes; and
- lost pending metadata.

The harness may also call `corruptSector` for an explicitly destructive,
path-and-sector-scoped fault.

`control.disk.crashAfterOps(n)` arms a structural crash. After `n` more data
or metadata operations complete, the next operation crashes the disk before
doing work and fails like any post-crash operation. Re-arming replaces the
budget; any crash disarms it. If the workload never reaches the boundary, the
crash never fires; `control.disk.disarmCrash()` cancels it and reports whether
one was pending. A firing armed crash records
`disk.fault kind=armed_crash fired=true` before its `disk.crash`, and a
cancelled one records `disk.fault kind=armed_crash disarmed=true`.

Crash-point sweeps use a caller-owned `DiskControl.CrashTrigger` to latch the
firing of their own request. Manual crashes do not fire that latch, and
rearming a separate recovery crash cannot erase it. `disarmTrackedCrash`
cancels only the associated request, leaving a later recovery request alone.

Crash marks the disk down and stops live logical processes. Disk restart only
restores the disk authority; applications restart explicitly through
`control.process.restart`, which reruns a registered lifecycle or, without one,
revives the node's I/O.

## Recovery windows

A durability boundary separates durable truth from pending state:

- file bytes and lengths cross the boundary at successful file `sync`;
- creates, deletes, and renames cross it at successful parent `syncDir`.

Synced data must recover exactly. A pending write may be absent or present
exactly as written; recovery accepting damaged data is never valid. Ordinary
crash profiles cannot damage durable truth. Doing that requires the explicit
`corruptSector` control or a corrupt-read profile.

The conservative single-node destructive-fault budget is one named sector on
one path per recovery window. Tests that exceed it are destructive negative
tests and should say so. Product-specific recovery checkers enforce these
budgets; the generic disk API does not interpret application record formats.

The KV example demonstrates the contract: a synced record must survive, while
an unsynced record may be absent or exact. Its checker rejects both loss of
durable truth and recovery of a damaged record.

## Trace contract

Disk code records escaped scalar fields through `World.recordFields`. It
records lengths and outcomes, not user payloads. The principal events are:

- `disk.model`
- `disk.read`, `disk.read_some`, and `disk.write`
- `disk.sync` and `disk.sync_dir`
- `disk.stat`, `disk.set_length`, `disk.delete`, and `disk.rename`
- `disk.fault` and `disk.crash_profile`
- `disk.crash_metadata`, then `disk.crash_write` and `disk.crash_set_length`
  (`result=landed|lost|torn|reordered|orphaned`)
- `disk.crash` (with `orphaned=<count>`) and `disk.restart`

Fault rolls are tied to an operation id or explicit crash. They are separate
from the time-evolved `fault_evolution.boundary` contract used by network and
process dynamics.

Status and fault names are stable literals such as `ok`, `not_found`,
`io_error`, `corrupt`, `read_error`, `crash_lost_write`, and
`crash_torn_write`. Payload hashes, if ever added for debugging, must name a
stable algorithm.

## `std.Io` file operations

Simulated `std.Io` supports:

- creating, opening, and closing files; positional and streaming reads and
  writes; seeking; length changes; and `sync`;
- `stat` with size, modification and access times, and permissions, and setting
  times and permissions;
- open-time locks and `lock`, `tryLock`, `unlock`, and `downgradeLock`;
- `deleteFile`, `rename`, `renamePreserve`, and `createFileAtomic` with
  `File.Atomic.replace` and `link`;
- `createDir`, `createDirPath`, `openDir`, iteration, `deleteDir`,
  `deleteTree`, and directory sync through a directory opened with
  `allow_directory`;
- `realPath` and `realPathFile`, which return absolute paths under the logical
  root `/`. The current directory is the root.

Concurrent operations serialize the way a POSIX kernel does. Writes and length
changes to one file run one at a time, as under a per-inode write lock, so a
partial-sector write's read, merge, and write-back never interleaves with
another write; reads do not wait for them. Streaming reads, streaming writes,
and seeks on one open handle run one at a time, as under the file position
lock, so each starts from the position the previous one left. An uncontended
operation never waits and records nothing extra.

Operations the model does not provide fail as a host without the feature
would, never with a misleading `FileNotFound`:

| Operation | Result |
| --- | --- |
| Creating a symbolic link | `PermissionDenied`, as on a filesystem without them |
| `readLink` | `NotLink` for an existing path, `FileNotFound` otherwise |
| Hard links | `OperationUnsupported` |
| Changing ownership | `PermissionDenied`; `stat` reports no owner |
| Memory maps | `AccessDenied` |
| Zero-copy file-to-file and file-to-socket transfer | `Unimplemented`, so the standard writer falls back to reading and writing |

Permissions are recorded, not enforced, and each host sees its own storage
domain (see below). Names
are case-sensitive byte strings with no Unicode normalization.

## Limits

The model does not provide full filesystem behavior, transparent interception
of direct host filesystem calls, or arbitrary random media chaos. Checksums,
record validation, and the definition of a valid recovered application state
belong to application code.
