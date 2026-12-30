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
wait_pg(){
 for _ in {1..60}; do
  if docker exec dm-pg pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; then return 0; fi
  sleep 1
 done
 docker logs dm-pg
 return 1
}
sql(){ docker exec dm-pg psql -U postgres -v ON_ERROR_STOP=1 -Atc "$1"; }
case ${1:-} in
 source)
  mkdir /opt/dm-test-bind
  echo bind > /opt/dm-test-bind/marker
  docker run -d --name 1Panel-dm-ignore busybox:1.37 sleep 86400
  docker run -d --name dm-example --label com.docker.compose.project=dmtest \
    -v dm-test-vol:/vol -v /opt/dm-test-bind:/external busybox:1.37 \
    sh -c 'trap "exit 0" TERM; while true; do sleep 1; done'
  docker exec dm-example sh -c 'echo vol >/vol/check; echo layer >/check; echo modified >/etc/passwd.test'
  docker run -d --name dm-pg --network none -e POSTGRES_PASSWORD=disposable-ci-only \
    -v dm-pg-data:/var/lib/postgresql/data postgres:16
  wait_pg
  sql "CREATE TABLE probe (value text); INSERT INTO probe VALUES ('before');"
  docker exec dm-pg chmod 0755 /run/postgresql
  docker diff dm-pg | grep -Fx 'C /run/postgresql'
  $d scan --json >/root/dm-scan.json
  $d plan dm-example dm-pg >/root/dm-test-plan.json
  jq -e 'any(.[];.name=="1Panel-dm-ignore" and .default==false) and any(.[];.name=="dm-example" and .default)' /root/dm-scan.json
  jq -e '[.selected[].name]==["dm-example","dm-pg"]' /root/dm-test-plan.json
  $d backup /root/dm-test-plan.json /root/test.tar.zst <<<$'YES\n1'
  [[ $(docker inspect -f '{{.State.Running}}' dm-example) == true ]]
  wait_pg
  sql "INSERT INTO probe VALUES ('after');"
  docker exec dm-example sh -c 'echo final >/vol/after-restart'
  $d backup /root/dm-test-plan.json /root/dm-test.tar.zst <<<$'YES\n'
  [[ $(docker inspect -f '{{.State.Running}}' dm-example) == false ]]
  [[ $(docker inspect -f '{{.State.Running}}' 1Panel-dm-ignore) == true ]]
  ;;
 target)
  tar --zstd -tf /root/dm-test.tar.zst > /root/archive-list
  if grep -Eq 'images.tar|snapshots' /root/archive-list; then exit 1; fi
  tar --zstd -xOf /root/dm-test.tar.zst references > /root/references
  while read -r id image digest; do
  [[ $digest == *@sha256:* ]]
  if docker image inspect "$image" >/dev/null 2>&1; then exit 1; fi
  done < /root/references
  head -c 1024 /root/dm-test.tar.zst >/root/truncated.tar.zst
  if $d restore /root/truncated.tar.zst <<<YES; then exit 1; fi
  [[ ! -e /opt/dm-test-bind ]]
  if docker volume inspect dm-test-vol >/dev/null 2>&1; then exit 1; fi
  $d preview /root/dm-test.tar.zst
  $d restore /root/dm-test.tar.zst <<<YES
  wait_pg
  [[ $(sql "SELECT string_agg(value, ',' ORDER BY value) FROM probe") == after,before ]]
  echo "PostgreSQL rows verified"
  for name in dm-example dm-pg; do
   image=$(docker inspect -f '{{.Image}}' "$name")
   grep -F " $image " /root/references
  done
  docker exec dm-example sh -ec 'test "$(cat /etc/passwd.test)" = modified; test "$(cat /vol/after-restart)" = final; test "$(cat /vol/check)" = vol; test "$(cat /check)" = layer; test "$(cat /external/marker)" = bind'
  ;;
 *) exit 2;;
esac
echo PASS
