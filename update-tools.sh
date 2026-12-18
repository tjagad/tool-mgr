#!/usr/bin/env bash
#
# update-tools.sh - update the developer CLI tools used in this project.
#
# Every tool gets its own prefix so a vendor installer can never touch
# anything outside of it:
#
#   production (default)    /opt/<tool>             -> /usr/local/bin/<tool>
#   development (--dev)     $PWD/.local/opt/<tool>  -> $PWD/.local/bin/<tool>
#
# Vendor installers are re-used where they exist and are prefix friendly.
# zellij, mouseless and lazygit are fetched straight from their GitHub
# releases: their installers either do not exist or hardcode /usr/local/bin
# and sudo.  Before anything is installed the version already present in the
# prefix is compared with the latest upstream release; when nothing is newer
# the tool is skipped.
#
# Usage:
#   sudo ./update-tools.sh                 update everything under /opt
#   sudo ./update-tools.sh uninstall       remove everything from /opt and its links
#   ./update-tools.sh --dev                install under $PWD/.local/opt
#   ./update-tools.sh --only bun,pi        only update the named tools
#   ./update-tools.sh --force              reinstall even when up to date
#   ./update-tools.sh --dry-run            print the commands, change nothing
#   ./update-tools.sh --docker             validate production mode in a container
#   ./update-tools.sh --list               list the known tools
#
set -uo pipefail

TOOLS=(bun deno lazygit lazydocker mouseless starship zellij opencode pi omp nvim telegram zen git-assembler)

MODE=prod
ACTION=install
FORCE=0
DRY_RUN=0
DOCKER=0
ONLY=""
ARCH=$(uname -m)
SCRIPT_PATH=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")

usage() {
  cat <<'EOF'
Usage: update-tools.sh [install|uninstall] [options]

  install          install or update the tools (default)
  uninstall        remove the tools from their prefix and their links
  --dev            install into $PWD/.local/opt (default: /opt)
  --prod           install into /opt (default)
  --only a,b,c     only handle the listed tools
  --force, -f      reinstall even when the tool is up to date (install only)
  --dry-run, -n    print what would be done, change nothing
  --docker         validate production mode in a throwaway docker container
                   (an add-on to --prod; cannot be combined with --dev
                   or with uninstall)
  --list           list the known tools
  -h, --help       show this help
EOF
}

while [ $# -gt 0 ]; do
  case $1 in
    install|uninstall) ACTION=$1 ;;
    --dev) MODE=dev ;;
    --prod) MODE=prod ;;
    --force|-f) FORCE=1 ;;
    --dry-run|-n) DRY_RUN=1 ;;
    --docker) DOCKER=1 ;;
    --only) shift; ONLY=${1:-}; ONLY=${ONLY// /} ;;
    --only=*) ONLY=${1#*=}; ONLY=${ONLY// /} ;;
    --list) printf '%s\n' "${TOOLS[@]}"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [ "$MODE" = dev ]; then
  OPT_ROOT="$PWD/.local/opt"
  LINK_DIR="$PWD/.local/bin"
else
  OPT_ROOT="/opt"
  LINK_DIR="/usr/local/bin"
fi

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

if [ "$DOCKER" = 1 ] && [ "$MODE" = dev ]; then
  die "--docker validates production mode; it cannot be combined with --dev"
fi

if [ "$DOCKER" = 1 ] && [ "$ACTION" = uninstall ]; then
  die "--docker validates installs; it cannot be combined with uninstall"
fi

# The same prerequisites are checked in every mode.  The script makes no
# assumption about where it runs (host, VM or container): every dependency
# is checked and all missing ones are reported at once.
missing_deps=()
for dep in curl tar xz python3; do
  command -v "$dep" >/dev/null 2>&1 || missing_deps+=("$dep")
