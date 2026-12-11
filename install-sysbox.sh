#!/bin/sh
set -eu

export DEBIAN_FRONTEND=noninteractive

SYSBOX_VERSION="${SYSBOX_VERSION:-0.7.2}"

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
  x86_64|amd64) arch="amd64" ;;
  aarch64|arm64) arch="arm64" ;;
  *)
    echo "Error: unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac

for cmd in curl docker; do
  if ! command_exists "$cmd"; then
    echo "Error: $cmd is required" >&2
    exit 1
  fi
done

if ps -o args= -C dockerd | grep -qE -- '(^|[[:space:]])--(bip|default-address-pool)([=[:space:]]|$)'; then
  echo "Error: dockerd uses --bip or --default-address-pool CLI flags; configure /etc/docker/daemon.json manually before installing Sysbox." >&2
  exit 1
fi

temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/easypanel-sysbox.XXXXXX")"
trap 'rm -rf "$temp_dir"' EXIT INT TERM

deb="sysbox-ce_${SYSBOX_VERSION}.linux_${arch}.deb"
url="https://github.com/nestybox/sysbox/releases/download/v${SYSBOX_VERSION}/${deb}"

echo "Downloading Sysbox ${SYSBOX_VERSION} (${arch})..."
curl -fsSL "$url" -o "${temp_dir}/${deb}"

if ! command_exists jq; then
  echo "Installing jq..."
  apt-get update -qq
  apt-get install -y jq
fi

# Docker's built-in address pools, written out. The Sysbox installer wants "bip" and
# "default-address-pools" in daemon.json; when they are missing it insists on restarting
# Docker, and refuses to do that while any container exists, which on an Easypanel server
# is always. With the two keys present (existing values win) it only reloads Docker, so
# nothing restarts, and these defaults change nothing about how Docker hands out networks.
docker_network_defaults='{"bip":"172.17.0.1/16","default-address-pools":[{"base":"172.17.0.0/16","size":16},{"base":"172.18.0.0/16","size":16},{"base":"172.19.0.0/16","size":16},{"base":"172.20.0.0/14","size":16},{"base":"172.24.0.0/14","size":16},{"base":"172.28.0.0/14","size":16},{"base":"192.168.0.0/16","size":20}]}'

mkdir -p /etc/docker
if [ ! -s /etc/docker/daemon.json ]; then
  echo '{}' >/etc/docker/daemon.json
fi

cp /etc/docker/daemon.json /etc/docker/daemon.json.bak
jq --indent 4 "${docker_network_defaults} + ." /etc/docker/daemon.json.bak >/etc/docker/daemon.json.new

if ! dockerd --validate --config-file /etc/docker/daemon.json.new; then
  rm -f /etc/docker/daemon.json.new
  echo "Error: generated /etc/docker/daemon.json failed validation; original file left untouched" >&2
  exit 1
fi

mv /etc/docker/daemon.json.new /etc/docker/daemon.json

echo "Installing Sysbox..."
apt-get install -y "${temp_dir}/${deb}"

echo "Installed Docker runtimes: $(docker info --format '{{range $name, $_ := .Runtimes}}{{$name}} {{end}}')"
