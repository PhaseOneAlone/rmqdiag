#!/usr/bin/env bash
# Runs the whole release check on a machine with docker: the asset checks on the host, then the
# end-to-end checks with the Linux binaries inside an Ubuntu container next to a RabbitMQ container.
#   tests/local-docker.sh DIST_DIR TAG
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dist="$(cd "${1:?usage: local-docker.sh DIST_DIR TAG}" && pwd)"
tag="${2:?usage: local-docker.sh DIST_DIR TAG}"
ver="${tag#v}"
image="${RMQ_IMAGE:-rabbitmq:4.2-management}"
suffix="$$"
net="rmqdiag-e2e-net-$suffix"
broker="rmqdiag-e2e-rmq-$suffix"
# The extracted binaries are mounted into a container: keep them where Colima and Docker Desktop share files.
work="$(mktemp -d "$HOME/.rmqdiag-local.XXXXXX")"

cleanup() {
  docker rm -fv "$broker" >/dev/null 2>&1
  docker network rm "$net" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

echo "######## asset checks"
bash "$here/verify-assets.sh" "$dist" "$tag" || exit 1

case "$(docker info --format '{{.Architecture}}')" in
  aarch64 | arm64) arch=arm64 ;;
  *) arch=amd64 ;;
esac
tar -xzf "$dist/rmqdiag_${ver}_linux_${arch}.tar.gz" -C "$work"
bins="$work/rmqdiag_${ver}_linux_${arch}"

echo
echo "######## end-to-end checks with the linux/$arch binaries"
user="rmqdiag-ci"
pass="$(python3 -I -c 'import secrets; print(secrets.token_hex(12))')"
docker network create "$net" >/dev/null || exit 2
docker run -d --name "$broker" --network "$net" -e RABBITMQ_DEFAULT_USER="$user" -e RABBITMQ_DEFAULT_PASS="$pass" "$image" >/dev/null || exit 2
# The route of a message follows shovels, federation and a hash exchange: their plugins are enabled once the node runs.
# The image now and then stops at the first start because it cannot read the Erlang cookie: starting it again works.
plugins_on=0
for _ in $(seq 1 60); do
  if docker exec "$broker" rabbitmq-diagnostics -q check_running >/dev/null 2>&1; then
    docker exec "$broker" rabbitmq-plugins enable rabbitmq_shovel rabbitmq_shovel_management rabbitmq_federation \
      rabbitmq_federation_management rabbitmq_consistent_hash_exchange >/dev/null 2>&1 && { plugins_on=1; break; }
  fi
  [ "$(docker inspect -f '{{.State.Running}}' "$broker")" = true ] || docker start "$broker" >/dev/null
  sleep 3
done
[ "$plugins_on" = 1 ] || { echo "could not enable the plugins of the broker" >&2; exit 2; }
# Stuck dead letters are sent again after 3 minutes by default: too long for a check.
docker exec "$broker" rabbitmqctl -q eval 'application:set_env(rabbit, dead_letter_worker_publisher_confirm_timeout, 10000).' >/dev/null || exit 2

docker run --rm --network "$net" \
  -v "$here:/tests:ro" -v "$bins:/bin-dir:ro" \
  -e RMQ_EXTERNAL=1 -e RMQ_MGMT_URL="http://$broker:15672" -e RMQ_AMQP_ADDR="amqp://$broker:5672" -e RMQ_PROMETHEUS_URL="http://$broker:15692" \
  -e RMQ_USER="$user" -e RMQ_PASSWORD="$pass" \
  ubuntu:24.04 bash -c 'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 curl procps stress-ng >/dev/null && bash /tests/e2e.sh /bin-dir'
