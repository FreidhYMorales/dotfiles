#!/usr/bin/env bash
# Tests for dotfiles/bootstrap.sh (story 10): what a fresh install sets up,
# read from the script's own install commands. The live_* tests compare it
# with this machine's explicitly installed packages.
# Usage: scripts/tests/bootstrap.test.sh [test_name ...]   (no args = all tests)
set -uo pipefail

ROOT="$(git rev-parse --show-toplevel)"
BOOTSTRAP="${BOOTSTRAP:-$ROOT/dotfiles/bootstrap.sh}"
EXCLUDED="${EXCLUDED:-$ROOT/dotfiles/bootstrap-excluded.txt}"
failures=0

assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then
        printf '  ok   %s\n' "$1"
    else
        printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"
        failures=$((failures + 1))
    fi
}

bootstrap_lines() { # -> bootstrap.sh with backslash continuations joined
    awk '{ if (sub(/\\$/, "")) { buf = buf $0 " "; next } print buf $0; buf = "" }' "$BOOTSTRAP"
}

bootstrap_packages() { # -> every package bootstrap.sh installs with pacman or yay, sorted
    bootstrap_lines | grep -oE '(pacman|yay) -S --needed --noconfirm[^|;&]*' |
        sed -E 's/^(pacman|yay) -S --needed --noconfirm//' | tr -s ' ' '\n' | grep -v '^$' | sort -u
}

installs() { # pkg -> yes|no
    bootstrap_packages | grep -qxF -- "$1" && echo yes || echo no
}

runs() { # pattern -> yes|no: a non-comment line of bootstrap.sh matches it
    # grep -c, not grep -q: under pipefail an early-exiting grep -q kills the
    # writer with SIGPIPE and turns a match into "no".
    [[ $(bootstrap_lines | grep -v '^\s*#' | grep -cE -- "$1") -gt 0 ]] && echo yes || echo no
}

test_zsh_plugins_without_omz() {
    # Story 01: .zshrc loads the plugins from /usr/share/zsh/plugins (pacman)
    # and fzf-tab from ~/.local/share/zsh/plugins/fzf-tab.
    local p
    for p in zsh-autosuggestions zsh-syntax-highlighting zsh-completions; do
        assert_eq "bootstrap installs $p from pacman" yes "$(installs "$p")"
    done
    assert_eq "bootstrap clones fzf-tab into ~/.local/share/zsh/plugins/fzf-tab" yes \
        "$(bootstrap_lines | grep -E 'git clone .*Aloxaf/fzf-tab' | grep -q '\.local/share/zsh/plugins/fzf-tab' && echo yes || echo no)"
}

test_removed_things_not_installed() {
    # Stories 01 and 05 removed Oh My Zsh with its powerlevel10k theme and
    # zsh-256color plugin, and Spotify with spicetify.
    local p
    for p in zsh-theme-powerlevel10k spotify spicetify-cli; do
        assert_eq "bootstrap does not install $p" no "$(installs "$p")"
    done
    assert_eq "bootstrap does not run the Oh My Zsh installer" no "$(runs ohmyzsh)"
    assert_eq "bootstrap does not clone zsh-256color" no "$(runs zsh-256color)"
}

test_no_magick_rock() {
    # snacks.image converts images with ImageMagick's `magick` binary; nothing
    # in the nvim config loads the magick Lua rock (that was image.nvim's).
    assert_eq "bootstrap does not install the magick Lua rock" no "$(runs 'luarocks .*install.*magick')"
    assert_eq "bootstrap installs ImageMagick for snacks.image" yes "$(installs imagemagick)"
}

test_pacman_files_database() {
    # Story 01: the command-not-found handler reads pacman's files database,
    # downloaded once at install and kept fresh by its timer.
    assert_eq "bootstrap downloads the pacman files database" yes "$(runs 'pacman -Fy')"
    assert_eq "bootstrap enables pacman-filesdb-refresh.timer" yes \
        "$(runs 'systemctl enable .*pacman-filesdb-refresh\.timer')"
}

test_pacman_sync_performs_full_upgrade() {
    # Arch does not support refreshing package databases without upgrading the
    # installed system; bootstrap installs packages immediately afterwards.
    assert_eq "bootstrap performs a full upgrade when syncing repositories" yes \
        "$(runs 'pacman -Syu')"
    assert_eq "bootstrap does not perform a database-only sync" no \
        "$(runs 'pacman -Sy([[:space:]]|$)')"
}

test_sensitive_configs_use_staged_atomic_replacements() {
    # PAM/SDDM files must be fully staged on the destination filesystem before
    # replacing the live path, so a failed copy cannot truncate the active file.
    assert_eq "SDDM config replacement is staged" yes \
        "$(runs 'install .*deadlock\.conf.*\.bootstrap-new')"
    assert_eq "PAM config replacement is staged" yes \
        "$(runs 'install .*system/pam\.d/.* .*\.bootstrap-new')"
    assert_eq "staged config files are renamed into place" yes \
        "$(runs 'mv -f .*\.bootstrap-new')"
}

test_yay_build_uses_and_cleans_unique_temp_directory() {
    # A failed/interrupted AUR build must not leave or trust a shared /tmp/yay.
    local dir status clone_path
    dir=$(mktemp -d)
    mkdir -p "$dir/bin" "$dir/tmp" "$dir/root"
    for tool in bash mkdir mktemp rm; do ln -s "$(command -v "$tool")" "$dir/bin/$tool"; done
    cat >"$dir/bin/git" <<'GIT'
#!/usr/bin/env bash
printf '%s\n' "$3" >"$TMPDIR/cloned-to"
mkdir -p "$3"
GIT
    cat >"$dir/bin/makepkg" <<'MAKEPKG'
#!/usr/bin/env bash
printf '%s\n' "$PWD" >"$TMPDIR/built-in"
exit "${MAKEPKG_STATUS:-0}"
MAKEPKG
    chmod +x "$dir/bin/git" "$dir/bin/makepkg"

    status=0
    TMPDIR="$dir/tmp" PATH="$dir/bin" HOME="$dir/home" bash -euo pipefail -c \
        "$(awk 'index($0, "step ") == 1 && index($0, "yay") > 0 {on = 1; next} on && index($0, "step ") == 1 {exit} on' "$BOOTSTRAP")" \
        >/dev/null 2>&1 || status=$?
    clone_path=$(<"$dir/tmp/cloned-to")
    assert_eq "yay clone uses a unique temporary path" yes \
        "$([[ $clone_path != /tmp/yay && -d $dir/tmp && $clone_path == "$dir/tmp/"* ]] && echo yes || echo no)"
    assert_eq "successful yay build cleans its temporary directory" no \
        "$([[ -e $clone_path ]] && echo yes || echo no)"

    status=0
    MAKEPKG_STATUS=1 TMPDIR="$dir/tmp" PATH="$dir/bin" HOME="$dir/home" bash -euo pipefail -c \
        "$(awk 'index($0, "step ") == 1 && index($0, "yay") > 0 {on = 1; next} on && index($0, "step ") == 1 {exit} on' "$BOOTSTRAP")" \
        >/dev/null 2>"$dir/stderr" || status=$?
    clone_path=$(<"$dir/tmp/cloned-to")
    assert_eq "failed yay build returns failure" 1 "$status"
    [[ $status -eq 1 ]] || printf '       stderr: %s\n' "$(<"$dir/stderr")"
    assert_eq "failed yay build cleans its temporary directory" no \
        "$([[ -e ${clone_path%/yay} ]] && echo yes || echo no)"
    rm -rf "$dir"
}

