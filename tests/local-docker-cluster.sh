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
  docker rm -f "$runner" "${nodes[@]}" >/dev/null 2>&1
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
# because it cannot read it: starting it again works.
for n in "${nodes[@]}"; do
  up=0
  for _ in $(seq 1 60); do
    if docker exec "$n" rabbitmq-diagnostics -q ping >/dev/null 2>&1; then up=1; break; fi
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
echo "######## one node is stopped"
docker stop "${nodes[2]}" >/dev/null || exit 2
docker exec -e STOPPED_NODE="rabbit@${nodes[2]}" "$runner" bash /tests/cluster-e2e.sh /bin-dir down || status=1
exit "$status"
