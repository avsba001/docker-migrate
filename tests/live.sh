#!/bin/bash
# Use ONLY on two disposable Docker hosts. Leaves all test resources for inspection.
set -euo pipefail
cd "$(dirname "$0")/.."
unset DOCKER_CONTEXT
export DOCKER_HOST=unix:///var/run/docker.sock
[[ ${DISPOSABLE_HOST:-} == YES && $EUID == 0 ]] || exit 2
d=./docker-migrate.sh
case ${1:-} in
 source)
  mkdir /opt/dm-test-bind
  echo bind > /opt/dm-test-bind/marker
  docker run -d --name 1Panel-dm-ignore busybox:1.37 sleep 86400
  docker run -d --name dm-example --label com.docker.compose.project=dmtest \
    -v dm-test-vol:/vol -v /opt/dm-test-bind:/external busybox:1.37 \
    sh -c 'trap "exit 0" TERM; while true; do sleep 1; done'
  docker exec dm-example sh -c 'echo vol >/vol/check; echo layer >/check'
  $d scan --json | tee /root/dm-scan.json | jq --argjson names '["dm-example"]' -f plan.jq >/root/dm-test-plan.json
  jq -e 'any(.[];.name=="1Panel-dm-ignore" and .default==false) and any(.[];.name=="dm-example" and .default)' /root/dm-scan.json
  jq -e '[.selected[].name]==["dm-example"]' /root/dm-test-plan.json
  $d backup /root/dm-test-plan.json /root/dm-test
  [[ $(docker inspect -f '{{.State.Running}}' 1Panel-dm-ignore) == true ]]
  ;;
 target)
  $d restore /root/dm-test
  docker exec dm-example sh -ec 'test "$(cat /vol/check)" = vol; test "$(cat /check)" = layer; test "$(cat /external/marker)" = bind'
  ;;
 *) exit 2;;
esac
echo PASS
