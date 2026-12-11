#!/bin/sh
set -eu

export DEBIAN_FRONTEND=noninteractive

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
  x86_64|amd64) arch="x86_64" ;;
  aarch64|arm64) arch="aarch64" ;;
  *)
    echo "Error: unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac

for cmd in curl sha512sum tar docker; do
  if ! command_exists "$cmd"; then
    echo "Error: $cmd is required" >&2
    exit 1
  fi
done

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
trap 'rm -rf "$temp_dir"' EXIT INT TERM

url="https://storage.googleapis.com/gvisor/releases/release/latest/${arch}"

echo "Downloading gVisor (${arch})..."
curl -fsSL "${url}/gvisor.tar.zstd" -o "${temp_dir}/gvisor.tar.zstd"
curl -fsSL "${url}/gvisor.tar.zstd.sha512" -o "${temp_dir}/gvisor.tar.zstd.sha512"

echo "Verifying checksum..."
(cd "$temp_dir" && sha512sum -c gvisor.tar.zstd.sha512)

echo "Installing gVisor to /usr/local/bin..."
tar --zstd -xf "${temp_dir}/gvisor.tar.zstd" -C /usr/local/bin

# --overlay2=none: otherwise gVisor keeps file changes in its own overlay, where Docker
# cannot read them back and where they are lost when the sandbox stops.
echo "Registering runsc runtime with Docker..."
/usr/local/bin/runsc install -- --overlay2=none

echo "Reloading Docker configuration (running containers are not restarted)..."
systemctl reload docker

echo "Installed Docker runtimes: $(docker info --format '{{range $name, $_ := .Runtimes}}{{$name}} {{end}}')"
