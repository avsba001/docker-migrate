#!/usr/bin/env bash
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
docker version
case $1 in
 source)
  sudo env DISPOSABLE_HOST=YES bash tests/live.sh source
  sudo install -o "$(id -un)" -m 600 /root/dm-test.tar.zst ./dm-test.tar.zst
  echo "digest=$(sha256sum dm-test.tar.zst | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
  ;;
 target)
  echo "$EXPECTED  dm-test.tar.zst" | sha256sum -c -
  sudo install -m 600 dm-test.tar.zst /root/dm-test.tar.zst
  sudo env DISPOSABLE_HOST=YES bash tests/live.sh target
  if docker inspect 1Panel-dm-ignore >/dev/null 2>&1; then exit 1; fi
  ;;
 *) exit 2;;
esac
