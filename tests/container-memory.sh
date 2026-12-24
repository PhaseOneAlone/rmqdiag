#!/usr/bin/env bash
# A node in a container with a memory limit counts its watermark from the memory of the host: the memory alarm comes
# after the kernel has killed the node. Started by local-docker-cluster.sh, which has given the container the limit.
#   tests/container-memory.sh BIN_DIR
# Needs: RMQ_AGENT_URL of the agent in that container, LIMITED_NODE, RMQDIAG_TOKEN.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"
bin="$(cd "${1:?usage: container-memory.sh BIN_DIR}" && pwd)"
version="$("$bin/rmqdiag" version | awk '{print $2}')"
if [ "$(printf '%s\n0.10.0\n' "${version%-dev}" | sort -V | head -1)" != 0.10.0 ]; then
  skip "the memory limit of the container (from 0.10.0)"
  exit 0
fi
out="$("$bin/rmqdiag" analyze --agent "${RMQ_AGENT_URL:?RMQ_AGENT_URL}" --format json)"
found="$(python3 -I -c 'import json,sys; print([(f["subject"], f["evidence"][1]["value"]) for f in json.load(sys.stdin) if f["rule_id"] == "memory-cgroup"])' <<<"$out")"
expect_eq "the watermark above the memory limit of the container is found" "$found" "[('${LIMITED_NODE:?LIMITED_NODE}', '2.0 GiB')]"
finish
