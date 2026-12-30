#!/bin/bash
# Use ONLY on two disposable Docker hosts. Leaves all test resources for inspection.
set -euo pipefail
cd "$(dirname "$0")/.."
unset DOCKER_CONTEXT
export DOCKER_HOST=unix:///var/run/docker.sock
[[ ${DISPOSABLE_HOST:-} == YES && $EUID == 0 ]] || exit 2
isolated=$(mktemp -d)
install -m 700 docker-migrate.sh "$isolated/docker-migrate.sh"
cd "$isolated"
d=./docker-migrate.sh
case ${1:-} in
 source)
  mkdir /opt/dm-test-bind
  echo bind > /opt/dm-test-bind/marker
  docker run -d --name 1Panel-dm-ignore busybox:1.37 sleep 86400
  docker run -d --name dm-example --label com.docker.compose.project=dmtest \
    -v dm-test-vol:/vol -v /opt/dm-test-bind:/external busybox:1.37 \
    sh -c 'trap "exit 0" TERM; while true; do sleep 1; done'
  docker exec dm-example sh -c 'echo vol >/vol/check; echo layer >/check; echo modified >/etc/passwd.test'
  $d scan --json >/root/dm-scan.json
  $d plan dm-example >/root/dm-test-plan.json
  jq -e 'any(.[];.name=="1Panel-dm-ignore" and .default==false) and any(.[];.name=="dm-example" and .default)' /root/dm-scan.json
  jq -e '[.selected[].name]==["dm-example"]' /root/dm-test-plan.json
  $d backup /root/dm-test-plan.json /root/test.tar.zst <<<$'YES\n1'
  [[ $(docker inspect -f '{{.State.Running}}' dm-example) == true ]]
  docker exec dm-example sh -c 'echo final >/vol/after-restart'
  $d backup /root/dm-test-plan.json /root/dm-test.tar.zst <<<$'YES\n'
  [[ $(docker inspect -f '{{.State.Running}}' dm-example) == false ]]
  [[ $(docker inspect -f '{{.State.Running}}' 1Panel-dm-ignore) == true ]]
  ;;
 target)
  tar --zstd -tf /root/dm-test.tar.zst > /root/archive-list
  if grep -Eq 'images.tar|snapshots' /root/archive-list; then exit 1; fi
  tar --zstd -xOf /root/dm-test.tar.zst references > /root/references
  read -r id image digest < /root/references
  [[ $digest == *@sha256:* ]]
  if docker image inspect "$image" >/dev/null 2>&1; then exit 1; fi
  head -c 1024 /root/dm-test.tar.zst >/root/truncated.tar.zst
  if $d restore /root/truncated.tar.zst <<<YES; then exit 1; fi
  [[ ! -e /opt/dm-test-bind ]]
  if docker volume inspect dm-test-vol >/dev/null 2>&1; then exit 1; fi
  $d preview /root/dm-test.tar.zst
  $d restore /root/dm-test.tar.zst <<<YES
  [[ $(docker inspect -f '{{.Image}}' dm-example) == "$image" ]]
  docker exec dm-example sh -ec 'test "$(cat /etc/passwd.test)" = modified; test "$(cat /vol/after-restart)" = final; test "$(cat /vol/check)" = vol; test "$(cat /check)" = layer; test "$(cat /external/marker)" = bind'
  ;;
 *) exit 2;;
esac
echo PASS
