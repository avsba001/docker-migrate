#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
home=$PWD
export t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
export PATH=$t:$PATH
cp docker-migrate.sh "$t"
cd "$t"
# Isolate lock and privilege check in the temporary copy only.
sed -i 's@/run/docker-migrate.lock@$t/lock@;s/((EUID==0))/true/;s/--same-owner/--no-same-owner/;s/--acls //' docker-migrate.sh
mkdir "data x"
echo test > "data x/check"
ln "data x/check" "data x/link"
ln -s check "data x/symlink"
jq -n --arg path "$t/data x" '
["1Panel-db","app","worker","zzz"]|map(. as $n|
{Id:$n,Image:"sha256:abc",Name:("/"+$n),State:{Status:(if $n=="worker" then "exited" else "running" end),Running:($n!="worker"),ExitCode:0},
Config:{Image:"img",Labels:(if ($n=="app" or $n=="worker") then {"com.docker.compose.project":"proj","com.docker.compose.service":$n} else {} end)},
NetworkSettings:{Networks:{bridge:{}}},HostConfig:{NetworkMode:"bridge",RestartPolicy:{Name:"no"},Binds:[$path+":/data"]},
Mounts:(if $n=="zzz" then [] else [{Type:"bind",Source:$path,Destination:"/data",RW:($n!="1Panel-db")}] end)})' > raw
cp raw original
cat > docker <<'MOCK'
#!/bin/bash
set -eu
echo "$*" >> "$t/log"
case "$1" in
 ps) [[ -f $t/target ]] || jq -r '.[].Id' "$t/raw";;
 container)
  shift 2
  if [[ $1 == -f ]]; then echo false; exit; fi
  [[ $1 != --size ]] || shift
  jq --args '[.[]|select(.Id as $id|$ARGS.positional|index($id))]' "$@" < "$t/raw";;
 stop) shift 3; for name; do jq --arg n "$name" 'map(if .Id==$n then .State.Status="exited"|.State.Running=false else . end)' "$t/raw" > "$t/b"; mv "$t/b" "$t/raw"; done;;
 diff) :;;
 image) [[ $2 == inspect ]] || exit 1; echo '[{"Id":"sha256:abc","RepoDigests":[]}]';;
 info) echo /var/lib/docker;;
 version) if [[ $* == *APIVersion* ]]; then echo "${MOCK_API:-1.48}"; else echo "${MOCK_ENGINE:-27.5.1 amd64}"; fi;;
 volume|network|update) :;;
 start) cp "$t/original" "$t/raw";;
 *) exit 1;;
esac
MOCK
cat > curl <<'MOCK'
#!/bin/bash
jq -e '.Image|startswith("sha256:")' >/dev/null || exit 1
echo '{"Id":"container"}'
MOCK
chmod +x docker curl
d=./docker-migrate.sh
$d scan --json | jq -e '[.[]|select(.default)|.name]==["app","worker"]'
printf 'q' | script -qec 'bash docker-migrate.sh backup' /dev/null >/dev/null
printf '\rYES\n' | script -qec './docker-migrate.sh select choice' /dev/null >/dev/null
printf 'a\rYES\n' | script -qec './docker-migrate.sh select all' /dev/null >/dev/null
jq -e '(.selected|length)==4' all
printf 'najp\rYES\n' | script -qec './docker-migrate.sh select group' /dev/null >/dev/null
jq -e '[.selected[].name]==["1Panel-db","zzz"]' group
printf 'ad\rYES\n' | script -qec './docker-migrate.sh select reset' /dev/null >/dev/null
cmp choice reset
jq -e '(.selected|length)==2 and (.shared|length)==2' choice
jq '.[0].Mounts[0].RW=true' original >raw
$d plan app > blocked
if $d backup blocked fail.tar.zst <<<YES; then exit 1; fi
! grep '^stop' log || exit 1
cp original raw
jq '.[1].Mounts += [{Type:"bind",Source:"/opt/extra",Destination:"/aaa",RW:false}]' original >raw
$d scan --json >scan1
jq '.[1].Mounts |= reverse' raw >swap; mv swap raw
$d scan --json >scan2; cmp scan1 scan2
cp original raw
$d backup choice "$t/archive.tar.zst" <<<YES
grep -x 'stop -t 120 app' log
[[ $(tar --zstd -xOf archive.tar.zst paths | wc -l) == 1 ]]
$d preview <<<1 >/dev/null
if $d backup choice archive.tar.zst <<<YES; then exit 1; fi
touch target
if $d restore archive.tar.zst <<<YES; then exit 1; fi
mv 'data x' old
if MOCK_ENGINE="28.3.3 arm64" $d restore archive.tar.zst <<<YES; then exit 1; fi
if MOCK_API=1.40 $d restore archive.tar.zst <<<YES; then exit 1; fi
[[ ! -e 'data x' ]]
MOCK_ENGINE="28.3.3 amd64" $d restore archive.tar.zst <<<YES
diff -r old 'data x'
[[ 'data x/link' -ef 'data x/check' && -L 'data x/symlink' ]]
grep -x 'start app' log
if grep -E '^(start|stop|update|commit).*1Panel|^start worker' log; then exit 1; fi
truncate -s 32 archive.tar.zst
if $d verify archive.tar.zst; then exit 1; fi
echo '{"Config":{},"Mounts":[{"Type":"volume","Destination":"/x","Name":"vol","RW":true}],"HostConfig":{"Binds":null}}' |
 jq -f "$home/create.jq" --arg image id | jq -e '.HostConfig.Binds==["vol:/x:rw,nocopy"]'
echo '{"selected":[{"id":"a","state":"running","name":"a","deps":["b"]},{"id":"b","name":"b","state":"running","deps":[]}]}' | jq -rf "$home/order.jq" > order
diff <(printf 'b\na\n') order
echo PASS