done
[ ${#missing_deps[@]} -eq 0 ] ||
  die "missing required dependencies: ${missing_deps[*]}"

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

selected() {
  [ -z "$ONLY" ] && return 0
  case ",$ONLY," in *",$1,"*) return 0 ;; esac
  return 1
}

# first version found in the input, with any suffix dropped: prefer x.y.z, fall
# back to x.y (Zen releases are tagged like 1.27b)
normalize_version() {
  awk '
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++)
        if (match(line[i], /[0-9]+\.[0-9]+\.[0-9]+/)) { print substr(line[i], RSTART, RLENGTH); exit }
      for (i = 1; i <= NR; i++)
        if (match(line[i], /[0-9]+\.[0-9]+/)) { print substr(line[i], RSTART, RLENGTH); exit }
    }'
}

version_ge() { # true when $1 >= $2
  [ "$1" = "$2" ] && return 0
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]
}

latest_github() { # owner/repo -> tag of the latest release
  local url
  url=$(curl -fsSL -o /dev/null -w '%{url_effective}' --connect-timeout 15 \
              "https://github.com/$1/releases/latest") || return 1
  printf '%s\n' "${url##*/}"
}

latest_gitlab() { # url-encoded project path -> tag of the latest release
  curl -fsSL --connect-timeout 15 \
    "https://gitlab.com/api/v4/projects/$1/releases" |
    grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 |
    sed -E 's/.*"([^"]+)"$/\1/'
}

prepare_dir() {
  [ "$DRY_RUN" = 1 ] && return 0
  mkdir -p "$1"
}

run_cmd() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '    (dry-run)'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

# PATH handed to vendor installers.  In development mode /usr/local/bin is
# hidden so an installer never discovers the production launcher and tries to
# update the /opt copy (the pi installer resolves /usr/local/bin/pi to /opt/pi).
installer_path() {
  [ "$MODE" = dev ] || { printf '%s' "$PATH"; return 0; }
  local out= entry IFS=:
  for entry in $PATH; do
    [ -n "$entry" ] || continue
    [ "$entry" = /usr/local/bin ] && continue
    out=${out:+$out:}$entry
  done
  printf '%s' "$out"
}

run_vendor() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '    (dry-run)'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  env "PATH=$(installer_path)" "$@"
}

# ---------------------------------------------------------------------------
# per tool facts
# ---------------------------------------------------------------------------

tool_bin() { # path of the main binary relative to the tool prefix
  case $1 in
    bun)        echo bin/bun ;;
    deno)       echo bin/deno ;;
    lazygit)    echo bin/lazygit ;;
    lazydocker) echo bin/lazydocker ;;
    mouseless)  echo bin/mouseless ;;
    starship)   echo bin/starship ;;
    zellij)     echo bin/zellij ;;
    opencode)   echo .opencode/bin/opencode ;;
    pi)         echo .pi/agent/bin/pi ;;
    omp)        echo omp ;;
    nvim)       echo bin/nvim ;;
    telegram)   echo Telegram ;;
    zen)        echo zen ;;
    git-assembler) echo bin/git-assembler ;;
  esac
}

tool_latest_version() {
  case $1 in
    bun)        latest_github oven-sh/bun ;;
    deno)       latest_github denoland/deno ;;
    lazygit)    latest_github jesseduffield/lazygit ;;
    lazydocker) latest_github jesseduffield/lazydocker ;;
    mouseless)  latest_github jbensmann/mouseless ;;
    starship)   latest_github starship/starship ;;
    zellij)     latest_github zellij-org/zellij ;;
    omp)        latest_github can1357/oh-my-pi ;;
    nvim)       latest_github neovim/neovim ;;
    zen)        latest_github zen-browser/desktop ;;
    git-assembler) latest_gitlab wavexx%2Fgit-assembler ;;
    telegram)   curl -fsSL -o /dev/null -w '%{url_effective}' --connect-timeout 15 \
                  https://telegram.org/dl/desktop/linux | sed 's|.*/||' ;;
    opencode)   curl -fsSL --connect-timeout 15 https://opencode.ai/update/api/latest/cli/npm |
                  grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 |
                  sed -E 's/.*"([^"]+)"$/\1/' ;;
    pi)         curl -fsSL --connect-timeout 15 https://pi.dev/api/installer/releases/latest |
                  grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 |
                  sed -E 's/.*"([^"]+)"$/\1/' ;;
    *) return 1 ;;
  esac | normalize_version
}

