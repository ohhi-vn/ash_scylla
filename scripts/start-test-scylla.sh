#!/usr/bin/env bash
# Start local ScyllaDB instances for the test suite and wait until they
# actually serve CQL.
#
# Two instances are started because the suite exercises an application with
# more than one repository:
#
#   127.0.0.1:9042  AshScylla.TestRepo
#   127.0.0.1:9052  AshScylla.SecondTestRepo
#
# The ports can be changed with SCYLLA_PRIMARY_PORT / SCYLLA_SECONDARY_PORT.
# If another project on the machine already runs a ScyllaDB on 9042, use
# different ports and point the suite at them:
#
#   SCYLLA_PRIMARY_PORT=9062 SCYLLA_SECONDARY_PORT=9063 \
#     ./scripts/start-test-scylla.sh
#   SCYLLA_HOST=127.0.0.1 SCYLLA_PORT=9062 \
#     ASH_SCYLLA_TEST_NODES=127.0.0.1:9062,127.0.0.1:9063 \
#     mix test.integration
#
# Waiting on the TCP port is not enough: the container's supervisor accepts
# connections while ScyllaDB itself is still starting (or has already given
# up because it could not allocate memory), so readiness is checked with an
# actual CQL query.
set -euo pipefail

IMAGE="${SCYLLA_IMAGE:-docker.io/scylladb/scylla:latest}"
WAIT_SECONDS="${SCYLLA_WAIT_SECONDS:-180}"
PRIMARY_PORT="${SCYLLA_PRIMARY_PORT:-9042}"
SECONDARY_PORT="${SCYLLA_SECONDARY_PORT:-9052}"

start_instance() {
  local port="$1"

  # The name carries the port so that two checkouts on the same machine (or
  # two runs on different ports) do not remove each other's containers.
  local name="ash_scylla_test_${port}"

  podman rm -f "$name" >/dev/null 2>&1 || true

  podman run -d --name "$name" -p "${port}:9042" "$IMAGE" \
    --smp 1 --memory 1G --developer-mode 1 --overprovisioned 1 >/dev/null

  echo "started $name on 127.0.0.1:${port}"
}

wait_ready() {
  local name="$1" port="$2" deadline=$((SECONDS + WAIT_SECONDS))

  while [ "$SECONDS" -lt "$deadline" ]; do
    if podman exec "$name" cqlsh -e "SELECT now() FROM system.local" >/dev/null 2>&1; then
      echo "$name is serving CQL on 127.0.0.1:${port}"
      return 0
    fi
    sleep 3
  done

  echo "ERROR: $name did not serve CQL within ${WAIT_SECONDS}s" >&2
  podman logs --tail 20 "$name" >&2 || true
  return 1
}

start_instance "$PRIMARY_PORT"
start_instance "$SECONDARY_PORT"

wait_ready "ash_scylla_test_${PRIMARY_PORT}" "$PRIMARY_PORT"
wait_ready "ash_scylla_test_${SECONDARY_PORT}" "$SECONDARY_PORT"
