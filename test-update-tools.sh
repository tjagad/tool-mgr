#!/usr/bin/env bash
# test-update-tools.sh - run update-tools.sh in every mode and report a table.
#
# Every scenario runs in an isolated environment:
#   - dev mode on the host, inside a throwaway directory
#   - prod mode on the host, dry-run only (never touches /opt)
#   - prod mode in a docker container (update-tools.sh --docker)
#   - docker-in-docker simulations: docker absent, docker present but
#     unusable for a pseudo user, docker usable
#
# Usage: ./test-update-tools.sh [--full] [--keep]
#   --full  install every tool instead of a small subset
#   --keep  keep the logs of the run

set -uo pipefail

REPO_DIR=$(cd "$(dirname "$0")" && pwd)
UPDATE="$REPO_DIR/update-tools.sh"
TEST_DIR="$REPO_DIR/test"

FULL=0
KEEP=0
for arg in "$@"; do
  case $arg in
    --full) FULL=1 ;;
    --keep) KEEP=1 ;;
    -h|--help) echo "usage: $0 [--full] [--keep]"; exit 0 ;;
    *) echo "error: unknown option $arg" >&2; exit 1 ;;
  esac
done

[ -x "$UPDATE" ] || { echo "error: $UPDATE is missing or not executable" >&2; exit 1; }
TOOLS=$(sed -n 's/^TOOLS=(\(.*\))$/\1/p' "$UPDATE")
[ -n "$TOOLS" ] || { echo "error: cannot read the tool list from $UPDATE" >&2; exit 1; }
TOOL_COUNT=$(wc -w <<<"$TOOLS")

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/upd-tools-tests.XXXXXX") || {
  echo "error: cannot create a temporary directory" >&2
  exit 1
}
export TMPDIR="$TEST_ROOT/tmp"
mkdir -p "$TMPDIR" "$TEST_ROOT/logs" "$TEST_ROOT/context"
LOG_DIR="$TEST_ROOT/logs"
CTX="$TEST_ROOT/context"
cp "$UPDATE" "$CTX/"
cp "$TEST_DIR"/Dockerfile.* "$CTX/"

IMG_PREFIX="upd-tools-test-$$"
IMG_NO_DOCKER="$IMG_PREFIX-nodocker"
IMG_NO_RIGHTS="$IMG_PREFIX-norights"
IMAGES=()

cleanup() {
  local img
  for img in "${IMAGES[@]}"; do
    docker rmi -f "$img" >/dev/null 2>&1
  done
  if [ "$KEEP" = 1 ]; then
    echo "logs kept in $LOG_DIR"
  else
    rm -rf "$TEST_ROOT"
  fi
}
trap cleanup EXIT

DOCKER_OK=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  DOCKER_OK=1
fi

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

NAMES=()
STATUSES=()
DETAILS=()

run_case() { # name function
  local name=$1 fn=$2 log st detail
  log="$LOG_DIR/${name//[^A-Za-z0-9._-]/_}.log"
  printf '  running %-40s' "$name"
  "$fn" >"$log" 2>&1
  st=$?
  detail=$(grep '^detail: ' "$log" | tail -n 1)
  detail=${detail#detail: }
  case $st in
    0)  st=PASS ;;
    77) st=SKIP ;;
    *)  st=FAIL
        [ -n "$detail" ] || detail=$(tail -n 1 "$log") ;;
  esac
  [ -n "$detail" ] || detail=$(tail -n 1 "$log")
  NAMES+=("$name")
  STATUSES+=("$st")
  DETAILS+=("$detail")
  printf '%s\n' "$st"
  if [ "$st" = FAIL ]; then
    sed 's/^/      /' <<<"$(tail -n 5 "$log")"
  fi
}

ensure_image() { # image dockerfile
  local img=$1 dockerfile=$2
  docker image inspect "$img" >/dev/null 2>&1 && return 0
  docker build -q -t "$img" -f "$CTX/$dockerfile" "$CTX" || return 1
  IMAGES+=("$img")
}

need_docker() {
  [ "$DOCKER_OK" = 1 ] && return 0
  echo "detail: docker is not usable on this host"
  return 77
}

