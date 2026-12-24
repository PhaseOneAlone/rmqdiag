#!/usr/bin/env bash
# The checks that need a cluster: three RabbitMQ containers, and the Linux binaries in a fourth one.
# The rolling restart of the upgrade guide needs agents next to the brokers, so the binaries are in the
# broker containers too and an agent runs in each of them for that part.
#   tests/local-docker-cluster.sh DIST_DIR TAG
#   RMQ_IMAGE   image of the brokers (default rabbitmq:4.2-management)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dist="$(cd "${1:?usage: local-docker-cluster.sh DIST_DIR TAG}" && pwd)"
tag="${2:?usage: local-docker-cluster.sh DIST_DIR TAG}"
ver="${tag#v}"
image="${RMQ_IMAGE:-rabbitmq:4.2-management}"
suffix="$$"
net="rmqdiag-cl-net-$suffix"
runner="rmqdiag-cl-runner-$suffix"
nodes=("rmqcl-$suffix-a" "rmqcl-$suffix-b" "rmqcl-$suffix-c")
work="$(mktemp -d "$HOME/.rmqdiag-local.XXXXXX")"

cleanup() {
  docker rm -fv "$runner" "${nodes[@]}" >/dev/null 2>&1
  docker network rm "$net" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

case "$(docker info --format '{{.Architecture}}')" in
  aarch64 | arm64) arch=arm64 ;;
  *) arch=amd64 ;;
esac
tar -xzf "$dist/rmqdiag_${ver}_linux_${arch}.tar.gz" -C "$work"
bins="$work/rmqdiag_${ver}_linux_${arch}"

rand() { python3 -I -c 'import secrets; print(secrets.token_hex(12))'; }
user="rmqdiag-ci"
pass="$(rand)"
cookie="$(rand)"
agent_token="$(rand)"

echo "######## a cluster of three nodes ($image)"
docker network create "$net" >/dev/null || exit 2
for n in "${nodes[@]}"; do
  docker run -d --name "$n" --hostname "$n" --network "$net" -v "$bins:/bin-dir:ro" -e RABBITMQ_ERLANG_COOKIE="$cookie" \
    -e RABBITMQ_DEFAULT_USER="$user" -e RABBITMQ_DEFAULT_PASS="$pass" "$image" >/dev/null || exit 2
done
# The image writes the Erlang cookie from the environment, and now and then a node stops at the first start
# because it cannot read it: starting it again works. A ping answers before the app is up, so wait for the app.
for n in "${nodes[@]}"; do
  up=0
  for _ in $(seq 1 60); do
    if docker exec "$n" rabbitmq-diagnostics -q check_running >/dev/null 2>&1; then up=1; break; fi
    [ "$(docker inspect -f '{{.State.Running}}' "$n")" = true ] || docker start "$n" >/dev/null
    sleep 3
  done
  [ "$up" = 1 ] || { echo "$n did not start" >&2; exit 2; }
done
for n in "${nodes[@]:1}"; do
  docker exec "$n" rabbitmqctl stop_app >/dev/null || exit 2
  docker exec "$n" rabbitmqctl join_cluster "rabbit@${nodes[0]}" >/dev/null || exit 2
  docker exec "$n" rabbitmqctl start_app >/dev/null || exit 2
done
docker exec "${nodes[0]}" rabbitmqctl cluster_status | grep -A5 'Running Nodes'
# Federation between two virtual hosts of the cluster is part of the checks.
for n in "${nodes[@]}"; do
  docker exec "$n" rabbitmq-plugins enable rabbitmq_federation rabbitmq_federation_management >/dev/null 2>&1 || { echo "could not enable federation on $n" >&2; exit 2; }
done

docker run -d --name "$runner" --network "$net" -v "$here:/tests:ro" -v "$bins:/bin-dir:ro" \
  -e RMQ_USER="$user" -e RMQ_PASSWORD="$pass" \
  -e RMQ_CLUSTER_MGMT_URLS="http://${nodes[0]}:15672 http://${nodes[1]}:15672 http://${nodes[2]}:15672" \
  ubuntu:24.04 sleep infinity >/dev/null || exit 2
docker exec "$runner" bash -c 'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 curl >/dev/null' || exit 2