# some tools cannot report their own version: the receipt written after an
# install is the only record (mouseless has no --version, and Telegram Desktop
# prints only Qt warnings for --version)
tool_can_report_version() {
  case $1 in
    mouseless|telegram) return 1 ;;
  esac
  return 0
}

# version reported by the installed binary itself
tool_binary_version() {
  local bin out
  tool_can_report_version "$1" || return 1
  bin="$OPT_ROOT/$1/$(tool_bin "$1")"
  [ -x "$bin" ] || return 1
  out=$("$bin" --version 2>/dev/null | head -n 1) || true
  printf '%s\n' "$out" | normalize_version
}

# version of the installed binary, or the last recorded one (some tools,
# mouseless for example, cannot report their own version)
tool_installed_version() {
  local v receipt="$OPT_ROOT/$1/.installed-version"
  v=$(tool_binary_version "$1")
  if [ -n "$v" ]; then
    printf '%s\n' "$v"
    return 0
  fi
  [ -f "$receipt" ] && head -n 1 "$receipt"
}

# ---------------------------------------------------------------------------
# custom installers (vendor scripts that are not prefix friendly)
# ---------------------------------------------------------------------------

install_mouseless() {
  local dir=$1 asset=mouseless_linux_amd64.tar.gz url tmp
  case $ARCH in
    x86_64|amd64) ;;
    *) warn "mouseless: only an amd64 release is published (host is $ARCH)"; return 1 ;;
  esac
  url="https://github.com/jbensmann/mouseless/releases/latest/download/$asset"
  if [ "$DRY_RUN" = 1 ]; then
    printf '    (dry-run) curl -fsSL %s | tar -x ; install -m755 mouseless %s/bin/mouseless\n' "$url" "$dir"
    return 0
  fi
  tmp=$(mktemp -d) || return 1
  if ! curl -fsSL -o "$tmp/$asset" "$url" ||
     ! tar -xf "$tmp/$asset" -C "$tmp"; then
    rm -rf "$tmp"
    return 1
  fi
  mkdir -p "$dir/bin"
  install -m 755 "$tmp/mouseless" "$dir/bin/mouseless"
  rm -rf "$tmp"
}

install_zellij() {
  local dir=$1 target asset url tmp
  case $ARCH in
    x86_64|amd64)  target=x86_64 ;;
    aarch64|arm64) target=aarch64 ;;
    *) warn "zellij: unsupported architecture $ARCH"; return 1 ;;
  esac
  asset="zellij-${target}-unknown-linux-musl.tar.gz"
  url="https://github.com/zellij-org/zellij/releases/latest/download/$asset"
  if [ "$DRY_RUN" = 1 ]; then
    printf '    (dry-run) curl -fsSL %s | tar -x ; install -m755 zellij %s/bin/zellij\n' "$url" "$dir"
    return 0
  fi
  tmp=$(mktemp -d) || return 1
  if ! curl -fsSL -o "$tmp/$asset" "$url" ||
     ! tar -xf "$tmp/$asset" -C "$tmp"; then
    rm -rf "$tmp"
    return 1
  fi
  mkdir -p "$dir/bin"
  install -m 755 "$tmp/zellij" "$dir/bin/zellij"
  rm -rf "$tmp"
}