test_story_packages_installed() {
    # Story 06: mpd-mpris exposes mpd to playerctl and the shell's media
    # widgets as a user service. Story 07: xdg-terminal-exec opens
    # Terminal=true entries (nvim, yazi) in kitty.
    assert_eq "bootstrap installs mpd-mpris" yes "$(installs mpd-mpris)"
    assert_eq "bootstrap enables the mpd-mpris user service" yes \
        "$(runs 'systemctl --user enable .*mpd-mpris')"
    assert_eq "bootstrap installs xdg-terminal-exec" yes "$(installs xdg-terminal-exec)"
}

test_reinstall_app_inventory_is_accounted_for() {
    local pkg
    for pkg in cups cups-pk-helper system-config-printer gst-plugin-pipewire \
        steam prismlauncher epic-games-launcher-bin; do
        assert_eq "bootstrap installs $pkg" yes "$(installs "$pkg")"
    done

    for pkg in ggml-sycl ggml-vulkan intel-compute-runtime llama-cpp ghostscript libpulse yay-debug; do
        assert_eq "inventory excludes $pkg with a reason" yes \
            "$(grep -qE "^${pkg}[[:space:]]+#.+$" "$EXCLUDED" && echo yes || echo no)"
    done
}

test_matugen_server_enabled() {
    # Chromium's matugen-vars extension fetches palette CSS from this user
    # service; deploy it before enabling and starting the unit.
    assert_eq "bootstrap reloads user systemd units" yes \
        "$(runs 'systemctl --user daemon-reload')"
    assert_eq "bootstrap enables and starts matugen-server" yes \
        "$(runs 'systemctl --user enable --now matugen-server\.service')"
}

excluded_packages() { # -> package names in bootstrap-excluded.txt, sorted
    [[ -f "$EXCLUDED" ]] || return 0
    grep -v '^\s*\(#\|$\)' "$EXCLUDED" | awk '{print $1}' | sort -u
}

test_exclusions_have_reasons() {
    # Each exclusion says why in a trailing comment, and none of them is also
    # installed by bootstrap.sh (that would make the reason a lie).
    local no_reason both
    assert_eq "exclusion list has entries" yes "$([[ -n $(excluded_packages) ]] && echo yes || echo no)"
    no_reason=$(grep -v '^\s*\(#\|$\)' "$EXCLUDED" | grep -v '^\S\+\s\+#\s*\S' | xargs)
    assert_eq "exclusions without a reason" "" "$no_reason"
    both=$(comm -12 <(excluded_packages) <(bootstrap_packages) | xargs)
    assert_eq "exclusions that bootstrap.sh also installs" "" "$both"
}

test_docs_name_only_current_things() {
    # Stories 01, 05 and 08 removed Oh My Zsh (and its p10k prompt), spicetify
    # and get-location: no bootstrap comment, install.sh or dotfiles README
    # may still describe them as part of the setup.
    local stale
    stale=$(grep -ohiE 'oh-my-zsh|\bOMZ\b|p10k|powerlevel10k|spicetify|spotify|get-location' \
        "$BOOTSTRAP" "$ROOT/install.sh" "$ROOT/dotfiles/README.md" | sort -u | xargs)
    assert_eq "removed things still named in bootstrap.sh, install.sh, dotfiles/README.md" "" "$stale"
    # The README's package table lists exactly the Stow packages in dotfiles/.
    assert_eq "dotfiles/README.md package table matches dotfiles/" \
        "$(find "$ROOT/dotfiles" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | xargs)" \
        "$(grep -oE '^\| `[a-z0-9-]+` \|' "$ROOT/dotfiles/README.md" | tr -d '|` ' | sort -u | xargs)"
}

logind_step_restarts() { # session types... -> yes|no: the logind step restarts systemd-logind
    # Runs bootstrap.sh's own logind step under its strict mode, with loginctl
    # faked to report one session per given type and sudo only logging.
    local dir types=("$@") i out
    dir=$(mktemp -d)
    mkdir -p "$dir/bin" "$dir/repo/system/logind/logind.conf.d"
    touch "$dir/repo/system/logind/logind.conf.d/deadlock.conf"
    {
        echo '#!/usr/bin/env bash'
        echo 'case "$1" in'
        printf '  list-sessions) '
        for i in "${!types[@]}"; do printf 'echo "%d 1000 deadlock seat0 1 user tty1 no -"; ' "$((i + 2))"; done
        echo ';;'
        echo '  show-session) case "$2" in'
        for i in "${!types[@]}"; do printf '    %d) echo %s ;;\n' "$((i + 2))" "${types[$i]}"; done
        echo '  esac ;;'
        echo 'esac'
    } >"$dir/bin/loginctl"
    printf '#!/usr/bin/env bash\necho "$*" >>"%s/sudo.log"\n' "$dir" >"$dir/bin/sudo"
    chmod +x "$dir/bin/loginctl" "$dir/bin/sudo"
    awk '/^step "logind: power button config"/ {on = 1; next} on && /^step / {exit} on' "$BOOTSTRAP" >"$dir/step.sh"
    PATH="$dir/bin:$PATH" REPO_ROOT="$dir/repo" bash -euo pipefail "$dir/step.sh" >/dev/null 2>&1
    out=$(grep -c 'systemctl restart systemd-logind' "$dir/sudo.log" 2>/dev/null)
    rm -rf "$dir"
    [[ ${out:-0} -gt 0 ]] && echo yes || echo no
}

test_rerun_keeps_graphical_session() {
    # Restarting logind under a running desktop drops the user to SDDM; on a
    # fresh install with no graphical session it is safe and applies the conf.
    assert_eq "logind is not restarted with a wayland session and a manager session" no \
        "$(logind_step_restarts wayland unspecified)"
    assert_eq "logind is not restarted with a manager session listed before the wayland one" no \
        "$(logind_step_restarts unspecified wayland)"
    assert_eq "logind is restarted with no graphical session (fresh install)" yes \
        "$(logind_step_restarts tty unspecified)"
}

yazi_step_finishes() { # ya-exit-code -> yes|no: the yazi plugins step lets bootstrap go on
    local dir status
    dir=$(mktemp -d)
    mkdir -p "$dir/bin"
    printf '#!/usr/bin/env bash\nexit %d\n' "$1" >"$dir/bin/ya"
    chmod +x "$dir/bin/ya"
    { awk '/^step "Post-install: yazi plugins"/ {on = 1; next} on && /^step / {exit} on' "$BOOTSTRAP"
      echo 'echo REACHED_NEXT_STEP'; } >"$dir/step.sh"
    status=$(PATH="$dir/bin:$PATH" bash -euo pipefail "$dir/step.sh" 2>/dev/null | tail -1)
    rm -rf "$dir"
    [[ $status == REACHED_NEXT_STEP ]] && echo yes || echo no
}

