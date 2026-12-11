#!/bin/sh
set -eu

export DEBIAN_FRONTEND=noninteractive

PINNED_SYSBOX_VERSION="0.7.2"
SYSBOX_VERSION="${SYSBOX_VERSION:-$PINNED_SYSBOX_VERSION}"

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

if [ "$(id -u)" -ne 0 ]; then
  echo "Error: run this script as root (e.g. curl -fsSL https://get.easypanel.io/install-sysbox.sh | sudo sh)" >&2
  exit 1
fi

if [ "$(uname -s)" != "Linux" ]; then
  echo "Error: Sysbox can only be installed on a Linux server" >&2
  exit 1
fi

if [ -f /.dockerenv ]; then
  echo "Error: running inside a container is not supported" >&2
  exit 1
fi

if ! command_exists apt-get; then
  echo "Error: Sysbox installation requires Ubuntu or Debian (apt-get not found)" >&2
  exit 1
fi

case "$(uname -m)" in
  x86_64|amd64)
    arch="amd64"
    pinned_sha256="50cde0e1124c2f028792ca66ab6b3949730ec38768dca1ef93d669802275ddd9"
    ;;
  aarch64|arm64)
    arch="arm64"
    pinned_sha256="b565c1ae4fbd4df4892e771edf121e4308db5b4699402b45768d00cda52ea2e9"
    ;;
  *)
    echo "Error: unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac

for cmd in curl sha256sum docker dockerd; do
  if ! command_exists "$cmd"; then
    echo "Error: $cmd is required" >&2
    exit 1
  fi
done

if ! docker info >/dev/null 2>&1; then
  echo "Error: Docker daemon is not running" >&2
  exit 1
fi

if ps -o args= -C dockerd | grep -qE -- '(^|[[:space:]])--(bip|default-address-pool)([=[:space:]]|$)'; then
  echo "Error: dockerd uses --bip or --default-address-pool CLI flags; configure /etc/docker/daemon.json manually before installing Sysbox." >&2
  exit 1
fi

temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/easypanel-sysbox.XXXXXX")"
daemon_json_existed=0
daemon_json_modified=0
install_succeeded=0

cleanup() {
  rm -f /etc/docker/daemon.json.new || true
  if [ "$install_succeeded" -eq 0 ] && [ "$daemon_json_modified" -eq 1 ]; then
    echo "Restoring original /etc/docker/daemon.json..." >&2
    if [ "$daemon_json_existed" -eq 1 ]; then
      cp -p "${temp_dir}/daemon.json.orig" /etc/docker/daemon.json || true
    else
      rm -f /etc/docker/daemon.json || true
    fi
  fi
  rm -rf "$temp_dir"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

deb="sysbox-ce_${SYSBOX_VERSION}.linux_${arch}.deb"
url="https://github.com/nestybox/sysbox/releases/download/v${SYSBOX_VERSION}/${deb}"

echo "Downloading Sysbox ${SYSBOX_VERSION} (${arch})..."
curl -fsSL "$url" -o "${temp_dir}/${deb}"

if [ "$SYSBOX_VERSION" = "$PINNED_SYSBOX_VERSION" ]; then
  echo "Verifying checksum..."
  printf '%s  %s\n' "$pinned_sha256" "$deb" >"${temp_dir}/${deb}.sha256"
  (cd "$temp_dir" && sha256sum -c "${deb}.sha256")
fi

echo "Updating apt package lists..."
apt-get update -qq

if ! command_exists jq; then
  echo "Installing jq..."
  apt-get install -y jq
fi

# Read the live IPv4 docker0 subnet so we never force docker0 onto an overlapping range on
# the next Docker restart.
current_bip="$(docker network inspect bridge 2>/dev/null | jq -r '[.[0].IPAM.Config[] | select(.Gateway and .Subnet and (.Subnet | test(":") | not))][0] | select(. != null) | "\(.Gateway)/\(.Subnet | split("/")[1])"' || true)"
if [ -z "$current_bip" ]; then
  current_bip="172.17.0.1/16"
fi

# Docker's built-in address pools, written out. The Sysbox installer wants "bip" and
# "default-address-pools" in daemon.json; when they are missing it insists on restarting
# Docker, and refuses to do that while any container exists, which on an Easypanel server
# is always. With the two keys present (existing values win) it only reloads Docker, so
# nothing restarts, and these defaults change nothing about how Docker hands out networks.
mkdir -p /etc/docker
if [ -f /etc/docker/daemon.json ]; then
  daemon_json_existed=1
  cp -p /etc/docker/daemon.json "${temp_dir}/daemon.json.orig"
  if [ ! -e /etc/docker/daemon.json.bak ]; then
    cp -p /etc/docker/daemon.json /etc/docker/daemon.json.bak
  fi
fi

if [ -s /etc/docker/daemon.json ]; then
  source_json="/etc/docker/daemon.json"
else
  printf '{}\n' >"${temp_dir}/empty.json"
  source_json="${temp_dir}/empty.json"
fi

jq --indent 4 --arg bip "$current_bip" \
  '{bip: $bip, "default-address-pools": [{"base":"172.17.0.0/16","size":16},{"base":"172.18.0.0/16","size":16},{"base":"172.19.0.0/16","size":16},{"base":"172.20.0.0/14","size":16},{"base":"172.24.0.0/14","size":16},{"base":"172.28.0.0/14","size":16},{"base":"192.168.0.0/16","size":20}]} + .' \
  "$source_json" >/etc/docker/daemon.json.new

if ! dockerd --validate --config-file /etc/docker/daemon.json.new; then
  rm -f /etc/docker/daemon.json.new
  echo "Error: generated /etc/docker/daemon.json failed validation; original file left untouched" >&2
  exit 1
fi

daemon_json_modified=1
mv /etc/docker/daemon.json.new /etc/docker/daemon.json

echo "Installing Sysbox..."
apt-get install -y "${temp_dir}/${deb}"

echo "Waiting for Docker to register sysbox-runc..."
registered=0
runtimes=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  runtimes="$(docker info --format '{{range $name, $_ := .Runtimes}}{{$name}} {{end}}' 2>/dev/null || true)"
  case " ${runtimes} " in
    *" sysbox-runc "*)
      registered=1
      break
      ;;
  esac
  sleep 1
done

if [ "$registered" -ne 1 ]; then
  echo "Error: sysbox-runc runtime did not register with Docker" >&2
  exit 1
fi

install_succeeded=1
echo "Installed Docker runtimes: ${runtimes}"
