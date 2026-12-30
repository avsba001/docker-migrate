#!/usr/bin/env bash
# Transport below is confined to disposable CI guests. No SSH in the migration tool.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
[[ $1:$2 == 12:13 || $1:$2 == 13:12 ]]
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends qemu-system-x86 qemu-utils cloud-image-utils
sudo test -c /dev/kvm
work=$(mktemp -d)
cp docker-migrate.sh tests/live.sh "$work/"
cd "$work"
ssh-keygen -q -t ed25519 -N '' -f ci_key
cat > user-data <<CLOUD
#cloud-config
users:
  - name: tester
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $(cat ci_key.pub)
CLOUD
cleanup(){
 if [[ -s vm.pid ]]; then sudo kill "$(sudo cat vm.pid)" || :; fi
}
trap cleanup EXIT
guest(){
 local release=$1 role=$2 suite engine image url
 case $release in
  12) suite=bookworm; engine=27.5.1;;
  13) suite=trixie; engine=28.3.3;;
 esac
 image="debian-$release-genericcloud-amd64.qcow2"
 url="https://cloud.debian.org/images/cloud/$suite/latest"
 curl -fsSL --retry 3 "$url/$image" -o "$image"
 curl -fsSL --retry 3 "$url/SHA512SUMS" | awk -v f="$image" '$2==f || $2=="*"f || $2=="./"f {print $1"  "f}' | sha512sum -c -
 qemu-img resize "$image" 14G
 echo "instance-id: dm-$release" >meta
 cloud-localds "seed-$release.img" user-data meta
 sudo qemu-system-x86_64 -enable-kvm -cpu host -m 3072 -smp 2 -daemonize -pidfile vm.pid \
  -display none -serial "file:boot-$release.log" -no-reboot \
  -drive "file=$image,format=qcow2,if=virtio" -drive "file=seed-$release.img,format=raw,if=virtio" \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:22$release-:22 -device virtio-net-pci,netdev=net0
 local opts=(-i ci_key -o ConnectTimeout=4 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=known-$release")
 local host=tester@127.0.0.1
 local remote=(ssh "${opts[@]}" -p "22$release" "$host")
 for i in {1..50}; do
  if "${remote[@]}" true 2>/dev/null; then break; fi
  sleep 3
 done
 "${remote[@]}" sudo cloud-init status --wait || { sudo tail -60 "boot-$release.log"; exit 1; }
 curl -fsSL --retry 3 "https://download.docker.com/linux/static/stable/x86_64/docker-$engine.tgz" -o docker.tgz
 scp "${opts[@]}" -P "22$release" docker.tgz docker-migrate.sh live.sh "$host:"
 "${remote[@]}" sudo bash -s -- "$release" "$engine" <<'SETUP'
set -euo pipefail
. /etc/os-release
[[ $ID == debian && $VERSION_ID == "$1" ]]
echo "$PRETTY_NAME $(uname -r)"
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=3 update -qq
apt-get -o Acquire::Retries=3 install -y --no-install-recommends jq curl ca-certificates zstd iptables procps
tar xzf docker.tgz -C /usr/local/bin --strip-components=1
mkdir -p tests
mv live.sh tests/
systemd-run --unit=dm-docker /usr/local/bin/dockerd
for n in {1..30}; do docker info >/dev/null 2>&1 && break; sleep 1; done
docker version || { journalctl -u dm-docker; exit 1; }
[[ $(docker version --format '{{.Server.Version}}') == "$2" ]]
SETUP
 if [[ $role == target ]]; then
  sha256sum -c digest
  scp "${opts[@]}" -P "22$release" dm-test.tar.zst "$host:"
  "${remote[@]}" sudo install -m 600 dm-test.tar.zst /root/dm-test.tar.zst
  "${remote[@]}" sha256sum -c - < digest
 fi
 "${remote[@]}" sudo env DISPOSABLE_HOST=YES bash tests/live.sh "$role"
 if [[ $role == source ]]; then
  "${remote[@]}" 'sudo cat /root/dm-test.tar.zst' >dm-test.tar.zst
  "${remote[@]}" 'sudo sha256sum /root/dm-test.tar.zst' | sed 's|/root/||' >digest
  sha256sum -c digest
 fi
 cleanup
 rm -f vm.pid
 sleep 2
}
guest "$1" source
guest "$2" target