# every tool must appear in a summary line
check_all_tools() { # output pattern
  local out=$1 pattern=$2 t
  for t in $TOOLS; do
    grep -q "$(printf "$pattern" "$t")" <<<"$out" || {
      echo "no '$pattern' summary for $t"
      return 1
    }
  done
}

# ---------------------------------------------------------------------------
# scenarios
# ---------------------------------------------------------------------------

t_syntax() {
  bash -n "$UPDATE" || return 1
  echo "detail: bash -n clean"
}

t_list() {
  local out expected
  out=$("$UPDATE" --list) || return 1
  expected=$TOOLS
  [ "$(echo $out)" = "$expected" ] || {
    echo "expected: $expected"
    echo "got:      $(echo $out)"
    return 1
  }
  echo "detail: $TOOL_COUNT tools listed"
}

t_cli_docker_dev() {
  local out st
  out=$("$UPDATE" --docker --dev 2>&1); st=$?
  [ "$st" -eq 1 ] || return 1
  grep -q 'cannot be combined with --dev' <<<"$out" || return 1
  echo "detail: rejected with a clear message"
}

t_host_docker_unusable() {
  local out st
  out=$(DOCKER_HOST=unix:///nonexistent "$UPDATE" --docker 2>&1); st=$?
  [ "$st" -eq 0 ] || return 1
  grep -qE 'docker is (not installed|installed but not usable)' <<<"$out" || return 1
  echo "detail: warned and exited 0"
}

t_dev_dry_run() {
  local d="$TEST_ROOT/dev-dry" out st
  mkdir -p "$d" && cp "$UPDATE" "$d/" || return 1
  out=$(cd "$d" && ./update-tools.sh --dev --dry-run 2>&1); st=$?
  [ "$st" -eq 0 ] || { tail -n 5 <<<"$out"; return 1; }
  check_all_tools "$out" '%s: would update' || return 1
  echo "detail: all $TOOL_COUNT tools planned"
}

t_dev_install() {
  local d="$TEST_ROOT/dev-install" only=() out
  [ "$FULL" = 0 ] && only=(--only nvim,lazygit)
  mkdir -p "$d" && cp "$UPDATE" "$d/" || return 1
  (cd "$d" && ./update-tools.sh --dev "${only[@]}") >"$d/first.log" 2>&1 || {
    tail -n 5 "$d/first.log"
    return 1
  }
  out=$(cd "$d" && ./update-tools.sh --dev "${only[@]}" 2>&1) || {
    tail -n 5 <<<"$out"
    return 1
  }
  grep -q 'up to date' <<<"$out" || { tail -n 5 <<<"$out"; return 1; }
  if grep -q 'updating (' <<<"$out"; then
    echo "the second run updated something again"
    return 1
  fi
  "$d/.local/bin/nvim" --version >/dev/null 2>&1 || {
    echo "the installed nvim does not run"
    return 1
  }
  # the nvim prefix must be traversable, clean and linked as vi/vim too
  [ "$(stat -c %a "$d/.local/opt/nvim")" = 755 ] || {
    echo "the nvim prefix is not mode 755"
    return 1
  }
  if find "$d/.local/opt/nvim" -name '*.tar.gz' | grep -q .; then
    echo "the downloaded tarball was left in the nvim prefix"
    return 1
  fi
  local name
  for name in vi vim; do
    [ "$(readlink "$d/.local/bin/$name")" = "$d/.local/opt/nvim/bin/nvim" ] || {
      echo "$name is not linked to nvim"
      return 1
    }
  done
  # links are repaired even when the tool is already up to date
  rm -f "$d/.local/bin/vi"
  (cd "$d" && ./update-tools.sh --dev "${only[@]}") >/dev/null 2>&1 || return 1
  [ "$(readlink "$d/.local/bin/vi")" = "$d/.local/opt/nvim/bin/nvim" ] || {
    echo "vi was not relinked on an up-to-date run"
    return 1
  }
  echo "detail: installed, binary runs, vi/vim linked, prefix 755 and clean, second run skipped"
}

t_prod_host_dry_run() {
  local out st
  out=$(cd "$REPO_DIR" && ./update-tools.sh --prod --dry-run 2>&1); st=$?
  [ "$st" -eq 0 ] || { tail -n 5 <<<"$out"; return 1; }
  grep -q 'would update\|up to date' <<<"$out" || return 1
  echo "detail: planned against /opt without writing anything"
}

t_prod_host_uninstall_dry_run() {
  local out st
  out=$(cd "$REPO_DIR" && ./update-tools.sh uninstall --prod --dry-run 2>&1); st=$?
  [ "$st" -eq 0 ] || { tail -n 5 <<<"$out"; return 1; }
  grep -q '(dry-run) rm' <<<"$out" || { tail -n 5 <<<"$out"; return 1; }
  echo "detail: printed the removals without touching /opt"
}

t_dev_uninstall() {
  local d="$TEST_ROOT/dev-uninstall" out name
  mkdir -p "$d" && cp "$UPDATE" "$d/" || return 1
  (cd "$d" && ./update-tools.sh --dev --only nvim,lazygit) >"$d/first.log" 2>&1 || {
    tail -n 5 "$d/first.log"
    return 1
  }
  [ -x "$d/.local/bin/nvim" ] || { echo "nvim was not installed"; return 1; }

  # a dry run must not remove anything
  out=$(cd "$d" && ./update-tools.sh uninstall --dev --only nvim --dry-run 2>&1) || {
    tail -n 5 <<<"$out"
    return 1
  }
  [ -d "$d/.local/opt/nvim" ] || { echo "the dry run removed the prefix"; return 1; }
  [ -L "$d/.local/bin/nvim" ] || { echo "the dry run removed the link"; return 1; }

  # uninstall only nvim: prefix and nvim/vi/vim links go, lazygit stays
  out=$(cd "$d" && ./update-tools.sh uninstall --dev --only nvim 2>&1) || {
    tail -n 5 <<<"$out"
    return 1
  }
  [ ! -e "$d/.local/opt/nvim" ] || { echo "the nvim prefix still exists"; return 1; }
  for name in nvim vi vim; do
    [ ! -e "$d/.local/bin/$name" ] && [ ! -L "$d/.local/bin/$name" ] || {
      echo "the $name link still exists"
      return 1
    }
  done
  [ -x "$d/.local/bin/lazygit" ] || { echo "lazygit was removed too"; return 1; }

  # uninstalling again is clean
  out=$(cd "$d" && ./update-tools.sh uninstall --dev --only nvim 2>&1) || return 1
  grep -q 'nvim: not installed' <<<"$out" || { tail -n 5 <<<"$out"; return 1; }

  # the last tool takes the .local skeleton with it
  out=$(cd "$d" && ./update-tools.sh uninstall --dev 2>&1) || {
    tail -n 5 <<<"$out"
    return 1
  }
  [ ! -e "$d/.local" ] || { echo "the .local skeleton survived the last uninstall"; return 1; }
  echo "detail: removed the nvim prefix and links, kept lazygit, then removed the .local skeleton"
}

t_docker_prod() {
  local only=() out st second
  need_docker || return $?
  [ "$FULL" = 0 ] && only=(--only nvim)
  out=$(cd "$REPO_DIR" && ./update-tools.sh --docker --prod "${only[@]}" 2>&1); st=$?
  [ "$st" -eq 0 ] || { tail -n 5 <<<"$out"; return 1; }
  grep -q -- '--- second run (must skip everything) ---' <<<"$out" || {
    echo "the second run did not happen"
    return 1
  }
  second=${out#*--- second run (must skip everything) ---}
  if grep -q 'updating (' <<<"$second"; then
    echo "the second run installed something again"
    return 1
  fi
  grep -q 'up to date' <<<"$second" || return 1
  grep -q -- '--- uninstall (must remove everything) ---' <<<"$out" || {
    echo "the uninstall run did not happen"
    return 1
  }
  echo "detail: container install succeeded, second run skipped, uninstall left nothing"
}

t_dind_no_docker() {
  local out st
  need_docker || return $?
  ensure_image "$IMG_NO_DOCKER" Dockerfile.no-docker || {
    echo "image build failed"
    return 1
  }
  out=$(docker run --rm "$IMG_NO_DOCKER" ./update-tools.sh --prod --docker 2>&1); st=$?
  [ "$st" -eq 0 ] || { tail -n 5 <<<"$out"; return 1; }
  grep -q 'docker is not installed' <<<"$out" || { tail -n 5 <<<"$out"; return 1; }
  echo "detail: warned about the missing docker and exited 0"
}

t_dind_no_rights() {
  local mount=() mode="no daemon socket" out st
  need_docker || return $?
  ensure_image "$IMG_NO_RIGHTS" Dockerfile.no-rights || {
    echo "image build failed"
    return 1
  }
  # give the container a daemon the pseudo user may not use, when possible
  if docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
       "$IMG_NO_RIGHTS" docker info >/dev/null 2>&1 &&
     ! docker run --rm -v /var/run/docker.sock:/var/run/docker.sock --user tester \
       "$IMG_NO_RIGHTS" docker info >/dev/null 2>&1; then
    mount=(-v /var/run/docker.sock:/var/run/docker.sock)
    mode="daemon reachable by root, not by tester"
  fi
  out=$(docker run --rm "${mount[@]}" --user tester "$IMG_NO_RIGHTS" \
        ./update-tools.sh --prod --docker 2>&1); st=$?
  [ "$st" -eq 0 ] || { tail -n 5 <<<"$out"; return 1; }
  grep -q 'docker is installed but not usable' <<<"$out" || {
    tail -n 5 <<<"$out"
    return 1
  }
  grep -q 'tester' <<<"$out" || return 1
  echo "detail: warned for tester and exited 0 ($mode)"
}

t_dind_docker_usable() {
  local out st
  need_docker || return $?
  ensure_image "$IMG_NO_RIGHTS" Dockerfile.no-rights || {
    echo "image build failed"
    return 1
  }
  if ! docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
         "$IMG_NO_RIGHTS" docker info >/dev/null 2>&1; then
    echo "detail: the docker socket cannot be shared with the container"
    return 77
  fi
  out=$(docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
        "$IMG_NO_RIGHTS" ./update-tools.sh --prod --docker --only nvim 2>&1); st=$?
  [ "$st" -eq 0 ] || { tail -n 5 <<<"$out"; return 1; }
  grep -q -- '--- second run (must skip everything) ---' <<<"$out" || {
    tail -n 5 <<<"$out"
    return 1
  }
  echo "detail: nested docker validation completed"
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------

printf 'testing %s\n' "$UPDATE"
if [ "$DOCKER_OK" = 1 ]; then
  echo "docker: usable on this host"
else
  echo "docker: not usable on this host (docker-based scenarios will be skipped)"
fi
[ "$FULL" = 1 ] && echo "tools: all ($TOOL_COUNT)" || echo "tools: subset for speed (use --full for all)"
echo

run_case "syntax check"                  t_syntax
run_case "list tools"                    t_list
run_case "--docker --dev rejected"        t_cli_docker_dev
run_case "host: --docker without daemon"  t_host_docker_unusable
run_case "dev: dry-run"                   t_dev_dry_run
run_case "dev: install + skip"            t_dev_install
run_case "dev: uninstall"                 t_dev_uninstall
run_case "prod host: dry-run"             t_prod_host_dry_run
run_case "prod host: uninstall dry-run"   t_prod_host_uninstall_dry_run
run_case "prod in docker: install + skip" t_docker_prod
run_case "dind: docker absent"            t_dind_no_docker
run_case "dind: docker without rights"    t_dind_no_rights
run_case "dind: docker usable"            t_dind_docker_usable

echo
width=4
for name in "${NAMES[@]}"; do
  [ "${#name}" -gt "$width" ] && width=${#name}
done
printf '%-6s  %-*s  %s\n' "RESULT" "$width" "TEST" "DETAILS"
printf '%-6s  %-*s  %s\n' "------" "$width" "----" "-------"
failed=0
for i in "${!NAMES[@]}"; do
  printf '%-6s  %-*s  %s\n' "${STATUSES[$i]}" "$width" "${NAMES[$i]}" "${DETAILS[$i]}"
  [ "${STATUSES[$i]}" = FAIL ] && failed=1
done
exit "$failed"