test_yazi_plugin_failure_does_not_abort() {
    # A failed plugin fetch (network, corrupt cache) must not cut off the
    # post-install steps that follow it (MPD, web apps, Quickshell state).
    assert_eq "bootstrap goes on after ya pkg install fails" yes "$(yazi_step_finishes 1)"
    assert_eq "bootstrap goes on after ya pkg install succeeds" yes "$(yazi_step_finishes 0)"
}

test_live_every_explicit_package_accounted_for() {
    # Every package explicitly installed on this ThinkPad is either installed
    # by bootstrap.sh or listed in bootstrap-excluded.txt with a reason.
    local missing
    missing=$(comm -23 <(pacman -Qqe | sort -u) \
        <(sort -u <(bootstrap_packages) <(excluded_packages)) | xargs)
    assert_eq "explicit packages neither in bootstrap nor excluded" "" "$missing"
}

SDDM_STEP='SDDM: install notch-lock theme'

sddm_sandbox() { # dir -> fake sudo that runs commands with /usr/share, /var/lib and /etc under dir/root
    # Ownership flags are logged but dropped (no root here); everything else
    # really runs, so the notch's own installer copies the theme.
    mkdir -p "$1/bin" "$1/root/usr/share/sddm/themes" "$1/root/var/lib" "$1/home"
    cat >"$1/bin/sudo" <<SUDO
#!/usr/bin/env bash
echo "\$*" >>"$1/sudo.log"
args=()
while [[ \$# -gt 0 ]]; do
    case "\$1" in
        -o|-g) shift 2; continue ;;
    esac
    a="\$1"; a="\${a//\/usr\/share\//$1/root/usr/share/}"; a="\${a//\/var\/lib\//$1/root/var/lib/}"; a="\${a//\/etc\//$1/root/etc/}"
    args+=("\$a"); shift
done
exec "\${args[@]}"
SUDO
    chmod +x "$1/bin/sudo"
}

run_bootstrap_step() { # dir step-title -> runs that bootstrap.sh step in the sandbox, prints the last line
    { awk -v t="step \"$2\"" '$0 == t {on = 1; next} on && /^step / {exit} on' "$BOOTSTRAP"
      echo 'echo REACHED_NEXT_STEP'; } >"$1/step.sh"
    HOME="$1/home" USER=deadlock PATH="$1/bin:$PATH" SCRIPT_DIR="$ROOT/dotfiles" REPO_ROOT="$ROOT" \
        bash -euo pipefail "$1/step.sh" 2>"$1/stderr" | tail -1
}

test_sddm_step_installs_notch_lock() {
    # A fresh install gets the live setup: the notch-lock theme from the notch
    # submodule, its theme.conf.user linked to a shared data dir the user
    # owns and the sddm group reads (setgid, 2750), and the notch told to
    # publish the greeter wallpaper there.
    local dir r
    dir=$(mktemp -d)
    sddm_sandbox "$dir"
    r="$dir/root"
    assert_eq "notch-lock step finishes" REACHED_NEXT_STEP "$(run_bootstrap_step "$dir" "$SDDM_STEP")"
    assert_eq "notch-lock theme installed" yes \
        "$([[ -f $r/usr/share/sddm/themes/notch-lock/Main.qml ]] && echo yes || echo no)"
    assert_eq "theme.conf.user links into the shared data dir" \
        "$r/var/lib/quickshell-notch-sddm/theme.conf.user" \
        "$(readlink "$r/usr/share/sddm/themes/notch-lock/theme.conf.user")"
    assert_eq "shared data dir is setgid and closed to others" 2750 \
        "$(stat -c %a "$r/var/lib/quickshell-notch-sddm" 2>/dev/null)"
    assert_eq "shared data dir is owned by the user, group sddm" yes \
        "$(grep -qE 'install .*-o deadlock -g sddm -m 2750 /var/lib/quickshell-notch-sddm' "$dir/sudo.log" 2>/dev/null && echo yes || echo no)"
    assert_eq "notch publishes the greeter to the shared data dir" /var/lib/quickshell-notch-sddm \
        "$(cat "$dir/home/.local/state/quickshell-notch/sddm-target.txt" 2>/dev/null)"
    rm -rf "$dir"
}

test_sddm_step_rerun_keeps_installed_greeter() {
    # On a re-run the theme and the staged greeter data are already there:
    # the notch's installer refuses to replace a theme, so the step must leave
    # both alone and let bootstrap go on instead of aborting under set -e.
    local dir r
    dir=$(mktemp -d)
    sddm_sandbox "$dir"
    r="$dir/root"
    mkdir -p "$r/usr/share/sddm/themes/notch-lock" "$r/var/lib/quickshell-notch-sddm"
    echo installed >"$r/usr/share/sddm/themes/notch-lock/marker"
    echo 'background=file:///var/lib/quickshell-notch-sddm/background-a' \
        >"$r/var/lib/quickshell-notch-sddm/theme.conf.user"
    assert_eq "re-run finishes the notch-lock step" REACHED_NEXT_STEP "$(run_bootstrap_step "$dir" "$SDDM_STEP")"
    assert_eq "re-run keeps the installed theme" installed \
        "$(cat "$r/usr/share/sddm/themes/notch-lock/marker" 2>/dev/null)"
    assert_eq "re-run keeps the staged greeter config" \
        'background=file:///var/lib/quickshell-notch-sddm/background-a' \
        "$(cat "$r/var/lib/quickshell-notch-sddm/theme.conf.user" 2>/dev/null)"
    rm -rf "$dir"
}

test_repo_sddm_config_selects_notch_lock() {
    # The repo config bootstrap copies to /etc/sddm.conf.d is the one that
    # picks the greeter: notch-lock, with no import path into the silent theme.
    local conf="$ROOT/system/sddm/sddm.conf.d/deadlock.conf"
    assert_eq "repo SDDM config selects notch-lock" "Current=notch-lock" \
        "$(grep -E '^Current=' "$conf")"
    assert_eq "repo SDDM config names no silent theme path" "" \
        "$(grep -n 'themes/silent' "$conf")"
}

test_silent_theme_and_sync_helper_gone() {
    # notch-lock replaced the silent theme (story 19): its files, its root
    # sync helper and the NOPASSWD sudoers entry for it are not shipped or
    # installed any more.
    local left="" f
    for f in system/sddm/themes/silent dotfiles/matugen/.config/matugen/sddm-theme-sync; do
        [[ -e "$ROOT/$f" ]] && left+="$f "
    done
    assert_eq "silent theme and sync helper are not in the repo" "" "$left"
    assert_eq "bootstrap installs no sddm-theme-sync helper" no "$(runs 'sddm-theme-sync')"
    # The only sudoers entry bootstrap may write is the benchmark memory helper's
    # (story 24); the sddm sync helper's entry must not come back.
    assert_eq "bootstrap writes no sudoers entry but the bench helper's" "bench-compact-memory" \
        "$(bootstrap_lines | grep -v '^\s*#' | grep -oE '/etc/sudoers\.d/?[A-Za-z0-9._-]*' |
            sed 's|.*/||; s/\.bootstrap-new$//' | sort -u | tr '\n' ' ' | sed 's/ $//')"
    assert_eq "bootstrap installs no silent theme" no "$(runs 'themes/silent')"
}

