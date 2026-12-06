# Story 24: Root helper that compacts memory for the local-models benchmark

## Story

24. As the owner, I want a fixed root helper `/usr/local/bin/bench-compact-memory` (no arguments: drop caches and compact memory) and a `NOPASSWD` sudoers rule for that path only, both installed by `bootstrap.sh` from `system/`, so that the local-models benchmark can start each engine on compacted memory without asking for my password (local-models-npu idea 03, backlog #41).

## Acceptance criteria

- [ ] Given an installed system, when I run `sudo -n /usr/local/bin/bench-compact-memory` with no arguments, then it runs without a password, empties the page cache and the GPU page pool and compacts memory (free 4 MB blocks go up, `GPUReclaim` near zero).
- [ ] Given the same rule, when I run the helper with any argument or run any other command with `sudo -n`, then sudo still refuses without a password.
- [ ] Given a bootstrap run (fresh or re-run), when it reaches this step, then the helper and the rule are installed root-owned, and a rule that fails `visudo -c` is never put in `/etc/sudoers.d` (sudo keeps working).

## Plan

- Add the helper and the sudoers rule under `system/`; the rule allows only the helper's path with an empty argument list, for the installing user.
- A bootstrap step installs both atomically (stage, validate the rule with `visudo -c`, then move), as the other `system/` steps do; re-runs leave the same result.
- Pin the step and the files with bash tests in `scripts/tests/` (read the step, validate the rule file), plus live checks on this machine for criteria 1 and 2.
- Install it on this machine once and run the live checks.

## Out of scope

- The benchmark side: calling the helper, reading `/proc/buddyinfo`, refusing a fragmented start (local-models-npu backlog #41).
- Kernel tuning (`ttm.page_pool_size`, `vm.compaction_proactiveness`).
- Any other password-less sudo command, or changes to `system/pam.d/sudo`.

## Suggestions (your call)

- Signal: the other `system/` steps install with `install -Dm644 … .bootstrap-new` then `mv -f` (`dotfiles/bootstrap.sh:401-415, 454-455`); the sudoers rule needs mode 0440 and a `visudo -cf` check before the move, because a broken file in `/etc/sudoers.d` breaks every `sudo`.
- Assumption: the helper is `drop_caches=3` then `compact_memory=1` (the commands measured in idea 09's spike: `GPUReclaim` 13.7 GB → 98 MB, free 4 MB blocks 207 → 6323); it takes no input and refuses arguments.
- Assumption: the rule names the user who runs bootstrap (`deadlock` here), not a group, and uses `""` so no arguments are allowed; file `/etc/sudoers.d/bench-compact-memory`.
- Assumption: the helper prints nothing on success, so the benchmark can call it quietly; it exits non-zero if a write fails.

## Size

normal
Risk: item 2 (a password-less root path through sudoers), item 5 (system install through `bootstrap.sh`), item 6 (criteria 1 and 2 need a live check on this machine)

## Log

- L1 request: "si, arranca con /flow:story 24"
- Approved: "si, apruebo la story" (2026-12-06).
- Test list approved: "si, apruebo la lista, arranca con el 1" (new file scripts/tests/bench-compact.test.sh; the repo rule holds `@USER@`, bootstrap fills in the installing user).
- Test 5 green with no repo change: the owner ran the bootstrap step once on this machine (`/usr/local/bin/bench-compact-memory` root 0755; `sudo -l` lists `(root) NOPASSWD: /usr/local/bin/bench-compact-memory ""`). After a run: `GPUReclaim` 7.6 GB → under 1 GB, Normal-zone free order-10 blocks 6168.
- Test 6 `test_live_rule_scoped` is a characterization test (a76c6f8): it passed on first run, because the scope comes from the rule committed in dbb70bd and installed above; no code change. Output: "ok   the helper with an argument needs a password", "ok   another command needs a password". Uses `sudo -k -n` so a cached fingerprint login cannot make it pass.
- Check at 177873b: Test command passed (shellcheck + deploy --dry-run); bench-compact and system tests pass. scripts/tests/bootstrap.test.sh has 2 FAILs: (a) "bootstrap writes no sudoers entry" (line 361, from 9470759, story 19) now contradicts this story; changing it is stop rule 3, waiting for the owner; (b) "explicit packages neither in bootstrap nor excluded: git-lfs ruff" also fails on main (pre-existing live drift, not this story).
- Approved assertion correction (owner: "si, acótala como propones"), commit 8317624. Original (scripts/tests/bootstrap.test.sh:361, 9470759): `assert_eq "bootstrap writes no sudoers entry" no "$(runs '/etc/sudoers\.d')"`, defective because it forbids the entry this story requires. Replacement: the set of `/etc/sudoers.d` names bootstrap writes (`.bootstrap-new` stripped) equals exactly `bench-compact-memory`. Coverage kept: any other sudoers entry still fails (mutation check: adding `tee /etc/sudoers.d/sddm-theme-sync` gives "actual: bench-compact-memory sddm-theme-sync"); line 360 still pins no sddm-theme-sync helper.
- Verifier run 1 at 7d696b2: FAIL. Refs and HEAD unchanged after it. Gaps: compaction write not pinned (removing it or using drop_caches=1 left tests green); live GPU check is absolute, no before/after; live tests run the installed copy with no comparison to the repo. C2, C3, security (item 2) and re-runs (item 5) PASS; the git-lfs/ruff failure confirmed pre-existing.
- Correction batch (6856805): two characterization tests, no code change (the helper already does this), no committed test edited. `test_helper_drops_all_caches_then_compacts` pins exactly `echo 3 >/proc/sys/vm/drop_caches` then `echo 1 >/proc/sys/vm/compact_memory`; `test_live_installed_matches_repo` compares the installed helper with the repo copy. Both passed on first run. Mutation evidence on copies (SYSTEM_DIR): no compaction -> "FAIL drop_caches=3 then compact_memory=1 / actual: echo 3 >/proc/sys/vm/drop_caches" and "FAIL installed helper is the repo's / actual: differs"; drop_caches=1 -> "actual: echo 1 >/proc/sys/vm/drop_caches|echo 1 >/proc/sys/vm/compact_memory". The absolute GPU check in test_live_helper_passwordless is left as committed (changing it is stop rule 3); a before/after live check would be flaky when memory is already compact, so the structural pin covers the writes instead.
- Verifier recheck at 5cabe6c: PASS (refs and HEAD unchanged). C1, C2, C3, security and re-runs PASS; three mutants (no compaction, drop_caches=1, writes swapped) now fail. Leftover, optional: the absolute "GPU page pool under 1 GB" check could become before/after with the owner's approval.
- Evidence: Test command passed at 5cabe6c; bench-compact.test.sh "all passed" (8 tests); system.test.sh "all passed"; bootstrap.test.sh 1 failed only on the pre-existing "git-lfs ruff" package drift (also on main).
- Commits: 20f04eb→7e9341b, 586c068→995081d, 99d7cf2→dbb70bd, c57ad46→f63539b (last code commit); f21d5f5 (live, green by the owner's install); a76c6f8 and 6856805 characterization; 8317624 approved assertion correction.
- Risk: item 2 (a password-less root path through sudoers), item 5 (system install through bootstrap.sh), item 6 (live checks).