# The vendor installer refuses to run as root, which production mode needs.
# Mirror what it does: take the archive name from checksums.txt and unpack it.
install_lazygit() {
  local dir=$1 la_arch line archive url tmp
  case $ARCH in
    x86_64|amd64)  la_arch=x86_64 ;;
    aarch64|arm64) la_arch=arm64 ;;
    *) warn "lazygit: unsupported architecture $ARCH"; return 1 ;;
  esac
  if [ "$DRY_RUN" = 1 ]; then
    printf '    (dry-run) download lazygit linux/%s release archive ; install -m755 lazygit %s/bin/lazygit\n' "$la_arch" "$dir"
    return 0
  fi
  tmp=$(mktemp -d) || return 1
  if ! curl -fsSL -o "$tmp/checksums.txt" \
            https://github.com/jesseduffield/lazygit/releases/latest/download/checksums.txt; then
    rm -rf "$tmp"
    return 1
  fi
  line=$(grep "  lazygit_[^_]*_linux_${la_arch}\.tar\.gz$" "$tmp/checksums.txt" | head -n 1)
  if [ -z "$line" ]; then
    warn "lazygit: no linux/$la_arch archive in the latest release"
    rm -rf "$tmp"
    return 1
  fi
  archive=${line##* }
  expected=${line%% *}
  url="https://github.com/jesseduffield/lazygit/releases/latest/download/$archive"
  if ! curl -fsSL -o "$tmp/$archive" "$url"; then
    rm -rf "$tmp"
    return 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$tmp/$archive" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
      warn "lazygit: checksum mismatch for $archive"
      rm -rf "$tmp"
      return 1
    fi
  fi
  if ! tar -xzf "$tmp/$archive" -C "$tmp" lazygit; then
    rm -rf "$tmp"
    return 1
  fi
  mkdir -p "$dir/bin"
  install -m 755 "$tmp/lazygit" "$dir/bin/lazygit"
  rm -rf "$tmp"
}

# Download a tarball that contains one top-level directory and replace the
# whole prefix tree with it.  The new tree is assembled next to the prefix and
# moved in with a rename, so a failed copy never leaves a half-installed tool.
# The version receipt survives the replacement.
install_tree() { # dir url archive-name
  local dir=$1 url=$2 asset=$3 tmp new old parent
  if [ "$DRY_RUN" = 1 ]; then
    printf '    (dry-run) curl -fsSL %s | tar -x -C %s --strip-components=1\n' "$url" "$dir"
    return 0
  fi
  tmp=$(mktemp -d) || return 1
  # Extract into $tmp/root so the downloaded tarball is never copied into the
  # prefix.
  if ! curl -fsSL -o "$tmp/$asset" "$url" ||
     ! mkdir -p "$tmp/root" ||
     ! tar -xf "$tmp/$asset" -C "$tmp/root" --strip-components=1; then
    rm -rf "$tmp"
    return 1
  fi
  # Assemble the replacement next to the prefix: the final move must be a
  # rename on the same filesystem.  mktemp creates 0700 and cp -a keeps it, so
  # the mode is fixed before the move.
  parent=$(dirname "$dir")
  mkdir -p "$parent" || { rm -rf "$tmp"; return 1; }
  new=$(mktemp -d "$parent/.${dir##*/}.new.XXXXXX") || { rm -rf "$tmp"; return 1; }
  if ! cp -a "$tmp/root/." "$new/" || ! chmod 755 "$new"; then
    rm -rf "$new" "$tmp"
    return 1
  fi
  if [ -f "$dir/.installed-version" ]; then
    cp -a "$dir/.installed-version" "$new/"
  fi
  # mv cannot atomically exchange two non-empty directories, so the old tree
  # is renamed away first and restored if the new one cannot take its place.
  if [ -e "$dir" ]; then
    old="$new.old"
    if ! mv "$dir" "$old"; then
      rm -rf "$new" "$tmp"
      return 1
    fi
    if ! mv "$new" "$dir"; then
      mv "$old" "$dir"
      rm -rf "$new" "$tmp"
      return 1
    fi
    rm -rf "$old"
  elif ! mv "$new" "$dir"; then
    rm -rf "$new" "$tmp"
    return 1
  fi
  rm -rf "$tmp"
}

install_neovim() {
  local target
  case $ARCH in
    x86_64|amd64)  target=x86_64 ;;
    aarch64|arm64) target=arm64 ;;
    *) warn "nvim: unsupported architecture $ARCH"; return 1 ;;
  esac
  install_tree "$1" \
    "https://github.com/neovim/neovim/releases/latest/download/nvim-linux-${target}.tar.gz" \
    "nvim-linux-${target}.tar.gz"
}

install_telegram() {
  case $ARCH in
    x86_64|amd64) ;;
    *) warn "telegram: only an x64 build is published (host is $ARCH)"; return 1 ;;
  esac
  install_tree "$1" https://telegram.org/dl/desktop/linux tsetup.tar.xz
}