STATE_STEP='Post-install: default Quickshell state'

state_step_fresh() { # dir -> runs the default-state step in the sandbox, prints FRESH_WALLPAPER_STATE
    { awk -v t="step \"$STATE_STEP\"" '$0 == t {on = 1; next} on && /^step / {exit} on' "$BOOTSTRAP"
      echo 'echo "$FRESH_WALLPAPER_STATE"'; } >"$1/step.sh"
    HOME="$1/home" PATH="$1/bin:$PATH" bash -euo pipefail "$1/step.sh" 2>"$1/stderr" | tail -1
}

test_fresh_install_seeds_notch_state() {
    # The notch reads its wallpaper and theme mode from its own state dir; a
    # fresh install seeds both there (default wallpaper, content scheme, dark)
    # and nothing in the old Quickshell state dir. A re-run keeps the pick.
    local dir h n
    dir=$(mktemp -d)
    sddm_sandbox "$dir"
    h="$dir/home"
    n="$h/.local/state/quickshell-notch"
    mkdir -p "$h/.config/hypr/assets"
    echo png >"$h/.config/hypr/assets/arch.png"
    assert_eq "fresh install is detected" true "$(state_step_fresh "$dir")"
    assert_eq "notch wallpaper seeded with the default" "$h/Pictures/Wallpaper/arch.png" \
        "$(cat "$n/wallpaper.txt" 2>/dev/null)"
    assert_eq "notch theme seeded dark content scheme" '{"mode":"scheme-content","variant":"dark"}' \
        "$(cat "$n/theme.json" 2>/dev/null)"
    assert_eq "old Quickshell state dir not created" no \
        "$([[ -e $h/.local/state/quickshell ]] && echo yes || echo no)"
    echo "$h/Pictures/Wallpaper/tiger.jpg" >"$n/wallpaper.txt"
    echo '{"mode":"scheme-tonal-spot","variant":"light"}' >"$n/theme.json"
    assert_eq "re-run is not a fresh install" false "$(state_step_fresh "$dir")"
    assert_eq "re-run keeps the picked wallpaper" "$h/Pictures/Wallpaper/tiger.jpg" "$(cat "$n/wallpaper.txt")"
    assert_eq "re-run keeps the picked theme" '{"mode":"scheme-tonal-spot","variant":"light"}' "$(cat "$n/theme.json")"
    rm -rf "$dir"
}

test_docs_describe_the_notch_lock_greeter() {
    # Story 19 replaced the silent theme with notch-lock and moved the
    # first-boot state to the notch: the project docs must not describe the
    # removed theme, its sudo helper or the old shell's wallpaper services.
    local stale
    stale=$(grep -noiE 'silent|sddm-theme-sync|custom\.conf|qs-current|Wallpapers\.qml|ColoursEngine' \
        "$ROOT/CLAUDE.md" "$ROOT/system/sddm/README.md")
    assert_eq "docs name no silent theme, sync helper or old wallpaper services" "" "$stale"
    assert_eq "SDDM README describes notch-lock" yes \
        "$(grep -q 'notch-lock' "$ROOT/system/sddm/README.md" && echo yes || echo no)"
}

test_sddm_step_greeter_config_readable_only_by_sddm() {
    # The greeter reads theme.conf.user through the sddm group; the user (the
    # notch) writes it. Nobody else may read it, and the sddm group may not
    # write it.
    local dir r
    dir=$(mktemp -d)
    sddm_sandbox "$dir"
    r="$dir/root"
    run_bootstrap_step "$dir" "$SDDM_STEP" >/dev/null
    assert_eq "greeter config is 640" 640 \
        "$(stat -c %a "$r/var/lib/quickshell-notch-sddm/theme.conf.user" 2>/dev/null)"
    assert_eq "greeter config is owned by the user, group sddm" yes \
        "$(grep -qE 'install -o deadlock -g sddm -m 640 /dev/null /var/lib/quickshell-notch-sddm/theme.conf.user' "$dir/sudo.log" && echo yes || echo no)"
    rm -rf "$dir"
}

test_reference_docs_describe_the_notch_pipeline() {
    # The repo README and the matugen pipeline reference (a read-first doc in
    # CLAUDE.md) must not describe the removed silent theme, its sudo helper,
    # the old Quickshell state dir or the old shell's theming service.
    local stale
    stale=$(grep -noiE 'silent|sddm-theme-sync|custom\.conf|qs-current|local/state/quickshell/|ColoursEngine' \
        "$ROOT/README.md" "$ROOT/backup/references/matugen-pipeline-reference.md")
    assert_eq "reference docs name no silent theme, sync helper or old shell state" "" "$stale"
    assert_eq "matugen reference describes the notch-lock greeter" yes \
        "$(grep -q 'notch-lock' "$ROOT/backup/references/matugen-pipeline-reference.md" && echo yes || echo no)"
}

root_on_luks_says() { # findmnt-source "lsblk -s types" -> yes|no from bootstrap.sh's root_on_luks
    # findmnt and lsblk are faked: findmnt reports the given root source and
    # lsblk lists the given device types only for the bracket-free device.
    local dir out
    dir=$(mktemp -d)
    mkdir -p "$dir/bin"
    printf '#!/usr/bin/env bash\necho "%s"\n' "$1" >"$dir/bin/findmnt"
    printf '#!/usr/bin/env bash\n[[ "${@: -1}" == "%s" ]] && printf "%%b\\n" "%s"\n' "${1%%\[*}" "$2" >"$dir/bin/lsblk"
    chmod +x "$dir/bin/findmnt" "$dir/bin/lsblk"
    { awk '/^root_on_luks\(\) \{/ {on = 1} on {print} on && /^\}/ {exit}' "$BOOTSTRAP"
      echo 'root_on_luks && echo yes || echo no'; } >"$dir/fn.sh"
    out=$(PATH="$dir/bin:$PATH" bash -euo pipefail "$dir/fn.sh" 2>/dev/null)
    rm -rf "$dir"
    echo "${out:-missing}"
}

test_root_on_luks_detection() {
    # Every encryption-only step (autologin, sd-encrypt, rd.luks) hangs on
    # this answer; a wrong yes would give an unencrypted machine autologin.
    assert_eq "root on a LUKS mapping is encrypted" yes "$(root_on_luks_says /dev/mapper/root 'crypt\npart\ndisk')"
    assert_eq "root on LVM inside LUKS is encrypted" yes "$(root_on_luks_says /dev/mapper/vg-root 'lvm\ncrypt\npart\ndisk')"
    assert_eq "btrfs subvolume on LUKS is encrypted" yes "$(root_on_luks_says '/dev/mapper/root[/@]' 'crypt\npart\ndisk')"
    assert_eq "root on a plain partition is not encrypted" no "$(root_on_luks_says /dev/nvme0n1p5 'part\ndisk')"
}

test_live_root_is_not_on_luks() {
    # This ThinkPad's root is a plain ext4 partition today: the real tools
    # must take the plain path (no autologin).
    local out
    out=$({ awk '/^root_on_luks\(\) \{/ {on = 1} on {print} on && /^\}/ {exit}' "$BOOTSTRAP"
            echo 'root_on_luks && echo yes || echo no'; } | bash -euo pipefail 2>/dev/null)
    assert_eq "this machine takes the plain path" no "${out:-missing}"
}

