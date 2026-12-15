# Calibration Archive (Quarantined — Do Not Run Under Harbor)

This directory retains historical pre-v1.0 calibration snapshots for reference only.
These legacy prototypes predate the hardened two-phase execution sandbox (`_exec_sandbox.py`),
seccomp/ptrace monitoring, Harbor 1.4 separate-mode verifier isolation, and `/opt/nes-assets`
fixture separation.

**Do NOT execute tasks under `calibration-archive/` in Harbor.** Their `tests/test_outputs.py`
entrypoints are intentionally quarantined to fail closed. Use the hardened tasks under `tasks/`.
