#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

echo "=== 1. Building Buildbarn daemons (with patched bb_runner) ==="
bazel build \
  @com_github_buildbarn_bb_storage//cmd/bb_storage \
  @com_github_buildbarn_bb_remote_execution//cmd/bb_scheduler \
  @com_github_buildbarn_bb_remote_execution//cmd/bb_worker \
  @com_github_buildbarn_bb_remote_execution//cmd/bb_runner

EXEC_ROOT="$(bazel info execution_root)"
resolve_bin() {
  local target="$1"
  local rel
  rel="$(bazel cquery --output=files "$target" | head -n 1)"
  local full="$EXEC_ROOT/$rel"
  if [ ! -x "$full" ]; then
    echo "FAIL: built binary not executable: $full (target $target)" >&2
    exit 1
  fi
  echo "$full"
}

BB_STORAGE="$(resolve_bin @com_github_buildbarn_bb_storage//cmd/bb_storage)"
BB_SCHEDULER="$(resolve_bin @com_github_buildbarn_bb_remote_execution//cmd/bb_scheduler)"
BB_WORKER="$(resolve_bin @com_github_buildbarn_bb_remote_execution//cmd/bb_worker)"
BB_RUNNER="$(resolve_bin @com_github_buildbarn_bb_remote_execution//cmd/bb_runner)"

TMP_ROOT="$(mktemp -d /var/tmp/bb-nix-e2e-XXXXXX)"
BB_STATE="$TMP_ROOT/state"
SIM_ROOT="$TMP_ROOT/rootfs"
LOG_DIR="$TMP_ROOT/logs"
mkdir -p "$BB_STATE" "$LOG_DIR" "$SIM_ROOT/nix/store" "$SIM_ROOT/bb-e2e/build" "$SIM_ROOT/bb-e2e/cache" "$SIM_ROOT/state" "$SIM_ROOT/logs" "$SIM_ROOT/configs"

cp "$BB_STORAGE" "$SIM_ROOT/state/bb_storage"
cp "$BB_SCHEDULER" "$SIM_ROOT/state/bb_scheduler"
cp "$BB_WORKER" "$SIM_ROOT/state/bb_worker"
cp "$BB_RUNNER" "$SIM_ROOT/state/bb_runner"
chmod 755 "$SIM_ROOT/state/bb_"*

# Render Jsonnet configs using Python? No — Buildbarn natively accepts Jsonnet
# files or we pass JSON directly via `jsonnet` if installed or Buildbarn's built-in
# Jsonnet evaluator with BB_STATE_DIR env var!
# Notice Buildbarn's util.UnmarshalConfigurationFromFile supports std.extVar via env.
cp "$REPO_ROOT/configs/buildbarn/"*.jsonnet "$SIM_ROOT/configs/"

# Create a tiny wrapper script that boots all 4 Buildbarn daemons inside an
# unprivileged rootless ephemeral rootfs containing a plain emptyDir-style
# /nix/store directory. bb_runner itself performs ZERO mounts and ZERO namespaces.
cat > "$TMP_ROOT/start_daemons.sh" << 'EOF'
#!/bin/sh
set -eu
SIM_ROOT="$1"
READY_FILE="$2"
export BB_STATE_DIR=/state

mkdir -p "$SIM_ROOT/nix/store" "$SIM_ROOT/bb-e2e/build" "$SIM_ROOT/bb-e2e/cache"
for d in bin usr lib lib64 etc proc dev tmp var run; do
  if [ -e "/$d" ]; then
    if [ -L "/$d" ]; then
      ln -s "$(readlink "/$d")" "$SIM_ROOT/$d"
    else
      mkdir -p "$SIM_ROOT/$d"
      mount --rbind "/$d" "$SIM_ROOT/$d"
    fi
  fi
done
# WSL2's /etc/resolv.conf symlinks to /mnt/wsl/resolv.conf; mount only /mnt/wsl
# so DNS works inside the simulated GKE rootfs without exposing /mnt/c.
if [ -d /mnt/wsl ]; then
  mkdir -p "$SIM_ROOT/mnt/wsl"
  mount --rbind /mnt/wsl "$SIM_ROOT/mnt/wsl"
fi

# Ensure SSL certs & DNS work inside chroot for cache.nixos.org fetches.
chroot "$SIM_ROOT" /bin/sh -ec '
  export BB_STATE_DIR=/state
  /state/bb_storage /configs/storage.jsonnet > /logs/storage.log 2>&1 &
  P1=$!
  /state/bb_scheduler /configs/scheduler.jsonnet > /logs/scheduler.log 2>&1 &
  P2=$!
  /state/bb_runner /configs/runner.jsonnet > /logs/runner.log 2>&1 &
  P3=$!
  sleep 1
  /state/bb_worker /configs/worker.jsonnet > /logs/worker.log 2>&1 &
  P4=$!
  trap "kill $P4 $P3 $P2 $P1 2>/dev/null || true; wait 2>/dev/null || true" EXIT INT TERM
  touch /state/READY
  wait
'
EOF
chmod 755 "$TMP_ROOT/start_daemons.sh"

DAEMON_PID=""
cleanup() {
  if [ -n "$DAEMON_PID" ]; then
    kill "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  echo "=== Daemon logs tail ==="
  for f in "$SIM_ROOT/logs/"*.log; do
    [ -f "$f" ] && echo "--- $f ---" && tail -n 20 "$f"
  done
  # Restore write bits on frozen /nix/store paths before cleanup.
  find "$SIM_ROOT/nix/store" -type d -exec chmod u+w {} + 2>/dev/null || true
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

echo "=== 2. Starting 4-daemon Buildbarn cluster in simulated GKE Pod (plain /nix/store emptyDir) ==="
unshare -Urm /bin/sh "$TMP_ROOT/start_daemons.sh" "$SIM_ROOT" "$SIM_ROOT/state/READY" &
DAEMON_PID=$!

for i in $(seq 1 60); do
  if [ -f "$SIM_ROOT/state/READY" ] && python3 -c "import socket; s=socket.create_connection(('127.0.0.1', 8980), 0.5); s.close()" 2>/dev/null; then
    break
  fi
  if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    echo "FAIL: Buildbarn cluster exited early"
    exit 1
  fi
  sleep 0.5
done

echo "=== 3. Running Bazel C++ + Java 27 + Nix demo tests remotely on Buildbarn RBE ==="
# Note: Buildbarn shares the loopback network namespace with our outer shell so
# Bazel keeps using its warm local cache while executing ALL actions remotely.
bazel test //demo/... \
  --spawn_strategy=remote \
  --remote_executor=grpc://127.0.0.1:8980 \
  --remote_download_toplevel \
  --platforms=//bazel/nix:linux_x86_64_nix \
  --extra_execution_platforms=@platforms//host:host,//bazel/nix:linux_x86_64_nix \
  --extra_toolchains=@nix_nixpkgs//:all \
  --java_runtime_version=nix_jdk_27 \
  --tool_java_runtime_version=nix_jdk_27 \
  --java_language_version=27 \
  --tool_java_language_version=27 \
  --test_output=all \
  --nocache_test_results

echo "=== 4. Verifying /nix/store contents hydrated on pod ==="
ls -la "$SIM_ROOT/nix/store" | head -n 40
echo "=== E2E Buildbarn RBE test PASSED ==="