BOOT_SPLASH_STEP='Boot splash: Plymouth (bgrt) and a systemd initramfs'

luks_sandbox() { # dir yes|no -> sandbox whose root is (or is not) on LUKS, with inert boot tools
    sddm_sandbox "$1"
    mkdir -p "$1/root/etc/default"
    if [[ $2 == yes ]]; then
        printf '#!/usr/bin/env bash\necho /dev/mapper/root\n' >"$1/bin/findmnt"
        printf '#!/usr/bin/env bash\nprintf "crypt\\npart\\ndisk\\n"\n' >"$1/bin/lsblk"
    else
        printf '#!/usr/bin/env bash\necho /dev/nvme0n1p5\n' >"$1/bin/findmnt"
        printf '#!/usr/bin/env bash\nprintf "part\\ndisk\\n"\n' >"$1/bin/lsblk"
    fi
    local tool
    for tool in pacman plymouth-set-default-theme mkinitcpio grub-mkconfig; do
        printf '#!/usr/bin/env bash\nexit 0\n' >"$1/bin/$tool"
    done
    chmod +x "$1"/bin/*
}

run_step_with_detection() { # dir step-title -> like run_bootstrap_step, with root_on_luks defined
    { awk '/^root_on_luks\(\) \{/ {on = 1} on {print} on && /^\}/ {exit}' "$BOOTSTRAP"
      awk -v t="step \"$2\"" '$0 == t {on = 1; next} on && /^step / {exit} on' "$BOOTSTRAP"
      echo 'echo REACHED_NEXT_STEP'; } >"$1/step.sh"
    HOME="$1/home" USER=deadlock PATH="$1/bin:$PATH" SCRIPT_DIR="$ROOT/dotfiles" REPO_ROOT="$ROOT" \
        bash -euo pipefail "$1/step.sh" 2>"$1/stderr" | tail -1
}

boot_splash_result() { # yes|no -> "<last line>|<HOOKS line>|<COMPRESSION line>|<plymouth installed>|<bgrt set>"
    local dir conf
    dir=$(mktemp -d)
    luks_sandbox "$dir" "$1"
    conf="$dir/root/etc/mkinitcpio.conf"
    printf '%s\n' 'MODULES=()' \
        'HOOKS=(base udev autodetect microcode modconf kms keyboard keymap consolefont block resume filesystems fsck)' \
        'COMPRESSION="lz4"' >"$conf"
    local last
    last=$(run_step_with_detection "$dir" "$BOOT_SPLASH_STEP")
    printf '%s|%s|%s|%s|%s\n' "$last" "$(grep '^HOOKS=' "$conf")" "$(grep '^COMPRESSION=' "$conf")" \
        "$(grep -qE 'pacman -S .*plymouth' "$dir/sudo.log" 2>/dev/null && echo yes || echo no)" \
        "$(grep -qx 'plymouth-set-default-theme bgrt' "$dir/sudo.log" 2>/dev/null && echo yes || echo no)"
    rm -rf "$dir"
}

test_boot_splash_on_both_paths() {
    # Both installs show the bgrt splash from a systemd initramfs (sd-vconsole
    # keeps the TTY font, systemd handles resume); only a LUKS root adds
    # sd-encrypt, so Plymouth asks the passphrase. Other settings are kept.
    local base='base systemd autodetect microcode modconf kms keyboard sd-vconsole plymouth block'
    assert_eq "LUKS install: bgrt splash, sd-encrypt initramfs" \
        "REACHED_NEXT_STEP|HOOKS=($base sd-encrypt filesystems fsck)|COMPRESSION=\"lz4\"|yes|yes" \
        "$(boot_splash_result yes)"
    assert_eq "plain install: bgrt splash, systemd initramfs without sd-encrypt" \
        "REACHED_NEXT_STEP|HOOKS=($base filesystems fsck)|COMPRESSION=\"lz4\"|yes|yes" \
        "$(boot_splash_result no)"
}

LOGIN_STEP='Login: SDDM autologin on a LUKS root'

luks_login_result() { # yes|no -> one line per installed piece, "-" when absent
    local dir r conf pam dropin
    dir=$(mktemp -d)
    luks_sandbox "$dir" "$1"
    r="$dir/root"
    run_step_with_detection "$dir" "$LOGIN_STEP" >"$dir/last"
    conf="$r/etc/sddm.conf.d/luks-autologin.conf"
    pam="$r/etc/pam.d/sddm-autologin"
    dropin="$r/etc/systemd/system/sddm.service.d/luks.conf"
    echo "step: $(cat "$dir/last")"
    echo "autologin: $( [[ -f $conf ]] && grep -E '^(User|Session|Relogin)=' "$conf" | xargs || echo -)"
    echo "keyring auth: $( [[ -f $pam ]] && awk '$1 ~ /auth/ && /pam_(systemd_loadkey|gnome_keyring)/ {print $3}' "$pam" | xargs || echo -)"
    echo "sddm.service: $( [[ -f $dropin ]] && grep -E '^(KeyringMode|ExecStartPre)=' "$dropin" | xargs || echo -)"
    rm -rf "$dir"
}

test_luks_login_only_on_luks() {
    # A LUKS root logs in once per boot with no greeter (Relogin=false keeps
    # the logout greeter), the keyring unlocked from the LUKS passphrase
    # (pam_systemd_loadkey before pam_gnome_keyring, SDDM allowed to read
    # root's keyring) and Plymouth's last frame kept until the session paints.
    # A plain root gets none of it: autologin there would be no login at all.
    assert_eq "LUKS install: autologin, keyring unlock, retained splash" \
        "step: REACHED_NEXT_STEP
autologin: User=deadlock Session=hyprland-uwsm.desktop Relogin=false
keyring auth: pam_systemd_loadkey.so pam_gnome_keyring.so
sddm.service: KeyringMode=inherit ExecStartPre=-/usr/bin/plymouth quit --retain-splash" \
        "$(luks_login_result yes)"
    assert_eq "plain install: no autologin pieces" \
        "step: REACHED_NEXT_STEP
autologin: -
keyring auth: -
sddm.service: -" \
        "$(luks_login_result no)"
}

test_plain_login_rerun_removes_stale_luks_autologin() {
    local dir r
    dir=$(mktemp -d)
    luks_sandbox "$dir" no
    r="$dir/root"
    mkdir -p "$r/etc/sddm.conf.d" "$r/etc/pam.d" "$r/etc/systemd/system/sddm.service.d"
    touch "$r/etc/sddm.conf.d/luks-autologin.conf"
    touch "$r/etc/pam.d/sddm-autologin"
    touch "$r/etc/systemd/system/sddm.service.d/luks.conf"
    touch "$r/etc/sddm.conf.d/custom.conf" "$r/etc/pam.d/sddm"
    touch "$r/etc/systemd/system/sddm.service.d/other.conf"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/systemctl.log"\n' "$dir" >"$dir/bin/systemctl"
    chmod +x "$dir/bin/systemctl"

    run_step_with_detection "$dir" "$LOGIN_STEP" >/dev/null

    assert_eq "plain rerun removes SDDM autologin override" no \
        "$([[ -e $r/etc/sddm.conf.d/luks-autologin.conf ]] && echo yes || echo no)"
    assert_eq "plain rerun removes LUKS autologin PAM service" no \
        "$([[ -e $r/etc/pam.d/sddm-autologin ]] && echo yes || echo no)"
    assert_eq "plain rerun removes SDDM LUKS drop-in" no \
        "$([[ -e $r/etc/systemd/system/sddm.service.d/luks.conf ]] && echo yes || echo no)"
    assert_eq "plain rerun preserves unrelated SDDM and PAM config" yes \
        "$([[ -e $r/etc/sddm.conf.d/custom.conf && -e $r/etc/pam.d/sddm ]] && echo yes || echo no)"
    assert_eq "plain rerun preserves other SDDM service drop-ins" yes \
        "$([[ -e $r/etc/systemd/system/sddm.service.d/other.conf ]] && echo yes || echo no)"
    assert_eq "plain rerun reloads systemd units" daemon-reload \
        "$(rg -x 'daemon-reload' "$dir/systemctl.log" 2>/dev/null)"
    rm -rf "$dir"
}

test_docs_describe_both_login_paths() {
    # Story 20: bootstrap sets up the bgrt splash on every install and SDDM
    # autologin only on a LUKS root. CLAUDE.md and the login plan say so; the
    # plan no longer promises a notch-themed splash that does not exist.
    local claude="$ROOT/CLAUDE.md" plan="$ROOT/docs/plans/dotfiles-audit/login-reinstall-plan.md"
    assert_eq "CLAUDE.md names the bgrt splash and the LUKS-only autologin" "yes yes" \
        "$(rg -q 'bgrt' "$claude" && echo yes || echo no) $(rg -q 'luks-autologin\.conf' "$claude" && echo yes || echo no)"
    assert_eq "login plan uses bgrt and names the plain path" "yes yes" \
        "$(rg -q 'bgrt' "$plan" && echo yes || echo no) $(rg -qi 'without LUKS' "$plan" && echo yes || echo no)"
    assert_eq "login plan promises no notch-themed splash" "" \
        "$(rg -n 'theme with the notch image' "$plan")"
}

UKI_CMDLINE_STEP='Boot: kernel cmdline for the UKI'

uki_cmdline_result() { # yes|no swap|noswap -> /etc/kernel/cmdline after the step ran twice
    # Fakes: findmnt names the root device, lsblk answers its PARTUUID and its
    # device chain (crypt mapping "root" on a crypto_LUKS partition, or a
    # plain partition), swapon lists a swap partition (or none), blkid its UUID.
    local dir
    dir=$(mktemp -d)
    luks_sandbox "$dir" "$1"
    if [[ $1 == yes ]]; then
        printf '#!/usr/bin/env bash\necho /dev/mapper/root\n' >"$dir/bin/findmnt"
        cat >"$dir/bin/lsblk" <<'LSBLK'
#!/usr/bin/env bash
case " $* " in
    *" -sPno "*) echo 'NAME="root" TYPE="crypt" FSTYPE="ext4" UUID="aaaa-root"'
                 echo 'NAME="nvme0n1p5" TYPE="part" FSTYPE="crypto_LUKS" UUID="1111-luks"' ;;
    *PARTUUID*) echo "" ;;
    *) printf 'crypt\npart\ndisk\n' ;;
esac
LSBLK
    else
        cat >"$dir/bin/lsblk" <<'LSBLK'
#!/usr/bin/env bash
case " $* " in
    *PARTUUID*) echo pppp-part ;;
    *" -sPno "*) echo 'NAME="nvme0n1p5" TYPE="part" FSTYPE="ext4" UUID="bbbb-root"' ;;
    *) printf 'part\ndisk\n' ;;
esac
LSBLK
    fi
    if [[ $2 == swap ]]; then
        printf '#!/usr/bin/env bash\necho "/dev/zram0 partition"\necho "/dev/nvme0n1p6 partition"\n' >"$dir/bin/swapon"
        printf '#!/usr/bin/env bash\necho zram-uuid\n' >"$dir/bin/zram-unused"
        printf '#!/usr/bin/env bash\n[[ "${@: -1}" == /dev/nvme0n1p6 ]] && echo 5555-swap\n' >"$dir/bin/blkid"
    else
        printf '#!/usr/bin/env bash\necho "/dev/zram0 partition"\n' >"$dir/bin/swapon"
        printf '#!/usr/bin/env bash\nexit 2\n' >"$dir/bin/blkid"
    fi
    chmod +x "$dir"/bin/*
    run_step_with_detection "$dir" "$UKI_CMDLINE_STEP" >/dev/null
    run_step_with_detection "$dir" "$UKI_CMDLINE_STEP" >/dev/null
    cat "$dir/root/etc/kernel/cmdline" 2>/dev/null || echo missing
    rm -rf "$dir"
}

test_uki_cmdline_on_both_paths() {
    # The UKI carries the whole cmdline: root, rw, today's options (zswap off
    # for zram, quiet boot), the splash, resume to the real swap partition
    # (never zram) and, on LUKS only, the mapping sd-encrypt opens. A re-run
    # writes the same line again.
    local opts='rw zswap.enabled=0 quiet loglevel=3 nowatchdog splash'
    assert_eq "plain install with swap" "root=PARTUUID=pppp-part $opts resume=UUID=5555-swap" \
        "$(uki_cmdline_result no swap)"
    assert_eq "LUKS install with swap" "root=/dev/mapper/root $opts resume=UUID=5555-swap rd.luks.name=1111-luks=root" \
        "$(uki_cmdline_result yes swap)"
    assert_eq "plain install without a swap partition" "root=PARTUUID=pppp-part $opts" \
        "$(uki_cmdline_result no noswap)"
}

UKI_ENTRY_STEP='Boot: UKI from the firmware'

uki_entry_result() { # entry-exists:yes|no -> "<default_uki line>|<efibootmgr --create calls>"
    # Fakes: bootctl reports the ESP at /boot/efi, on nvme0n1 partition 1; the
    # firmware lists GRUB only, or GRUB plus an "Arch Linux" entry.
    local dir preset
    dir=$(mktemp -d)
    luks_sandbox "$dir" no
    printf '#!/usr/bin/env bash\necho /boot/efi\n' >"$dir/bin/bootctl"
    printf '#!/usr/bin/env bash\n[[ "${@: -1}" == /boot/efi ]] && echo /dev/nvme0n1p1 || echo /dev/nvme0n1p5\n' >"$dir/bin/findmnt"
    cat >"$dir/bin/lsblk" <<'LSBLK'
#!/usr/bin/env bash
case " $* " in
    *PKNAME*) echo nvme0n1 ;;
    *PARTN*) echo 1 ;;
    *) printf 'part\ndisk\n' ;;
esac
LSBLK
    {
        echo '#!/usr/bin/env bash'
        echo '[[ $# -gt 0 ]] && exit 0'
        echo 'echo "BootOrder: 0004"'
        printf 'printf "Boot0004* GRUB\\tHD(1,GPT,x)/\\\\EFI\\\\GRUB\\\\grubx64.efi\\n"\n'
        [[ $1 == yes ]] && printf 'printf "Boot0006* Arch Linux\\tHD(1,GPT,x)/\\\\EFI\\\\Linux\\\\arch-linux.efi\\n"\n'
    } >"$dir/bin/efibootmgr"
    chmod +x "$dir"/bin/*
    preset="$dir/root/etc/mkinitcpio.d/linux.preset"
    mkdir -p "${preset%/*}"
    printf '%s\n' "PRESETS=('default')" 'default_image="/boot/initramfs-linux.img"' \
        '#default_uki="/efi/EFI/Linux/arch-linux.efi"' >"$preset"
    run_step_with_detection "$dir" "$UKI_ENTRY_STEP" >/dev/null
    printf '%s|%s\n' "$(rg '^#?default_uki=' "$preset")" \
        "$(rg -F -- 'efibootmgr --create' "$dir/sudo.log" 2>/dev/null)"
    rm -rf "$dir"
}

test_uki_preset_and_firmware_entry() {
    # mkinitcpio builds the UKI on the ESP bootctl reports, and the firmware
    # gets one "Arch Linux" entry for it (first in the boot order, which
    # efibootmgr --create does); a second run creates no duplicate.
    local uki='default_uki="/boot/efi/EFI/Linux/arch-linux.efi"'
    assert_eq "no Arch entry yet: preset builds the UKI, firmware entry created" \
        "$uki|efibootmgr --create --disk /dev/nvme0n1 --part 1 --label Arch Linux --loader \\EFI\\Linux\\arch-linux.efi" \
        "$(uki_entry_result no)"
    assert_eq "Arch entry already there: no second entry" "$uki|" "$(uki_entry_result yes)"
}

test_grub_gone() {
    # Story 22: the firmware boots the UKI, so bootstrap installs no
    # bootloader, writes no GRUB config and has no GRUB flags; efibootmgr
    # stays, it creates the firmware entry.
    assert_eq "bootstrap installs no grub" no "$(installs grub)"
    assert_eq "bootstrap installs no os-prober" no "$(installs os-prober)"
    assert_eq "bootstrap installs efibootmgr" yes "$(installs efibootmgr)"
    assert_eq "bootstrap runs no grub-mkconfig or grub-install" no "$(runs 'grub-(mkconfig|install)')"
    assert_eq "bootstrap writes no /etc/default/grub" no "$(runs 'GRUB_DEFAULTS|/etc/default/grub')"
    assert_eq "bootstrap has no GRUB flags" no "$(runs '(--no-grub|--grub-res|SKIP_GRUB)')"
}

test_docs_describe_the_uki_boot() {
    # Story 22: the firmware boots the UKI and bootstrap has no GRUB. The
    # docs a reinstall follows (CLAUDE.md, the repo README, post-install.md)
    # must not tell the reader to install or configure GRUB.
    local stale
    stale=$(rg -n -i 'grub-install|grub-mkconfig|no-grub|grub-res|GRUB_DEFAULT|Star Wars|os-prober' \
        "$ROOT/CLAUDE.md" "$ROOT/README.md" "$ROOT/backup/references/post-install.md")
    assert_eq "reinstall docs give no GRUB steps" "" "$stale"
    assert_eq "CLAUDE.md describes the UKI firmware entry" yes \
        "$(rg -q 'arch-linux\.efi' "$ROOT/CLAUDE.md" && rg -q 'efibootmgr' "$ROOT/CLAUDE.md" && echo yes || echo no)"
}

test_uki_resume_uuid_without_root() {
    # bootstrap runs as the user, and blkid prints no UUID without root: a
    # plain blkid wrote "resume=UUID=" with nothing after it on this machine.
    # The fake blkid answers only when it runs through sudo.
    local dir out
    dir=$(mktemp -d)
    luks_sandbox "$dir" no
    cat >"$dir/bin/lsblk" <<'LSBLK'
#!/usr/bin/env bash
case " $* " in
    *PARTUUID*) echo pppp-part ;;
    *) printf 'part\ndisk\n' ;;
esac
LSBLK
    printf '#!/usr/bin/env bash\necho "/dev/zram0 partition"\necho "/dev/nvme0n1p6 partition"\n' >"$dir/bin/swapon"
    printf '#!/usr/bin/env bash\ntail -1 "%s/sudo.log" 2>/dev/null | rg -q "^blkid " && echo 5555-swap\nexit 0\n' "$dir" >"$dir/bin/blkid"
    chmod +x "$dir"/bin/*
    run_step_with_detection "$dir" "$UKI_CMDLINE_STEP" >/dev/null
    out=$(rg -o 'resume=\S*' "$dir/root/etc/kernel/cmdline" 2>/dev/null)
    rm -rf "$dir"
    assert_eq "resume names the swap UUID read as root" "resume=UUID=5555-swap" "${out:-missing}"
}

test_uki_lands_on_the_reported_esp() {
    # The ESP is whatever bootctl reports (a reinstall may mount it at /efi
    # or /boot), never a fixed /boot/efi.
    local dir preset
    dir=$(mktemp -d)
    luks_sandbox "$dir" no
    printf '#!/usr/bin/env bash\necho /efi\n' >"$dir/bin/bootctl"
    printf '#!/usr/bin/env bash\n[[ "${@: -1}" == /efi ]] && echo /dev/nvme0n1p1 || echo /dev/nvme0n1p5\n' >"$dir/bin/findmnt"
    cat >"$dir/bin/lsblk" <<'LSBLK'
#!/usr/bin/env bash
case " $* " in
    *PKNAME*) echo nvme0n1 ;;
    *PARTN*) echo 1 ;;
    *) printf 'part\ndisk\n' ;;
esac
LSBLK
    printf '#!/usr/bin/env bash\n[[ $# -gt 0 ]] && exit 0\necho "BootOrder: 0004"\n' >"$dir/bin/efibootmgr"
    chmod +x "$dir"/bin/*
    preset="$dir/root/etc/mkinitcpio.d/linux.preset"
    mkdir -p "${preset%/*}"
    printf '%s\n' "PRESETS=('default')" '#default_uki="/efi/EFI/Linux/arch-linux.efi"' >"$preset"
    run_step_with_detection "$dir" "$UKI_ENTRY_STEP" >/dev/null
    assert_eq "UKI built on the ESP bootctl reports" 'default_uki="/efi/EFI/Linux/arch-linux.efi"' \
        "$(rg '^#?default_uki=' "$preset")"
    rm -rf "$dir"
}

test_uki_rebuilt_after_its_cmdline_and_preset() {
    # The firmware entry points at the UKI, so the image must be rebuilt
    # after the cmdline and preset steps wrote what goes into it.
    local cmdline_line preset_line build_line
    cmdline_line=$(rg -n -F 'step "Boot: kernel cmdline for the UKI"' "$BOOTSTRAP" | cut -d: -f1)
    preset_line=$(rg -n -F 'step "Boot: UKI from the firmware"' "$BOOTSTRAP" | cut -d: -f1)
    build_line=$(rg -n '^sudo mkinitcpio -P$' "$BOOTSTRAP" | tail -1 | cut -d: -f1)
    assert_eq "mkinitcpio -P runs after both UKI steps" yes \
        "$([[ -n $build_line && $build_line -gt ${cmdline_line:-0} && $build_line -gt ${preset_line:-0} ]] && echo yes || echo "no (cmdline $cmdline_line, preset $preset_line, build ${build_line:-none})")"
}

test_ai_dotfiles_submodule_before_deploy() {
    # The stowed .gitconfig sets core.hooksPath inside ia/ai-dotfiles, so a
    # fresh clone must have that submodule checked out before deploy.sh runs.
    local init_line deploy_line
    init_line=$(rg -n '^\s*git -C "\$REPO_ROOT" submodule update --init -- ia/ai-dotfiles$' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    deploy_line=$(rg -n -F '"$SCRIPT_DIR/deploy.sh"' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    assert_eq "bootstrap inits ia/ai-dotfiles before deploy.sh" yes \
        "$([[ -n $init_line && -n $deploy_line && $init_line -lt $deploy_line ]] && echo yes || echo "no (init ${init_line:-none}, deploy ${deploy_line:-none})")"
}

test_npu_driver_from_extra() {
    # npu-assistant story 03: the NPU runs on extra's driver and compiler; the
    # AUR repackage trails upstream and its old versions never ran this NPU.
    assert_eq "bootstrap installs intel-npu-driver from extra" yes "$(installs intel-npu-driver)"
    assert_eq "bootstrap installs intel-npu-compiler from extra" yes "$(installs intel-npu-compiler)"
    assert_eq "bootstrap does not install intel-npu-driver-bin" no "$(installs intel-npu-driver-bin)"
    assert_eq "bootstrap installs the NPU driver with pacman, not yay" no \
        "$(runs 'yay -S .*intel-npu-driver')"
}

test_npu_assistant_comes_back() {
    # npu-assistant story 03: a reinstall brings the assistant back with no
    # manual step, and a failed model download never aborts the bootstrap.
    local a='"\$REPO_ROOT/ia/npu-assistant"'
    assert_eq "bootstrap checks out the npu-assistant submodule" yes \
        "$(runs "submodule update --init -- ia/npu-assistant$")"
    assert_eq "bootstrap builds the assistant's environment from its lock, without dev tools" yes \
        "$(runs "uv sync --project $a --frozen --no-dev")"
    assert_eq "bootstrap links ~/.local/bin/npu-assistant to that environment" yes \
        "$(runs "ln -sfn $a/.venv/bin/npu-assistant \"\\\$HOME/.local/bin/npu-assistant\"")"
    assert_eq "a failed provisioning does not abort the bootstrap" yes \
        "$(runs 'npu-assistant provision \|\|')"
    assert_eq "bootstrap links the user unit" yes \
        "$(runs "ln -sfn $a/systemd/npu-assistant.service \"\\\$HOME/.config/systemd/user/npu-assistant.service\"")"
    assert_eq "bootstrap enables the unit" yes "$(runs '^systemctl --user enable npu-assistant\.service$')"
    assert_eq "bootstrap never starts or restarts the assistant" no \
        "$(runs 'systemctl --user (start|restart|enable --now) npu-assistant')"
    assert_eq "bootstrap never touches the assistant's settings or history" no \
        "$(runs 'npu-assistant/(settings\.toml|history\.db)')"
    local uv_line sync_line driver_line provision_line
    uv_line=$(rg -n 'yay -S --needed --noconfirm uv$' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    driver_line=$(rg -n 'intel-npu-driver intel-npu-compiler' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    sync_line=$(rg -n -F 'uv sync --project' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    provision_line=$(rg -n -F 'npu-assistant provision ||' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    assert_eq "the assistant is set up after uv and the NPU driver are installed" yes \
        "$([[ -n $sync_line && $sync_line -gt ${uv_line:-999999} && $sync_line -gt ${driver_line:-999999} && ${provision_line:-0} -gt $sync_line ]] && echo yes || echo "no (uv ${uv_line:-none}, driver ${driver_line:-none}, sync ${sync_line:-none}, provision ${provision_line:-none})")"
}

test_npu_assistant_rerun_keeps_the_checkout() {
    # A rerun must not move an existing ia/npu-assistant checkout (on the
    # owner's machine it is the development repo, ahead of the pinned commit).
    local update_line guard
    update_line=$(rg -n 'submodule update --init -- ia/npu-assistant$' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    guard=$(sed -n "$((${update_line:-1} - 1))p" "$BOOTSTRAP")
    assert_eq "the npu-assistant checkout is only initialized when missing" \
        '[[ -f "$REPO_ROOT/ia/npu-assistant/pyproject.toml" ]] ||' "$guard"
}

test_ollama_serves_with_the_bench_settings() {
    # npu-assistant story 30: the system Ollama runs qwen3.6 as the bench
    # measured it. The Ollama step copies every drop-in of the repo folder.
    local conf="$ROOT/system/systemd/ollama.service.d/bench.conf"
    assert_eq "the bench drop-in sets context, one slot, flash attention and a q8_0 KV cache" \
        $'[Service]\nEnvironment="OLLAMA_CONTEXT_LENGTH=32768"\nEnvironment="OLLAMA_NUM_PARALLEL=1"\nEnvironment="OLLAMA_FLASH_ATTENTION=1"\nEnvironment="OLLAMA_KV_CACHE_TYPE=q8_0"' \
        "$(rg -v '^#' "$conf" 2>/dev/null)"
    assert_eq "the Ollama step installs the repo's drop-ins" yes \
        "$(runs 'cp "\$REPO_ROOT"/system/systemd/ollama.service.d/\*\.conf /etc/systemd/system/ollama.service.d$')"
}

test_qwen_comes_back_on_the_system_ollama() {
    # npu-assistant story 30: a reinstall imports qwen3.6 into the system
    # Ollama, and a failed import never aborts the bootstrap.
    assert_eq "the Ollama step starts the server, which ollama create needs" yes \
        "$(runs '^sudo systemctl enable --now ollama$')"
    assert_eq "a failed qwen3.6 provisioning does not abort the bootstrap" yes \
        "$(runs 'npu-assistant provision-qwen \|\| echo')"
    local ollama_line link_line qwen_line
    ollama_line=$(rg -n 'systemctl enable --now ollama$' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    link_line=$(rg -n -F '.venv/bin/npu-assistant "$HOME/.local/bin/npu-assistant"' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    qwen_line=$(rg -n -F 'npu-assistant provision-qwen ||' "$BOOTSTRAP" | head -1 | cut -d: -f1)
    assert_eq "qwen3.6 is provisioned after Ollama runs and the command is linked" yes \
        "$([[ -n $qwen_line && $qwen_line -gt ${ollama_line:-999999} && $qwen_line -gt ${link_line:-999999} ]] && echo yes || echo "no (ollama ${ollama_line:-none}, link ${link_line:-none}, qwen ${qwen_line:-none})")"
}

tests=("$@")
if [[ ${#tests[@]} -eq 0 ]]; then
    mapfile -t tests < <(declare -F | awk '$3 ~ /^test_/ {print $3}')
fi
for t in "${tests[@]}"; do
    "$t"
done
[[ $failures -eq 0 ]] && echo "all passed" || { echo "$failures failed"; exit 1; }
