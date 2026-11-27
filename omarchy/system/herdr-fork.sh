#!/usr/bin/env bash
# Build and install herdr from your fork, replacing the distro-packaged build.
#
#   bash herdr-fork.sh --help       # full usage; usage() below is the source of truth
#
# The comments in this file explain WHY things are the way they are; --help
# explains HOW to drive it. Keep user-facing wording in usage(), not up here.
#
# Runs on Linux (Arch/Omarchy) and macOS. Everything platform-specific is behind
# the shim block below -- adding a third platform means filling in one more case
# arm, not touching the logic.
#
# Environment overrides, all optional:
#   HERDR_REPO         fork to build from
#   HERDR_BRANCH       branch to track
#   HERDR_INSTALL_DIR  where the binary lands (Linux: ~/.local/bin; macOS: PATH)
#   HERDR_MACOS_SDK    macOS SDK to build against (default: see resolve_zig)
#
# BUILD ARTIFACTS ARE DELETED AFTER A SUCCESSFUL INSTALL. They are enormous --
# 765 MB of the 819 MB tree, mostly vendor/libghostty-vt/.zig-cache at 413 MB --
# and worthless once the binary is installed. The source and .git stay
# (~54 MB) so the next run is still just a fetch. Cost: the next rebuild is a
# full one (~2.5 min) rather than incremental. Use --keep-build if you are
# iterating and want that back.
#
# Idempotent. First run clones and builds; later runs fetch, and only rebuild
# when the branch actually moved. Safe to run whenever you want to be current.
#
# READ-ONLY AGAINST THE REMOTE. It only ever fetches. There is no `git push`, no
# commit, no tag, no remote write of any kind -- do your development on GitHub or
# elsewhere and this just consumes whatever is on the branch.
#
# Linux updates the same per-user path used by Herdr's download installer.
# Put ~/.local/bin before system directories in PATH; verification reports a
# different command resolution. On macOS, pick_install_dir measures PATH.
# Existing standalone copies elsewhere are not removed automatically.

set -euo pipefail