install_zen() {
  local target
  case $ARCH in
    x86_64|amd64)  target=x86_64 ;;
    aarch64|arm64) target=aarch64 ;;
    *) warn "zen: unsupported architecture $ARCH"; return 1 ;;
  esac
  install_tree "$1" \
    "https://github.com/zen-browser/desktop/releases/latest/download/zen.linux-${target}.tar.xz" \
    "zen.linux-${target}.tar.xz"
}

# git-assembler is a single Python script, so there is nothing to unpack: take
# the file from the latest release tag.
install_git_assembler() {
  local dir=$1 tag url tmp
  tag=$(latest_gitlab wavexx%2Fgit-assembler) || return 1
  [ -n "$tag" ] || return 1
  url="https://gitlab.com/wavexx/git-assembler/-/raw/$tag/git-assembler"
  if [ "$DRY_RUN" = 1 ]; then
    printf '    (dry-run) curl -fsSL %s ; install -m755 git-assembler %s/bin/git-assembler\n' "$url" "$dir"
    return 0
  fi
  tmp=$(mktemp) || return 1
  if ! curl -fsSL -o "$tmp" "$url"; then
    rm -f "$tmp"
    return 1
  fi
  mkdir -p "$dir/bin"
  install -m 755 "$tmp" "$dir/bin/git-assembler"
  rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# install / update one tool
# ---------------------------------------------------------------------------

tool_install() {
  local t=$1 dir=$OPT_ROOT/$1
  prepare_dir "$dir"
  prepare_dir "$dir/$(dirname "$(tool_bin "$t")")"
  case $t in
    bun)
      run_vendor HOME="$dir" BUN_INSTALL="$dir" \
        bash -c 'curl -fsSL https://bun.sh/install | bash' ;;
    deno)
      run_vendor HOME="$dir" DENO_INSTALL="$dir" \
        bash -c 'curl -fsSL https://deno.land/install.sh | bash -s -- -y --no-modify-path' ;;
    lazygit)
      install_lazygit "$dir" ;;
    lazydocker)
      run_vendor HOME="$dir" DIR="$dir/bin" \
        bash -c 'curl -fsSL https://raw.githubusercontent.com/jesseduffield/lazydocker/master/scripts/install_update_linux.sh | bash' ;;
    mouseless)
      install_mouseless "$dir" ;;
    starship)
      run_vendor HOME="$dir" \
        bash -c 'curl -sS https://starship.rs/install.sh | sh -s -- -y --bin-dir "$1/bin"' _ "$dir" ;;
    zellij)
      install_zellij "$dir" ;;
    opencode)
      run_vendor HOME="$dir" \
        bash -c 'curl -fsSL https://opencode.ai/v2/install | bash' ;;
    pi)
      # The installer prompts on /dev/tty (install, add to profile, start
      # now).  Without a controlling terminal it takes the defaults we want:
      # install, leave the profile alone, do not start pi.
      if command -v setsid >/dev/null 2>&1; then
        run_vendor HOME="$dir" \
          setsid --wait bash -c 'curl -fsSL https://pi.dev/install.sh | bash'
      else
        run_vendor HOME="$dir" \
          bash -c 'curl -fsSL https://pi.dev/install.sh | bash'
      fi ;;
    omp)
      run_vendor HOME="$dir" PI_INSTALL_DIR="$dir" \
        bash -c 'curl -fsSL https://omp.sh/install | bash' ;;
    nvim)
      install_neovim "$dir" ;;
    telegram)
      install_telegram "$dir" ;;
    zen)
      install_zen "$dir" ;;
    git-assembler)
      install_git_assembler "$dir" ;;
    *)
      return 1 ;;
  esac
}

tool_links() { # every launcher name managed for a tool
  case $1 in
    nvim) printf '%s\n' nvim vi vim ;;
    *)    printf '%s\n' "$1" ;;
  esac
}

