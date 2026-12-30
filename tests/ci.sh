#!/usr/bin/env bash
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
sudo apt-get update -qq
sudo apt-get install -y openssh-server rsync jq
docker version
chmod +x docker-migrate.sh
work=$(mktemp -d "$HOME/dm-ci.XXXXXXXX")
trap 'if [[ -f $work/pid ]]; then sudo kill "$(cat "$work/pid")" || :; fi; rm -rf "$work"' EXIT
ssh-keygen -q -t ed25519 -N '' -f "$work/client"
ssh-keygen -q -t ed25519 -N '' -f "$work/server"
echo "[127.0.0.1]:22227 $(cat "$work/server.pub")" > "$work/hosts"
cat > "$work/sshd" <<CONF
ListenAddress 127.0.0.1
Port 22227
HostKey $work/server
AuthorizedKeysFile $work/client.pub
PidFile $work/pid
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
PermitRootLogin no
AllowUsers $(id -un)
DisableForwarding yes
CONF
sudo mkdir -p /run/sshd
sudo /usr/sbin/sshd -f "$work/sshd"
cat > "$work/ssh" <<'WRAP'
#!/bin/bash
dir=$(dirname "$0")
exec /usr/bin/ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -i "$dir/client" -o UserKnownHostsFile="$dir/hosts" "$@"
WRAP
chmod +x "$work/ssh"
export PATH="$work:$PATH"
remote="$(id -un)@127.0.0.1:$work/relay"
ssh -p 22227 -o StrictHostKeyChecking=yes "${remote%%:*}" 'rsync --version | head -1'
case $1 in
 source)
  sudo env DISPOSABLE_HOST=YES bash tests/live.sh source <<<YES
  sudo cp -a /root/dm-test "$work/backup"
  sudo chown -R "$(id -u):$(id -g)" "$work/backup"
  echo "digest=$(sha256sum "$work/backup/SHA256SUMS" | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
  ./docker-migrate.sh push "$work/backup" "$remote" 22227
  truncate -s 512 "$work/relay/images.tar"
  ./docker-migrate.sh push "$work/backup" "$remote" 22227
  tar -C "$work" -cf relay.tar relay
  ;;
 target)
  tar -C "$work" -xf relay.tar
  ./docker-migrate.sh pull "$work/download" "$remote" 22227
  echo "$EXPECTED  $work/download/SHA256SUMS" | sha256sum -c -
  sudo cp -a "$work/download" /root/dm-test
  sudo env DISPOSABLE_HOST=YES bash tests/live.sh target <<<YES
  ! docker container inspect 1Panel-dm-ignore >/dev/null 2>&1 || exit 1
  ;;
 *) exit 2;;
esac