REPO=${HERDR_REPO:-https://github.com/TechieDheeraj/herdr}
BRANCH=${HERDR_BRANCH:-feat_health_check}
SRC="$HOME/.local/src/herdr-fork"
BIN="$SRC/target/release/herdr"
# Deliberately OUTSIDE target/: the cleanup below deletes target/, and a stamp
# living in there would vanish with it, making every run look like a rebuild.
# The stamp records commit, destination, and binary SHA-256 on separate lines.
# Legacy commit-only stamps require one verified reinstall at the chosen path.
STAMP="$SRC/.installed-from"
# Everything cargo and zig generate. build.rs drives the zig build, which is why
# the zig cache lives under vendor/ rather than target/.
ARTIFACTS=("$SRC/target" "$SRC/vendor/libghostty-vt/.zig-cache" "$SRC/vendor/libghostty-vt/zig-out")

MODE=install
FORCE=0
KEEP=0
ALLOW_RUNNING=0
HANDOFF=0
HELP=0
HANDOFF_SESSION=""
ALL_SESSIONS=0

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info() { printf '    %-22s %s\n' "$1" "${2-}"; }
die()  { printf '\033[1;31mxx  %s\033[0m\n' "$*" >&2; exit 1; }

# Called after the platform shim has resolved DEST, so the paths shown are the
# ones this machine will actually use rather than a generic guess.
usage() {
  cat <<EOF
herdr-fork.sh -- build and install herdr from your fork, replacing the
distro-packaged build. Runs on Linux (Arch/Omarchy) and macOS.

USAGE
  bash herdr-fork.sh [command] [flags]

  Flags can be combined. Unknown arguments and conflicting session selectors
  are errors before any fetch, build, install or handoff.

COMMANDS
  (none)             update, build if the branch moved, install, verify, clean up
  status             report only -- no clone, no build, no root, no writes
  build              update + build, then stop before installing (keeps artifacts)
  --help, -h         this text

FLAGS
  --force            rebuild and reinstall even when nothing changed
  --keep-build       install but KEEP build artifacts, for fast iteration
  --allow-running    install while herdr sessions are live. They keep running
                     the OLD binary until you restart them yourself
  --handoff          install, then attempt live handoff to the installed fork.
                     Implies --allow-running; also runs when already up to date.
                     Without a selector, uses the inherited session/socket, or
                     default when none is set (same as before)
  --session NAME     with --handoff, target only this local session (default is
                     also a valid name). Overrides inherited socket settings
  --all-sessions     with --handoff, target every discovered running LOCAL session.
                     Skips stopped sessions; ignores inherited socket settings.
                     Requires python3 to parse the session list safely

EXAMPLES
  bash herdr-fork.sh --handoff --session coding_agents
  bash herdr-fork.sh --handoff --all-sessions
  bash herdr-fork.sh --handoff --all-sessions --keep-build

ENVIRONMENT
  HERDR_REPO         fork to build from
                       now: $REPO
  HERDR_BRANCH       branch to track
                       now: $BRANCH
  HERDR_INSTALL_DIR  where the binary lands. Linux defaults to ~/.local/bin.
                     On macOS, PATH order selects ~/.local/bin, /usr/local/bin
                     or the Homebrew prefix. An explicit override wins.
                       now: $DEST
  HERDR_MACOS_SDK    macOS SDK to build against. Default probes for one the
                     pinned zig can actually link (macOS only)

PATHS
  source             $SRC
  install target     $DEST

NOTES
  Build artifacts are deleted after a successful install -- they are far larger
  than the source and worthless once the binary is in place. Use --keep-build
  while iterating. The source and .git stay, so the next run is just a fetch.

  Handoff is SERVER-only. Clients and \`--remote\` wrappers keep executing their
  original binary and go on drawing the old UI until restarted; the script lists
  any it finds so a stale layout is not mistaken for a failed install.

  These selectors never hand off remote machines. Run this script on each host
  separately. Handoff is experimental: failures are reported per session, never
  followed by an automatic stop/restart, and make the script exit nonzero. Other
  sessions in --all-sessions are still attempted. The installed binary remains.

  Never run \`herdr update\` on a machine tracking this fork. It downloads the
  official release and overwrites the fork build.

  This script only ever FETCHES from the remote -- no push, commit or tag.
EOF
}

usage_error() {
  printf 'xx  %s\nRun herdr-fork.sh --help for usage.\n' "$*" >&2
  exit 2
}

parse_args() {
  local command_seen=0 session_seen=0 LC_ALL=C
  while (( $# )); do
    case $1 in
      install|status|build)
        (( ! command_seen )) || usage_error "only one command is allowed"
        MODE=$1; command_seen=1 ;;
      --help|-h) HELP=1 ;;
      --force) FORCE=1 ;;
      --keep-build) KEEP=1 ;;
      --allow-running) ALLOW_RUNNING=1 ;;
      --handoff) HANDOFF=1; ALLOW_RUNNING=1 ;;
      --all-sessions) ALL_SESSIONS=1 ;;
      --session|--session=*)
        (( ! session_seen )) || usage_error "--session may only be provided once"
        if [[ $1 == --session ]]; then
          (( $# >= 2 )) || usage_error "--session requires a name"
          [[ $2 != --* ]] || usage_error "--session requires a name before the next flag"
          shift
          HANDOFF_SESSION=$1
        else
          HANDOFF_SESSION=${1#--session=}
        fi
        session_seen=1
        [[ $HANDOFF_SESSION =~ ^[a-zA-Z0-9_.-]+$ &&
           ${#HANDOFF_SESSION} -le 64 && $HANDOFF_SESSION != . &&
           $HANDOFF_SESSION != .. ]] || usage_error "invalid session name: $HANDOFF_SESSION"
        ;;
      *) usage_error "unknown argument: $1" ;;
    esac
    shift
  done
  (( ! ALL_SESSIONS || ! session_seen )) ||
    usage_error "--session and --all-sessions cannot be combined"
  (( HANDOFF || (! ALL_SESSIONS && ! session_seen) )) ||
    usage_error "--session and --all-sessions require --handoff"
  [[ $MODE == install ]] || (( ! HANDOFF )) ||
    usage_error "--handoff is only available with the install flow"
}

# --- install location -------------------------------------------------------
# 1-based position of a directory in PATH, or 9999 if it is not on PATH at all.
path_rank() {
  local target=$1 i=0 dir
  while IFS= read -r dir; do
    i=$((i + 1))
    [[ $dir == "$target" ]] && { echo "$i"; return; }
  done <<< "${PATH//:/$'\n'}"
  echo 9999
}

# Given candidate dirs, return whichever PATH actually prefers. The whole point
# of this script is that the fork shadows every other herdr, and on macOS no
# fixed directory guarantees that: Homebrew on Apple Silicon puts
# /opt/homebrew/bin ahead of /usr/local/bin, and a ~/.local/bin ahead of both is
# common. Guessing wrong installs a binary that something else quietly shadows,
# which looks exactly like "the build did not pick up my commit". Measuring is
# cheap and cannot be wrong. Falls back to the first candidate when none of them
# are on PATH (the verify step warns in that case).
pick_install_dir() {
  local best=$1 best_rank c r
  best_rank=$(path_rank "$1")
  shift
  for c in "$@"; do
    r=$(path_rank "$c")
    (( r < best_rank )) && { best=$c; best_rank=$r; }
  done
  printf '%s\n' "$best"
}

# --- platform shim ----------------------------------------------------------
# The only place either OS is named. What differs: how you hash a file, how you
# query and remove the packaged herdr, where the binary goes, and what to tell
# someone missing a toolchain. Everything below this block is OS-agnostic.
OS=$(uname -s)
case $OS in
  Darwin)
    # BSD ships shasum; sha256sum is GNU coreutils and is not present.
    sha256_of()     { shasum -a 256 "$1"; }
    # No /proc on macOS; lsof's "txt" row is the running executable image.
    file_inode()     { stat -f %i "$1" 2>/dev/null; }
    proc_exe_inode() { lsof -p "$1" 2>/dev/null | awk '$4=="txt" && $NF ~ /herdr$/ {print $(NF-1); exit}'; }
    pkg_installed() { command -v brew >/dev/null 2>&1 && brew list --formula herdr >/dev/null 2>&1; }
    pkg_remove()    { brew uninstall herdr; }
    pkg_label()     { echo "brew herdr"; }
    pkg_status()    { brew list --versions herdr 2>/dev/null || echo 'absent (correct)'; }
    mise_hint="brew install mise"
    # Three places a herdr can plausibly live on a Mac; PATH order decides which
    # one we use. Listed with the most conservative first, which is also the
    # fallback if none of them are on PATH.
    DARWIN_CANDIDATES=(/usr/local/bin "$HOME/.local/bin")
    command -v brew >/dev/null 2>&1 && DARWIN_CANDIDATES+=("$(brew --prefix)/bin")
    INSTALL_DIR=$(pick_install_dir "${DARWIN_CANDIDATES[@]}")
    ;;
  Linux)
    sha256_of()     { sha256sum "$1"; }
    # -L: /proc/PID/exe is a symlink to the image, which still resolves after
    # the on-disk file has been replaced.
    file_inode()     { stat -c %i "$1" 2>/dev/null; }
    proc_exe_inode() { stat -Lc %i "/proc/$1/exe" 2>/dev/null; }
    # Guarded on pacman existing so this degrades to a no-op on a non-Arch Linux
    # instead of erroring out of a `set -e` script.
    pkg_installed() { command -v pacman >/dev/null 2>&1 && pacman -Qq herdr >/dev/null 2>&1; }
    pkg_remove()    { sudo pacman -R --noconfirm herdr; }
    pkg_label()     { echo "pacman herdr"; }
    pkg_status()    { pacman -Q herdr 2>/dev/null || echo 'removed (correct)'; }
    mise_hint="curl https://mise.run | sh"
    # Match Herdr's per-user installer so fork updates replace that copy.
    INSTALL_DIR="$HOME/.local/bin"
    ;;
  *) die "unsupported platform: $OS (expected Linux or Darwin)" ;;
esac
DEST="${HERDR_INSTALL_DIR:-$INSTALL_DIR}/herdr"

# A fresh ~/.local/bin may not exist yet. Check the nearest existing parent
# so creating a user-owned destination does not unnecessarily require sudo.
INSTALL_PARENT=${DEST%/*}
while [[ ! -e $INSTALL_PARENT && ! -L $INSTALL_PARENT ]]; do
  INSTALL_PARENT=$(dirname "$INSTALL_PARENT")
done
SUDO=sudo
[[ -w $INSTALL_PARENT || ${EUID:-$(id -u)} -eq 0 ]] && SUDO=

# Deferred to here so --help can print the paths this machine resolved.
parse_args "$@"
(( HELP )) && { usage; exit 0; }

# Check this before installing, not after replacing the binary.
if (( ALL_SESSIONS )); then
  command -v python3 >/dev/null 2>&1 || die "--all-sessions requires python3"
fi

# --- toolchains -------------------------------------------------------------
# Read from the tree rather than hardcoded, so a rebase that bumps either one
# does not silently build with the wrong compiler. The vendored libghostty-vt is
# Zig, compiled by build.rs shelling out to `zig`; without it the cargo build
# panics inside build.rs instead of saying what it wanted. Distro zig is usually
# too new for that vendored code, hence mise for both.
read_toolchains() {
  RUST=$(sed -nE 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
         "$SRC/rust-toolchain.toml" 2>/dev/null | head -1)
  # Named ZIG_VERSION, not ZIG: build.rs reads a ZIG env var meaning the zig
  # EXECUTABLE. Two different things, and colliding on the name is a trap.
  ZIG_VERSION=$(sed -nE 's/.*minimum_zig_version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
        "$SRC/vendor/libghostty-vt/build.zig.zon" 2>/dev/null | head -1)
  [[ -n ${RUST:-} ]] || die "could not read rust channel from rust-toolchain.toml"
  [[ -n ${ZIG_VERSION:-} ]] || die "could not read minimum_zig_version from build.zig.zon"
}

# --- zig vs the macOS SDK ---------------------------------------------------
# Zig 0.15.x cannot link against the macOS 26 (Tahoe) SDK on Apple Silicon. The
# first document in that SDK's libSystem.B.tbd carries
#   targets: [x86_64-macos, x86_64-maccatalyst, arm64e-macos, arm64e-maccatalyst]
# with no plain arm64-macos slice, so an arm64 link resolves nothing and reports
# EVERY libc symbol as undefined (_malloc, _abort, _fork, ...). It surfaces as
# build.rs panicking with "zig build for vendored libghostty-vt failed".
#
# Bumping zig is NOT the fix, despite the field being called
# minimum_zig_version: build.zig calls requireZig() which rejects anything
# newer ("Your Zig version v0.16.0 does not meet the required build version of
# v0.15.2"), and 0.16 changed Dir.readFileAlloc's signature so the vendored
# build.zig no longer compiles there either. It is an exact pin in practice.
#
# The fix is to keep the pinned zig and hand it an older SDK that still ships
# the arm64-macos slice -- CLT installs several side by side. Getting zig to USE
# one is the fiddly part; three plausible levers do not work:
#
#   SDKROOT      ignored. zig asks `xcrun --sdk macosx --show-sdk-path`, and
#                that form of xcrun does not honour SDKROOT.
#   --sysroot    applies to the build's own compilations, NOT to the build
#                runner zig links first, which is exactly what fails here. And
#                build.rs execs zig with a fixed argv anyway (build.rs:63).
#   ZIG_LIBC     changes include/crt paths, not the -syslibroot used for linking.
#
# What does work is intercepting the question rather than the answer: put an
# `xcrun` earlier in PATH that reports the older SDK. zig then resolves that SDK
# for everything it links, build runner included.
#
# NOTE this prefix is in effect for the whole cargo build, so the Rust link
# steps see the older SDK too. That is the intended blast radius -- a binary
# built against the 15.x SDK runs fine on 26 -- but it is why the shim is scoped
# to the one build command and not exported globally.
#
# All Darwin-only and self-disarming: when a future zig or SDK links cleanly,
# the first probe passes and nothing below it runs.
SHIM_DIR="$(dirname "$SRC")/.herdr-sdk-shim"
SHIM_PATH=""   # PATH prefix ("dir:") while a shim is in use, else empty

# Lives outside $SRC deliberately: inside, it would show up as an untracked file
# and trip the dirty-tree guard, and purge_artifacts would delete it.
make_xcrun_shim() {
  mkdir -p "$SHIM_DIR"
  {
    echo '#!/usr/bin/env bash'
    echo '# Generated by herdr-fork.sh -- see "zig vs the macOS SDK" there.'
    printf 'SDK=%q\n' "$1"
    echo 'for a in "$@"; do'
    echo '  case $a in'
    echo '    --show-sdk-path)    printf "%s\n" "$SDK"; exit 0 ;;'
    echo '    --show-sdk-version) basename "$SDK" | sed -E "s/^MacOSX(.*)\.sdk$/\1/"; exit 0 ;;'
    echo '  esac'
    echo 'done'
    echo 'exec /usr/bin/xcrun "$@"'
  } > "$SHIM_DIR/xcrun"
  chmod +x "$SHIM_DIR/xcrun"
  SHIM_PATH="$SHIM_DIR:"
}

# Can this zig link a trivial libc program? $2 optionally forces an SDK. The
# probe deliberately mirrors how the real build invokes zig -- an earlier
# version of this used --sysroot, passed, and the actual build still failed.
zig_links_libc() {
  local v=$1 sdk=${2-} tmp rc=0 prefix=""
  tmp=$(mktemp -d) || return 1
  printf 'const std = @import("std");\npub fn main() void { std.debug.print("", .{}); }\n' \
    > "$tmp/probe.zig"
  if [[ -n $sdk ]]; then make_xcrun_shim "$sdk"; prefix="$SHIM_DIR:"; fi
  ( cd "$tmp" && PATH="$prefix$PATH" mise x "zig@$v" -- \
      zig build-exe probe.zig -lc -femit-bin=probe ) >/dev/null 2>&1 || rc=1
  rm -rf "$tmp"
  return $rc
}

# Newest installed SDK the pinned zig can actually link against. Name-sorted
# descending so we give up as little SDK as possible; the probe, not the name,
# decides correctness.
find_working_sdk() {
  local d
  for d in $(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk \
                   "$(xcode-select -p 2>/dev/null)"/Platforms/MacOSX.platform/Developer/SDKs/MacOSX*.sdk \
                   2>/dev/null | sort -r); do
    [[ -e $d/usr/lib/libSystem.B.tbd ]] || continue
    if zig_links_libc "$ZIG_VERSION" "$d"; then printf '%s\n' "$d"; return 0; fi
  done
  return 1
}

resolve_zig() {
  SHIM_PATH=""
  [[ $OS == Darwin ]] || return 0   # Linux links against glibc; none of this applies

  if [[ -n ${HERDR_MACOS_SDK:-} ]]; then
    make_xcrun_shim "$HERDR_MACOS_SDK"
    info "macos sdk" "$HERDR_MACOS_SDK (override)"
    return 0
  fi
  if zig_links_libc "$ZIG_VERSION"; then
    info "zig probe" "links libc against the default SDK"
    return 0
  fi
  info "zig probe" "cannot link libc against $(/usr/bin/xcrun --show-sdk-path 2>/dev/null || echo 'the default SDK')"

  local sdk
  sdk=$(find_working_sdk) ||
    die "zig $ZIG_VERSION cannot link against any installed macOS SDK.
    Install an older one (Xcode CLT 15.x ships MacOSX15.sdk) or set
    HERDR_MACOS_SDK to a usable SDK."
  make_xcrun_shim "$sdk"
  info "macos sdk" "$sdk  (default SDK lacks an arm64-macos slice)"
}

# Checked before the build rather than during it: cargo's failure mode for a
# missing linker on macOS is a wall of ld errors that never mentions Xcode.
check_prereqs() {
  command -v git  >/dev/null 2>&1 || die "git not found"
  command -v mise >/dev/null 2>&1 || die "mise not found -- install it with: $mise_hint"
  if [[ $OS == Darwin ]] && ! xcode-select -p >/dev/null 2>&1; then
    die "Xcode command line tools not installed -- run: xcode-select --install"
  fi
}

# --- source -----------------------------------------------------------------
ensure_src() {
  # Do this FIRST: our stamp lives in the work tree, so without the exclude it
  # shows up as an untracked file and trips the dirty-tree guard further down.
  # .git/info/exclude is local-only -- never committed, never reaches the fork.
  local excl="$SRC/.git/info/exclude"
  if [[ -f $excl ]] && ! grep -qx '/.installed-from' "$excl" 2>/dev/null; then
    printf '/.installed-from\n' >> "$excl"
  fi

  if [[ -d $SRC/.git ]]; then
    # depth 50 rather than 1: enough history to show what actually changed, and
    # to cope when the branch history has been rewritten upstream (a rebase).
    # A shallow clone tracks only its original branch. Name the destination
    # explicitly so switching HERDR_BRANCH also updates its remote-tracking ref.
    local old new tracking_ref="refs/remotes/origin/$BRANCH"
    git -C "$SRC" fetch --quiet --depth 50 origin "+refs/heads/$BRANCH:$tracking_ref" ||
      die "could not fetch branch '$BRANCH' from origin in $SRC"
    old=$(git -C "$SRC" rev-parse HEAD)
    new=$(git -C "$SRC" rev-parse --verify "$tracking_ref^{commit}")
    if [[ $old == "$new" ]]; then
      info "branch" "unchanged ($(git -C "$SRC" log --oneline -1))"
    elif git -C "$SRC" merge-base --is-ancestor "$old" "$new" 2>/dev/null; then
      echo "    new commits:"
      git -C "$SRC" log --oneline "$old..$new" | sed 's/^/      /'
    else
      # History was rewritten upstream (you rebased the branch). The old tip is
      # no longer an ancestor, so "$old..$new" would list nothing useful. Show
      # the new top of the branch instead.
      info "branch" "history rewritten upstream (rebase)"
      git -C "$SRC" log --oneline -5 "$new" | sed 's/^/      /'
    fi
    # This is a BUILD tree, not a working copy: checkout -B resets the local
    # branch to whatever origin has. Refuse if you have edits here, so a stray
    # experiment is never silently discarded.
    if [[ -n $(git -C "$SRC" status --porcelain 2>/dev/null) ]]; then
      git -C "$SRC" status --short | sed 's/^/      /'
      die "local changes in $SRC -- commit, stash or discard them first"
    fi
    git -C "$SRC" checkout --quiet -B "$BRANCH" "$new"
  else
    mkdir -p "$(dirname "$SRC")"
    git clone --depth 50 --branch "$BRANCH" "$REPO" "$SRC" --quiet
    info "cloned" "$(git -C "$SRC" log --oneline -1)"
  fi
  HEAD_SHA=$(git -C "$SRC" rev-parse HEAD)
}

# Source commit alone cannot identify the binary at a different install path,
# or detect a copy overwritten by another installer. Never skip that migration.
installation_is_current() {
  local commit destination digest actual
  [[ -f $STAMP && -f $DEST && -x $DEST && ! -L $DEST ]] || return 1
  {
    IFS= read -r commit &&
    IFS= read -r destination &&
    IFS= read -r digest
  } < "$STAMP" || return 1
  [[ $commit == "$HEAD_SHA" && $destination == "$DEST" && -n $digest ]] || return 1
  actual=$(sha256_of "$DEST") || return 1
  [[ ${actual%% *} == "$digest" ]]
}

stamp_installation() {
  local digest
  digest=$(sha256_of "$DEST") || return 1
  printf '%s\n' "$HEAD_SHA" "$DEST" "${digest%% *}" > "$STAMP"
}

# Stage beside DEST and rename over it. This keeps running executable images
# intact and replaces an old symlink itself instead of updating its target.
install_binary() {
  local staged
  [[ ! -d $DEST ]] || die "install target is a directory: $DEST"
  $SUDO mkdir -p "${DEST%/*}"
  staged=$($SUDO mktemp "${DEST%/*}/.herdr-install.XXXXXX") || return 1
  if $SUDO install -m 755 "$BIN" "$staged" && $SUDO mv -f "$staged" "$DEST"; then
    return 0
  fi
  $SUDO rm -f "$staged"
  return 1
}

installed_sha() { [[ -x $DEST ]] && sha256_of "$DEST" | cut -c1-16 || echo "-"; }
built_sha()     { [[ -x $BIN  ]] && sha256_of "$BIN"  | cut -c1-16 || echo "-"; }

# Purge everything cargo and zig generate. Called only after a verified install,
# and also on the "already current" path so a tree left dirty by an earlier run
# (or a manual build) still gets cleaned. Needs no root -- all under $HOME.
purge_artifacts() {
  local a before found=0
  for a in "${ARTIFACTS[@]}"; do [[ -e $a ]] && found=1; done
  (( found )) || { info "artifacts" "already clean"; return 0; }
  before=$(du -sh "$SRC" 2>/dev/null | cut -f1)
  for a in "${ARTIFACTS[@]}"; do
    [[ -e $a ]] || continue
    info "removing" "${a#$SRC/}  ($(du -sh "$a" 2>/dev/null | cut -f1))"
    rm -rf "$a"
  done
  info "tree size" "$before -> $(du -sh "$SRC" 2>/dev/null | cut -f1)  (source + .git kept)"
}

# BSD pgrep has no -a, so build the listing out of ps, which takes the same
# -o pid=,command= on both platforms.
running_herdr() {
  pgrep -x herdr 2>/dev/null | while read -r p; do ps -p "$p" -o pid=,command=; done
}

# Install the startup hook on this host before handing off. Running Bash
# processes keep their environment; new/restored shells load the hook.
install_bash_history() {
  if [[ -f $SRC/scripts/install-bash-history.py ]]; then
    step "Installing Bash history integration"
    python3 "$SRC/scripts/install-bash-history.py"
  fi
}

# Existing Claude conversations are recovered by the receiving server. Install
# the hook as well so later starts and conversation switches report their IDs.
install_claude_integration() {
  local claude_dir=${CLAUDE_CONFIG_DIR:-"$HOME/.claude"}
  case $claude_dir in
    '~') claude_dir=$HOME ;;
    '~/'*) claude_dir="$HOME/${claude_dir#\~/}" ;;
  esac
  [[ -d $claude_dir ]] || return 0
  step "Installing Claude session integration"
  if ! "$DEST" integration install claude; then
    info "resume setup FAILED" "Claude integration could not be installed; fix the error and rerun"
    return 1
  fi
}

# --- live handoff -----------------------------------------------------------
# The server can re-exec a replacement binary in place and carry the panes
# across, which is what `herdr update --handoff` does internally -- minus the
# download, which would replace this fork with an official release and is the
# reason `herdr update` must never be run on a machine tracking the fork.
#
# `herdr server live-handoff` is not in `herdr --help`, but it is a first-class
# command (src/cli/server.rs). It deliberately skips the CLI's protocol
# compatibility guard, because a handoff is itself the recovery path for a
# protocol mismatch -- which is exactly the situation here, where the running
# server is older than the binary we just installed.
#
# HANDOFF IS SERVER-ONLY. Clients and `--remote` wrappers keep executing their
# original inode and go on drawing the OLD UI until they are restarted. That
# looks indistinguishable from a failed install, so stale_pids names them.

# PIDs whose running image is not the binary we just installed.
stale_pids() {
  local want p ino
  want=$(file_inode "$DEST") || return 0
  [[ -n $want ]] || return 0
  for p in $(pgrep -x herdr 2>/dev/null); do
    ino=$(proc_exe_inode "$p") || continue
    [[ -n $ino && $ino != "$want" ]] && printf '%s\n' "$p"
  done
  return 0
}

handoff_cli() {
  if [[ -n $HANDOFF_SESSION ]]; then
    env -u HERDR_SOCKET_PATH -u HERDR_CLIENT_SOCKET_PATH -u HERDR_SESSION \
      "$DEST" --session "$HANDOFF_SESSION" "$@"
  else
    "$DEST" "$@"
  fi
}

# JSON is a contract; the human-readable table is not. Validate the complete
# list before emitting any targets so malformed data cannot cause a partial run.
handoff_session_targets() {
  local sessions
  sessions=$(env -u HERDR_SOCKET_PATH -u HERDR_CLIENT_SOCKET_PATH -u HERDR_SESSION \
    "$DEST" session list --json) || return 1
  printf '%s\n' "$sessions" | python3 -c '
import json, re, sys
try:
    payload = json.load(sys.stdin)
    sessions = payload.get("sessions") if isinstance(payload, dict) else None
    if not isinstance(sessions, list):
        raise ValueError("expected a session array")
    targets, seen = [], set()
    for session in sessions:
        if not isinstance(session, dict):
            raise ValueError("expected a session object")
        name, running = session.get("name"), session.get("running")
        if (not isinstance(name, str) or not re.fullmatch(r"[a-zA-Z0-9_.-]{1,64}", name)
                or name in (".", "..") or name in seen or type(running) is not bool):
            raise ValueError("invalid or duplicate session entry")
        seen.add(name)
        state = "running" if running else "unreachable" if session.get("connection_error") else "stopped"
        targets.append((name, state))
    for name, state in targets:
        print(name + "\t" + state)
except (ValueError, TypeError) as error:
    print("Cannot enumerate local sessions: " + str(error), file=sys.stderr)
    sys.exit(1)
'
}

handoff_one() {
  # Bash dynamic scope lets handoff_cli use this target without changing the
  # caller's selector. An empty name preserves legacy inherited-socket behavior.
  local HANDOFF_SESSION=$1 label out status
  shift
  label=${HANDOFF_SESSION:-${HERDR_SOCKET_PATH:-${HERDR_SESSION:-default}}}
  info "handoff target" "$label"
  if ! status=$(handoff_cli status server 2>&1); then
    printf '    %s\n' "$status"
    info "handoff FAILED" "$label: could not check server status; no handoff attempted"
    return 1
  fi
  if grep -qx 'status: not running' <<< "$status"; then
    info "handoff skipped" "$label: not running"
    if [[ -z $HANDOFF_SESSION ]]; then
      info "hint" "use --handoff --session NAME or --handoff --all-sessions"
    fi
    return 0
  fi
  if ! grep -qx 'status: running' <<< "$status"; then
    printf '    %s\n' "$status"
    info "handoff FAILED" "$label: unrecognised status; no handoff attempted"
    return 1
  fi

  # Capture existing clients while their current terminal screen is available.
  # Old servers may omit alternate-screen contents from the transfer.
  local resume_pending=0
  if [[ -f $SRC/scripts/codex-session-handoff.py ]]; then
    local resume_args=(--herdr "$DEST")
    [[ -z $HANDOFF_SESSION ]] || resume_args+=(--session "$HANDOFF_SESSION")
    python3 "$SRC/scripts/codex-session-handoff.py" "${resume_args[@]}" || resume_pending=1
  fi

  if out=$(handoff_cli server live-handoff "$@" 2>&1); then
    printf '    %s\n' "$out"
    if status=$(handoff_cli status server 2>&1) &&
       grep -qx 'status: running' <<< "$status"; then
      info "server now ($label)" "$(sed -n 's/^version: //p' <<< "$status")"
      if (( resume_pending )); then
        info "resume setup PENDING" "$label: server handoff succeeded; see the Codex details above"
      fi
      return "$resume_pending"
    fi
    printf '    %s\n' "$status"
    info "handoff FAILED" "$label: replacement server could not be confirmed"
  else
    printf '    %s\n' "$out"
    info "handoff FAILED" "$label: inspect its server status/log before retrying"
  fi
  # Do not promise that panes survived an unknown failure, or automatically stop
  # anything. The binary installation succeeded independently of this handoff.
  info "installed binary" "$DEST (kept; no automatic stop/restart performed)"
  return 1
}

live_handoff() {
  local targets="" name state failed=0 attempted=0 skipped=0
  if (( ALL_SESSIONS )); then
    targets=$(handoff_session_targets) || {
      info "handoff FAILED" "could not enumerate sessions; no handoffs attempted"
      return 1
    }
  fi
  # Ask the NEW binary what protocol it speaks, so the server can verify the
  # replacement actually came up as expected instead of trusting the swap.
  local proto args=(--import-exe "$DEST")
  proto=$("$DEST" api schema --json 2>/dev/null |
          sed -nE 's/.*"protocol"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' | head -1) || proto=""
  if [[ -n $proto ]]; then
    args+=(--expected-protocol "$proto")
    info "expecting protocol" "$proto"
  else
    info "warning" "could not read protocol from the new binary -- handing off unverified"
  fi

  if (( ALL_SESSIONS )); then
    while IFS=$'\t' read -r name state; do
      [[ -n $name ]] || continue
      case $state in
        stopped)
          info "handoff skipped" "$name: not running"
          skipped=$((skipped + 1)) ;;
        unreachable)
          info "handoff FAILED" "$name: cannot reach socket; check session list --json"
          failed=$((failed + 1)) ;;
        running)
          attempted=$((attempted + 1))
          handoff_one "$name" "${args[@]}" || failed=$((failed + 1)) ;;
      esac
    done <<< "$targets"
    info "handoff summary" "$attempted attempted; $skipped stopped; $failed failed"
  else
    handoff_one "$HANDOFF_SESSION" "${args[@]}" || failed=1
  fi

  local stale
  stale=$(stale_pids)
  if [[ -n $stale ]]; then
    info "still on old binary" "clients/wrappers may need reopening; inspect servers before restarting:"
    echo "$stale" | while read -r p; do ps -p "$p" -o pid=,command= | sed 's/^/      /'; done
  fi
  (( failed == 0 ))
}

# --- status -----------------------------------------------------------------
if [[ $MODE == status ]]; then
  step "herdr fork status"
  info "platform" "$OS ($(uname -m))"
  info "repo" "$REPO"
  info "branch" "$BRANCH"
  if [[ -d $SRC/.git ]]; then
    info "local HEAD" "$(git -C "$SRC" rev-parse --short HEAD) $(git -C "$SRC" log --format=%s -1)"
    info "remote HEAD" "$(git -C "$SRC" ls-remote --exit-code --heads origin "refs/heads/$BRANCH" 2>/dev/null | cut -c1-7 || echo unavailable)"
    info "installed from" "$(head -1 "$STAMP" 2>/dev/null | cut -c1-7 || echo 'never')"
    info "artifacts" "$([[ -d $SRC/target ]] && echo "present ($(du -sh "$SRC" 2>/dev/null | cut -f1))" || echo "cleaned ($(du -sh "$SRC" 2>/dev/null | cut -f1))")"
  else
    info "source" "not cloned yet"
  fi
  info "built binary" "$([[ -x $BIN ]] && "$BIN" --version 2>&1 | head -1 || echo none) [$(built_sha)]"
  info "install path" "$DEST"
  info "installed" "$([[ -x $DEST ]] && "$DEST" --version 2>&1 | head -1 || echo none) [$(installed_sha)]"
  info "$(pkg_label)" "$(pkg_status)"
  info "PATH resolves to" "$(command -v herdr || echo 'NOT FOUND')"
  exit 0
fi

# --- update + build ---------------------------------------------------------
step "Fetching $REPO ($BRANCH)"
info "platform" "$OS ($(uname -m))"
check_prereqs
ensure_src
read_toolchains
info "rust (from tree)" "$RUST"
info "zig (from tree)" "$ZIG_VERSION"

# Nothing to do at all? Artifacts are deleted after install, so the question is
# not "is there a built binary" but "is the INSTALLED one from this commit".
if [[ $MODE == install ]] && (( ! FORCE )) &&
   installation_is_current; then
  step "Already current"
  info "installed" "$("$DEST" --version 2>&1 | head -1)"
  info "from commit" "$(echo "$HEAD_SHA" | cut -c1-7)"
  install_bash_history
  install_claude_integration
  # "Already current" is about the binary ON DISK, which says nothing about what
  # the RUNNING processes are executing -- install without handoff leaves the
  # server on its old inode. So --handoff still has work to do here, and this is
  # in fact its most common use: hand off after an earlier plain install.
  if (( HANDOFF )); then
    step "Handing off live sessions to the new binary"
    live_handoff
  fi
  (( KEEP )) || purge_artifacts
  exit 0
fi

need_build=0
if (( FORCE )); then
  need_build=1; info "rebuild" "forced"
elif [[ ! -x $BIN ]]; then
  need_build=1; info "rebuild" "no build artifacts (cleaned after last install)"
elif [[ $(cat "$BIN.built-from" 2>/dev/null) != "$HEAD_SHA" ]]; then
  need_build=1; info "rebuild" "existing binary has no matching build commit"
else
  info "rebuild" "reusing existing artifacts"
fi

if (( need_build )); then
  step "Toolchains (mise, user-level -- no root, no system package manager)"
  # Deliberately down here rather than next to read_toolchains: probing costs a
  # zig install, and a run that turns out to have nothing to build should not
  # pay for it.
  mise install "rust@$RUST" "zig@$ZIG_VERSION"
  resolve_zig

  step "Building (release)"
  # A failed or interrupted Cargo invocation must leave the artifact unverified.
  rm -f "$BIN.built-from"
  # SHIM_PATH is "<dir>:" when resolve_zig had to force an older SDK, empty
  # otherwise. Scoped to this one command rather than exported, so nothing else
  # in the session inherits a doctored xcrun.
  ( cd "$SRC" && PATH="$SHIM_PATH$PATH" \
      mise x "rust@$RUST" "zig@$ZIG_VERSION" -- cargo build --release )
  printf '%s\n' "$HEAD_SHA" > "$BIN.built-from"
  # $STAMP is not updated here. It means "the installed binary came from this commit",
  # and a successful build has installed nothing. Stamping it here made `build`
  # mode poison the next `install`: DEST exists (the OLD binary) and the stamp
  # already matches HEAD, so the "Already current" check short-circuits, purges
  # the artifacts and exits, leaving the old binary in place while reporting
  # success. The only write is after the install below.
  info "built" "$("$BIN" --version 2>&1 | head -1)"
fi

# Validate the config against the NEW binary before it replaces a working one.
step "Validating your config against the new build"
# Captured into a variable rather than `... | tee /dev/stderr | grep`: when this
# script's stdout and stderr are the same FILE (bash herdr-fork.sh > log 2>&1),
# tee opens /dev/stderr with O_TRUNC and rewinds to offset 0, destroying every
# line written before it. Silent, and only visible when you redirect to a file.
config_out=$("$BIN" config check 2>&1) || true
printf '    %s\n' "$config_out"
grep -qi '^config: ok' <<<"$config_out" ||
  die "config check failed against the new build -- not installing"

[[ $MODE == build ]] && { echo; echo "Built only. Re-run without 'build' to install."; exit 0; }

# --- install ----------------------------------------------------------------
# Swapping the binary under a live session leaves that process on the old inode
# and can confuse a later reattach. Refuse rather than surprise you.
if pgrep -x herdr >/dev/null 2>&1; then
  echo
  running_herdr | sed 's/^/    /'
  # --force has to actually bypass this, not just be mentioned in the error:
  # the common case is running this script FROM a herdr session, where an
  # absolute guard means you could never update at all.
  if (( FORCE || ALLOW_RUNNING )); then
    (( HANDOFF )) || {
      info "warning" "installing under live sessions"
      info "" "they stay on the old inode until restarted"
      info "" "re-run with --handoff to move the server across without losing panes"
    }
  else
    die "herdr is running -- close those sessions first, re-run with --handoff to
    keep your panes, or --allow-running to install and restart manually"
  fi
fi

step "Installing to $DEST"
if pkg_installed; then
  echo "    removing the packaged herdr (it shadows nothing, but keep it tidy)"
  pkg_remove
else
  info "$(pkg_label)" "already absent"
fi
install_binary

# Stamped only after the binary is in place, so an aborted install never claims
# to be current.
stamp_installation

step "Verifying"
hash -r 2>/dev/null || true
resolved=$(command -v herdr || echo 'NOT FOUND')
info "which herdr" "$resolved"
# Belt and braces against the PATH-ordering trap the INSTALL_DIR comment
# describes: if something still shadows what we just wrote, say so out loud
# rather than leave you wondering why --version disagrees with the commit.
[[ $resolved == "$DEST" ]] || info "warning" "PATH prefers $resolved over $DEST"
info "version" "$("$DEST" --version 2>&1 | head -1)"
info "config" "$("$DEST" config check 2>&1 | head -1)"

install_bash_history
install_claude_integration

# After the install and verify, so a handoff never points a live server at a
# binary that failed its own config check.
if (( HANDOFF )); then
  step "Handing off live sessions to the new binary"
  live_handoff
fi

if (( KEEP )); then
  step "Keeping build artifacts (--keep-build)"
  info "size" "$(du -sh "$SRC" 2>/dev/null | cut -f1)"
else
  step "Removing build artifacts"
  # Only after the install and verification above succeeded -- set -e means a
  # failure anywhere earlier aborts before we destroy anything rebuildable.
  purge_artifacts
fi
echo
echo "    Config lives at ~/.config/herdr/config.toml (symlinked to this repo by install.sh)."