status=0
echo
echo "######## the cluster is up"
docker exec "$runner" bash /tests/cluster-e2e.sh /bin-dir up || status=1
echo
echo "######## the nodes are restarted one by one, as in the upgrade guide"
agent_urls=""
for n in "${nodes[@]}"; do
  docker exec -d -e RMQDIAG_TOKEN="$agent_token" -e RMQDIAG_MGMT_USER="$user" -e RMQDIAG_MGMT_PASSWORD="$pass" "$n" \
    sh -c "/bin-dir/rmqdiag-agent --listen 0.0.0.0:9419 --mgmt-url http://127.0.0.1:15672 --allow-actions --dr-mode --dr-host-pattern '^$n\$' >/tmp/agent.log 2>&1" || exit 2
  agent_urls="$agent_urls http://$n:9419"
done
for n in "${nodes[@]}"; do
  ok=0
  for _ in $(seq 1 50); do
    if docker exec "$runner" curl -fsS "http://$n:9419/healthz" >/dev/null 2>&1; then ok=1; break; fi
    sleep 0.3
  done
  [ "$ok" = 1 ] || { echo "the agent in $n did not start" >&2; exit 2; }
done
docker exec -e RMQDIAG_TOKEN="$agent_token" -e RMQ_AGENT_URLS="${agent_urls# }" "$runner" bash /tests/cluster-rolling.sh /bin-dir || status=1
echo
echo "######## real messages through the firehose of every node"
docker exec -e RMQDIAG_TOKEN="$agent_token" -e RMQ_AGENT_URLS="${agent_urls# }" "$runner" bash /tests/cluster-trace.sh /bin-dir || status=1
echo
echo "######## the container of one node gets a memory limit"
docker update --memory 2g --memory-swap 2g "${nodes[0]}" >/dev/null || exit 2
docker exec -e RMQDIAG_TOKEN="$agent_token" -e RMQ_AGENT_URL="http://${nodes[0]}:9419" -e LIMITED_NODE="rabbit@${nodes[0]}" \
  "$runner" bash /tests/container-memory.sh /bin-dir || status=1
echo
echo "######## one node is cut off from the others by the network"
ip_of() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }
# blackhole add|del: routes in the network namespace of the third node; the runner still reaches it.
blackhole() {
  docker run --rm --network "container:${nodes[2]}" --cap-add NET_ADMIN busybox:1.38 \
    sh -c "ip route $1 blackhole $(ip_of "${nodes[0]}")/32 && ip route $1 blackhole $(ip_of "${nodes[1]}")/32"
}
# together: 0 every node sees all three running and no partition, 2 all run but a partition is still reported, 1 otherwise.
together() {
  local rc=0
  for n in "${nodes[@]}"; do
    docker exec "$runner" curl -fsS -u "$user:$pass" "http://$n:15672/api/nodes?columns=name,running,partitions" 2>/dev/null |
      python3 -I -c 'import json,sys; ns = json.load(sys.stdin); sys.exit(1 if len(ns) != 3 or not all(x["running"] for x in ns) else 2 if any(x.get("partitions") for x in ns) else 0)'
    case $? in 0) ;; 2) rc=2 ;; *) return 1 ;; esac
  done
  return "$rc"
}
blackhole add || exit 2
docker exec -e SPLIT_NODE="rabbit@${nodes[2]}" "$runner" bash /tests/cluster-e2e.sh /bin-dir split || status=1
blackhole del || exit 2
# RabbitMQ 4.3 (Khepri) comes back together by itself. With Mnesia and the ignore strategy the partition stays
# until the cut-off node is restarted, as the documentation on partitions says.
healed=0
for _ in $(seq 1 40); do
  together
  case $? in 0) healed=1; break ;; 2) break ;; esac
  sleep 3
done
if [ "$healed" = 0 ]; then
  echo "the partition stays: restarting rabbit@${nodes[2]}"
  docker exec "${nodes[2]}" rabbitmqctl stop_app >/dev/null && docker exec "${nodes[2]}" rabbitmqctl start_app >/dev/null
  for _ in $(seq 1 40); do together && { healed=1; break; }; sleep 3; done
fi
[ "$healed" = 1 ] || { echo "the cluster did not come back together" >&2; exit 2; }
echo
echo "######## one node is stopped"
docker stop "${nodes[2]}" >/dev/null || exit 2
docker exec -e STOPPED_NODE="rabbit@${nodes[2]}" "$runner" bash /tests/cluster-e2e.sh /bin-dir down || status=1
exit "$status"