link_tool() {
  local t=$1 target name link
  target="$OPT_ROOT/$t/$(tool_bin "$t")"
  if [ "$DRY_RUN" = 0 ] && [ ! -x "$target" ]; then
    warn "$t: installed binary not found at $target"
    return 1
  fi
  for name in $(tool_links "$t"); do
    link="$LINK_DIR/$name"
    if [ -L "$link" ] && [ "$(readlink "$link")" = "$target" ]; then
      continue
    fi
    prepare_dir "$LINK_DIR"
    run_cmd ln -sfn "$target" "$link"
  done
}

unlink_tool() { # remove the links of a tool, but only the ones we created
  local t=$1 dir="$OPT_ROOT/$1" name link target removed=0
  for name in $(tool_links "$t"); do
    link="$LINK_DIR/$name"
    [ -L "$link" ] || continue
    target=$(readlink "$link")
    case $target in
      "$dir"/*) run_cmd rm -f "$link"; removed=1 ;;
      *) warn "$name: leaving $link (it points to $target)" ;;
    esac
  done
  [ "$removed" = 1 ]
}

uninstall_tool() {
  local t=$1 dir="$OPT_ROOT/$1" removed=0
  if [ -e "$dir" ] || [ -L "$dir" ]; then
    run_cmd rm -rf "$dir"
    removed=1
  fi
  unlink_tool "$t" && removed=1
  if [ "$removed" = 0 ]; then
    SUMMARY+=("$t: not installed")
  elif [ "$DRY_RUN" = 1 ]; then
    SUMMARY+=("$t: would remove")
  else
    SUMMARY+=("$t: removed")
  fi
}

# ---------------------------------------------------------------------------
# docker validation of production mode
# ---------------------------------------------------------------------------

docker_test_cleanup() {
  [ -n "${DOCKER_TEST_TMP:-}" ] && rm -rf "$DOCKER_TEST_TMP"
  [ -n "${DOCKER_TEST_IMAGE:-}" ] && docker rmi -f "$DOCKER_TEST_IMAGE" >/dev/null 2>&1
  return 0
}

# Check that docker is installed and that this user can talk to the daemon.
docker_check() {
  local err tcmd=()
  if ! command -v docker >/dev/null 2>&1; then
    warn "docker is not installed; skipping the docker validation"
    return 1
  fi
  command -v timeout >/dev/null 2>&1 && tcmd=(timeout 15)
  if ! err=$("${tcmd[@]}" docker info 2>&1 >/dev/null); then
    warn "docker is installed but not usable; skipping the docker validation"
    printf '%s\n' "$err" | grep -v '^$' | head -n 3 | sed 's/^/    /' >&2
    warn "is the docker daemon running and is $(id -un) allowed to use it?"
    return 1
  fi
  return 0
}

# Build a throwaway image from DOCKER_IMAGE (Debian testing by default), run
# production mode twice inside it -- install, then skip -- uninstall
# everything and remove the image again.
run_docker_test() {
  local image=${DOCKER_IMAGE:-debian:testing}
  local args=() status
  docker_check || return 0

  DOCKER_TEST_IMAGE=upd-tools-prod-test
  DOCKER_TEST_TMP=$(mktemp -d) || { warn "cannot create a temporary directory"; return 1; }
  trap docker_test_cleanup EXIT

  cat > "$DOCKER_TEST_TMP/Dockerfile" <<EOF
FROM $image
RUN apt-get update -qq && apt-get install -y -qq curl ca-certificates tar unzip openssl xz-utils nodejs npm python3 >/dev/null
COPY update-tools.sh run.sh /work/
WORKDIR /work
EOF

  cat > "$DOCKER_TEST_TMP/run.sh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
./update-tools.sh --prod "$@"
first=$?
echo
echo '--- second run (must skip everything) ---'
./update-tools.sh --prod "$@"
second=$?
echo
echo '--- uninstall (must remove everything) ---'
./update-tools.sh uninstall --prod "$@"
third=$?
for d in /opt/*; do
  [ -e "$d" ] || continue
  echo "leftover prefix: $d"
  third=1
done
for l in /usr/local/bin/*; do
  [ -L "$l" ] || continue
  case $(readlink "$l") in
    /opt/*) echo "leftover link: $l"; third=1 ;;
  esac
done
exit $(( first || second || third ))
EOF

  cp "$SCRIPT_PATH" "$DOCKER_TEST_TMP/update-tools.sh"
  [ -n "$ONLY" ] && args=(--only "$ONLY")

  printf '==> validating production mode in %s\n' "$image"
  if ! docker build -q -t "$DOCKER_TEST_IMAGE" "$DOCKER_TEST_TMP"; then
    warn "docker build failed"
    return 1
  fi
  docker run --rm "$DOCKER_TEST_IMAGE" bash /work/run.sh "${args[@]}"
  status=$?
  [ "$status" -eq 0 ] || warn "docker validation failed (exit status $status)"
  return "$status"
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

print_summary() {
  printf '\nSummary:\n'
  if [ ${#SUMMARY[@]} -eq 0 ]; then
    printf '  nothing selected\n'
  else
    for line in "${SUMMARY[@]}"; do printf '  %s\n' "$line"; done
  fi
}

if [ "$DOCKER" = 1 ]; then
  run_docker_test
  exit $?
fi

if [ "$MODE" = prod ] && [ "$DRY_RUN" = 0 ] && [ "$(id -u)" -ne 0 ]; then
  [ -w "$OPT_ROOT" ] && [ -w "$LINK_DIR" ] ||
    die "writing to $OPT_ROOT and $LINK_DIR needs root; re-run with sudo or use --dev"
fi

SUMMARY=()
FAILED=0

if [ "$ACTION" = uninstall ]; then
  for t in "${TOOLS[@]}"; do
    selected "$t" || continue
    printf '\n'
    log "$t ($OPT_ROOT/$t)"
    uninstall_tool "$t"
  done
  if [ "$MODE" = dev ] && [ "$DRY_RUN" = 0 ]; then
    # drop the directory skeleton an install created, when it is empty
    rmdir "$OPT_ROOT" "$LINK_DIR" "$(dirname "$OPT_ROOT")" 2>/dev/null
  fi
  print_summary
  [ "$FAILED" = 0 ] || exit 1
  exit 0
fi

for t in "${TOOLS[@]}"; do
  selected "$t" || continue
  dir="$OPT_ROOT/$t"
  printf '\n'
  log "$t ($dir)"

  installed=$(tool_installed_version "$t")
  latest=$(tool_latest_version "$t")

  if [ "$FORCE" = 0 ] && [ -n "$installed" ] && [ -n "$latest" ] &&
     version_ge "$installed" "$latest"; then
    printf '    up to date (%s)\n' "$installed"
    if link_tool "$t"; then
      SUMMARY+=("$t: up to date ($installed)")
    else
      SUMMARY+=("$t: link FAILED")
      FAILED=1
    fi
    continue
  fi

  if [ -z "$installed" ]; then
    reason="not installed"
    [ -n "$latest" ] && reason="$reason, latest $latest"
  elif [ -z "$latest" ]; then
    reason="latest version unknown"
  else
    reason="$installed -> $latest"
  fi
  printf '    updating (%s)\n' "$reason"

  if ! tool_install "$t"; then
    printf '    FAILED\n' >&2
    SUMMARY+=("$t: FAILED")
    FAILED=1
    continue
  fi

  if [ "$DRY_RUN" = 1 ]; then
    link_tool "$t"
    SUMMARY+=("$t: would update ($reason)")
    continue
  fi

  if ! link_tool "$t"; then
    SUMMARY+=("$t: link FAILED")
    FAILED=1
    continue
  fi

  newv=$(tool_binary_version "$t")
  [ -n "$newv" ] || newv=$latest
  [ -n "$newv" ] && printf '%s\n' "$newv" > "$dir/.installed-version"
  SUMMARY+=("$t: ${installed:-not installed} -> ${newv:-unknown}")
done

print_summary

if [ "$MODE" = dev ] && [ "$DRY_RUN" = 0 ]; then
  case ":$PATH:" in
    *":$LINK_DIR:"*) ;;
    *) printf '\nNote: %s is not in PATH.\n' "$LINK_DIR" ;;
  esac
fi

[ "$FAILED" = 0 ] || exit 1
