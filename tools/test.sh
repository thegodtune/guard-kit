#!/bin/bash
# Installs the kit in throwaway systemd containers and runs the self-test.
#   tools/test.sh VERSION SCENARIO     VERSION: 12|13|14
#   SCENARIO: static   - plain /etc/resolv.conf, online, no bundle
#             offline  - no network at all, packages from the bundle
#             nm       - NetworkManager manages DNS, online
# Needs dist/guard-kit-bundle-debianN-amd64.tar for "offline".
set -uo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = --clean ]; then
  # A test that locked a container's resolv.conf/hosts locks the host-side
  # file too, and Docker then can't delete the container: unlock first.
  for c in $(docker ps -a --format '{{.Names}}' | grep '^gk-'); do
    id=$(docker inspect -f '{{.Id}}' "$c")
    docker run --rm --privileged -v /var/lib/docker/containers:/c debian:trixie bash -c \
      "apt-get update -qq >/dev/null && apt-get install -y -qq e2fsprogs >/dev/null 2>&1; chattr -i /c/$id/resolv.conf /c/$id/hosts /c/$id/hostname 2>/dev/null; true"
    docker rm -f "$c" >/dev/null && echo "removed $c"
  done
  exit 0
fi
v=$1; sc=$2
case $v in 12) img=debian:bookworm ;; 13) img=debian:trixie ;; 14) img=debian:forky ;; esac
extra=""; [ "$sc" = nm ] && extra="network-manager"
tag="guard-kit-test:$v-$sc"; name="gk-$v-$sc"
docker build -q -t "$tag" - >/dev/null <<DOCKER
FROM $img
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends systemd systemd-sysv dbus ca-certificates curl $extra >/dev/null && rm -rf /var/lib/apt/lists/*
RUN useradd -m tester
# Test containers see a few host files; nsfw-guard must never scan the host.
RUN mkdir -p /etc/systemd/system/nsfw-guard.service.d && printf '[Service]\nExecStart=\nExecStart=/bin/sleep infinity\n' > /etc/systemd/system/nsfw-guard.service.d/test.conf
CMD ["/sbin/init"]
DOCKER
docker rm -f "$name" >/dev/null 2>&1
docker run -d --name "$name" --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
  --tmpfs /run --tmpfs /run/lock "$tag" >/dev/null
docker exec "$name" timeout 60 systemctl is-system-running --wait >/dev/null 2>&1 || true
tar -C "$KIT" --exclude=.git --exclude=dist --exclude=__pycache__ -cf - . | docker exec -i "$name" bash -c 'mkdir -p /kit && tar -C /kit -xf -'
args=(--yes)
if [ "$sc" = offline ]; then
  docker exec -i "$name" bash -c 'mkdir -p /usb/guard-kit-bundle-debian'"$v"'-amd64 && tar -C /usb/guard-kit-bundle-debian'"$v"'-amd64 -xf -' < "$KIT/dist/guard-kit-bundle-debian$v-amd64.tar"
  docker network disconnect bridge "$name"
  args+=(--bundle /usb)
fi
docker exec -e SUDO_USER=tester "$name" bash /kit/install.sh "${args[@]}"
rc=$?
echo "== installer exit code: $rc"
echo "$name left running for inspection; remove with: tools/test.sh --clean"
