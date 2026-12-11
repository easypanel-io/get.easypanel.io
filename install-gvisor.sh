#!/bin/sh
set -eu

export DEBIAN_FRONTEND=noninteractive

PINNED_GVISOR_VERSION="20261207.3"
GVISOR_VERSION="${GVISOR_VERSION:-$PINNED_GVISOR_VERSION}"

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

if [ "$(id -u)" -ne 0 ]; then
  echo "Error: run this script as root (e.g. curl -fsSL https://get.easypanel.io/install-gvisor.sh | sudo sh)" >&2
  exit 1
fi

if [ "$(uname -s)" != "Linux" ]; then
  echo "Error: gVisor can only be installed on a Linux server" >&2
  exit 1
fi

if [ -f /.dockerenv ]; then
  echo "Error: running inside a container is not supported" >&2
  exit 1
fi

case "$(uname -m)" in
  x86_64|amd64)
    arch="x86_64"
    pinned_sha512="0cc9a088a613570655f801da5c6ca259d3c9581fa58bc2c52d50e058e5f50807e00a3ba3e5bdd9337e988363e569c8fe042256f220160c3d5a6bb81fd50a6f93"
    ;;
  aarch64|arm64)
    arch="aarch64"
    pinned_sha512="a64fec667245eaa6d656482fe2740d174ee525c3f8a49783d67f1e7ea4fa75f5dda7856cd7b7b09fd5e00b0ae567601adbba5f127d48af8adfeae48849257692"
    ;;
  *)
    echo "Error: unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac

for cmd in curl sha512sum tar docker dockerd systemctl; do
  if ! command_exists "$cmd"; then
    echo "Error: $cmd is required" >&2
    exit 1
  fi
done

if ! docker info >/dev/null 2>&1; then
  echo "Error: Docker daemon is not running" >&2
  exit 1
fi

if ! command_exists zstd; then
  if command_exists apt-get; then
    echo "Installing zstd..."
    apt-get update -qq
    apt-get install -y zstd
  else
    echo "Error: zstd is required to extract gVisor. Install zstd and re-run this script." >&2
    exit 1
  fi
fi

temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/easypanel-gvisor.XXXXXX")"
daemon_json_existed=0
daemon_json_modified=0
install_succeeded=0

cleanup() {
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

url="https://storage.googleapis.com/gvisor/releases/release/${GVISOR_VERSION}/${arch}"

echo "Downloading gVisor ${GVISOR_VERSION} (${arch})..."
curl -fsSL "${url}/gvisor.tar.zstd" -o "${temp_dir}/gvisor.tar.zstd"

echo "Verifying checksum..."
if [ "$GVISOR_VERSION" = "$PINNED_GVISOR_VERSION" ]; then
  printf '%s  gvisor.tar.zstd\n' "$pinned_sha512" >"${temp_dir}/gvisor.tar.zstd.sha512"
else
  curl -fsSL "${url}/gvisor.tar.zstd.sha512" -o "${temp_dir}/gvisor.tar.zstd.sha512"
fi
(cd "$temp_dir" && sha512sum -c gvisor.tar.zstd.sha512)

echo "Installing gVisor to /usr/local/bin..."
zstd -dc "${temp_dir}/gvisor.tar.zstd" | tar -xf - -C /usr/local/bin

if [ -f /etc/docker/daemon.json ]; then
  daemon_json_existed=1
  cp -p /etc/docker/daemon.json "${temp_dir}/daemon.json.orig"
  if [ ! -e /etc/docker/daemon.json.bak ]; then
    cp -p /etc/docker/daemon.json /etc/docker/daemon.json.bak
  fi
fi

# --overlay2=none: otherwise gVisor keeps file changes in its own overlay, where Docker
# cannot read them back and where they are lost when the sandbox stops.
echo "Registering runsc runtime with Docker..."
daemon_json_modified=1
/usr/local/bin/runsc install -- --overlay2=none

if ! dockerd --validate --config-file /etc/docker/daemon.json; then
  echo "Error: /etc/docker/daemon.json failed validation after runsc install" >&2
  exit 1
fi

echo "Reloading Docker configuration (running containers are not restarted)..."
systemctl reload docker

echo "Waiting for Docker to register runsc..."
registered=0
runtimes=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  runtimes="$(docker info --format '{{range $name, $_ := .Runtimes}}{{$name}} {{end}}' 2>/dev/null || true)"
  case " ${runtimes} " in
    *" runsc "*)
      registered=1
      break
      ;;
  esac
  sleep 1
done

if [ "$registered" -ne 1 ]; then
  echo "Error: runsc runtime did not register with Docker" >&2
  exit 1
fi

install_succeeded=1
echo "Installed Docker runtimes: ${runtimes}"
