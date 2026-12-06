#!/usr/bin/env bash
# Tests for the root helper that compacts memory for the local-models
# benchmark (story 24): the helper, its sudoers rule and the bootstrap step.
# The live_* tests check this machine's installed copy; nothing here needs
# root (the helper is run as the user, where its writes fail on purpose).
# Usage: scripts/tests/bench-compact.test.sh [test_name ...]   (no args = all tests)
set -uo pipefail

ROOT="$(git rev-parse --show-toplevel)"
SYSTEM="${SYSTEM_DIR:-$ROOT/system}" # override to point at a copy
HELPER="$SYSTEM/bin/bench-compact-memory"
failures=0

assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then
        printf '  ok   %s\n' "$1"
    else
        printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"
        failures=$((failures + 1))
    fi
}

test_helper_refuses_arguments() {
    # The sudoers rule allows no arguments; the helper refuses them too, before
    # it touches anything (no write attempt, so no permission error as a user).
    local err code
    err=$(bash "$HELPER" --anything 2>&1 >/dev/null)
    code=$?
    assert_eq "an argument exits 2" "2" "$code"
    assert_eq "no write attempted" "no" "$(grep -q 'Permission denied' <<<"$err" && echo yes || echo no)"
}

test_helper_fails_when_a_write_fails() {
    # With no arguments the helper writes drop_caches first; as a user that
    # write is refused, and the helper must fail instead of reporting success.
    local err code
    err=$(bash "$HELPER" 2>&1 >/dev/null)
    code=$?
    assert_eq "a refused write fails the helper" "yes" "$([[ $code -ne 0 ]] && echo yes || echo "no (exit $code)")"
    assert_eq "it failed on drop_caches" "yes" "$(grep -q 'drop_caches' <<<"$err" && echo yes || echo no)"
}

RULE="$SYSTEM/sudoers.d/bench-compact-memory"

test_sudoers_rule_scoped() {
    # Bootstrap fills in the installing user for @USER@. The rendered rule must
    # parse, and allow exactly the helper's path with no arguments, as root.
    local rendered
    rendered=$(mktemp)
    sed 's/@USER@/someone/' "$RULE" >"$rendered" 2>/dev/null
    assert_eq "the rendered rule parses" "yes" "$(visudo -cf "$rendered" >/dev/null 2>&1 && echo yes || echo no)"
    assert_eq "the only rule is the helper with no arguments" \
        'someone ALL=(root) NOPASSWD: /usr/local/bin/bench-compact-memory ""' \
        "$(grep -vE '^\s*(#|$)' "$rendered")"
    rm -f "$rendered"
}

BOOTSTRAP="${BOOTSTRAP:-$ROOT/dotfiles/bootstrap.sh}"

bench_step() { # -> the benchmark memory helper step of bootstrap.sh, whitespace trimmed
    awk '/^step "AI tools: benchmark memory helper/ {on = 1; next} on && /^step / {exit} on' "$BOOTSTRAP" |
        grep -vE '^\s*(#|$)' | sed 's/^\s*//'
}

test_bootstrap_step_installs_atomically() {
    # Both files are staged next to their target, then moved in one step. The
    # rule is staged in /etc/sudoers.d (sudo skips names with a dot), checked
    # with visudo, and only moved when it parses: a broken rule there would
    # break every sudo. Root owns both (sudo install).
    local want
    want=$(cat <<'STEP'
sudo install -Dm755 "$REPO_ROOT/system/bin/bench-compact-memory" /usr/local/bin/bench-compact-memory.bootstrap-new
sudo mv -f /usr/local/bin/bench-compact-memory.bootstrap-new /usr/local/bin/bench-compact-memory
sed "s/@USER@/$USER/" "$REPO_ROOT/system/sudoers.d/bench-compact-memory" |
sudo install -Dm440 /dev/stdin /etc/sudoers.d/bench-compact-memory.bootstrap-new
if sudo visudo -cf /etc/sudoers.d/bench-compact-memory.bootstrap-new; then
sudo mv -f /etc/sudoers.d/bench-compact-memory.bootstrap-new /etc/sudoers.d/bench-compact-memory
else
sudo rm -f /etc/sudoers.d/bench-compact-memory.bootstrap-new
echo "  ⚠ bench-compact-memory sudoers rule did not parse; not installed"
fi
STEP
)
    assert_eq "the step stages, validates, then moves" "$want" "$(bench_step)"
}

gpu_reclaim_kb() { awk '/^GPUReclaim:/ {print $2}' /proc/meminfo; }

test_live_helper_passwordless() {
    # Installed on this machine: the benchmark runs it with sudo -n (never a
    # prompt) and afterwards the GPU page pool is empty (under 1 GB).
    local out code
    out=$(sudo -n /usr/local/bin/bench-compact-memory 2>&1)
    code=$?
    assert_eq "sudo -n runs the helper without a password" "0" "$code${out:+ ($out)}"
    assert_eq "GPU page pool under 1 GB afterwards" "yes" \
        "$(kb=$(gpu_reclaim_kb); ((${kb:-0} < 1048576)) && echo yes || echo "no (${kb:-?} kB)")"
}

test_live_rule_scoped() {
    # The rule opens nothing else: the helper with an argument, or any other
    # command, still needs a password. -k ignores a cached sudo login, so a
    # recent fingerprint cannot make these pass.
    assert_eq "the helper with an argument needs a password" "refused" \
        "$(sudo -k -n /usr/local/bin/bench-compact-memory x >/dev/null 2>&1 && echo allowed || echo refused)"
    assert_eq "another command needs a password" "refused" \
        "$(sudo -k -n true >/dev/null 2>&1 && echo allowed || echo refused)"
}

test_helper_drops_all_caches_then_compacts() {
    # As a user the writes fail, so pin them in the file: drop every cache
    # (3: page cache and slab, which empties the GPU page pool through its
    # shrinker) and then compact, in that order, and nothing else under /proc.
    assert_eq "drop_caches=3 then compact_memory=1" \
        "echo 3 >/proc/sys/vm/drop_caches|echo 1 >/proc/sys/vm/compact_memory" \
        "$(grep -vE '^\s*#' "$HELPER" | grep -E '/proc/' | sed 's/^\s*//' | paste -sd'|')"
}

test_live_installed_matches_repo() {
    # The live tests run the installed copy; it must be the repo's helper.
    assert_eq "installed helper is the repo's" "same" \
        "$(cmp -s "$HELPER" /usr/local/bin/bench-compact-memory && echo same || echo differs)"
}

all_tests=(test_helper_refuses_arguments test_helper_fails_when_a_write_fails test_sudoers_rule_scoped
    test_bootstrap_step_installs_atomically test_live_helper_passwordless test_live_rule_scoped
    test_helper_drops_all_caches_then_compacts test_live_installed_matches_repo)
for t in "${@:-${all_tests[@]}}"; do
    echo "$t"
    "$t"
done
((failures == 0)) && echo "all passed" || { echo "$failures failed"; exit 1; }
