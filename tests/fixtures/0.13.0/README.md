# 0.13.0 compatibility evidence

Network version 7 corrects TCP teardown with a blocked FIN. The two fixture
scenarios do not exercise the changed path. The compatibility test restores
only the network revision before comparing all six files with `../0.12.0`.
The trace format (5) and disk model (7) are unchanged.

The synthetic identities test the wire format. Replay real evidence on its
pinned build. Preserve these files when adding future model revisions.
