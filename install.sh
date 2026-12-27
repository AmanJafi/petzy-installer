#!/usr/bin/env bash
# Public bootstrap. This file contains no private PETZY source or credentials.
set -euo pipefail
set +x
umask 077

readonly asset_api=https://api.github.com/repos/AmanJafi/PETZY/releases/assets
readonly bundle_asset=951790370
readonly bundle_sha=553003cac483a8ac94497260b439c95f2f1fd81b1ed358826754879024d17e51
readonly installer_asset=951773425
readonly installer_sha=56a6a23bd645b98e16e18e43b0483aba666fe94763f3b794d76880461ee6450c
readonly local_hostname=api-staging.example.invalid
readonly staging_hostname=api-staging.petzy.in

die() { printf '%s\n' "$*" >&2; exit 1; }

prompt() {
  local message=$1 target=$2
  IFS= read -rp "$message" "${target?}" <&3 2>&3 || die "Installation cancelled."
}

password_prompt() {
  local message=$1 target=$2
  # Bash disables terminal echo before printing its own prompt.
  if ! IFS= read -rsp "$message" "${target?}" <&3 2>&3; then
    printf '\n' >&3
    die "Installation cancelled."
  fi
  printf '\n' >&3
}

install_dependencies() {
  local tool
  for tool in curl git openssl flock findmnt realpath sha256sum tar age; do
    if ! command -v "$tool" >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
      command -v sudo >/dev/null || die "Install curl, Git, OpenSSL, util-linux, coreutils, tar, age and ca-certificates as an administrator."
      printf 'Installing Ubuntu dependencies. sudo may ask for your Ubuntu password.\n'
      sudo apt-get update <&3
      sudo apt-get install -y ca-certificates curl git openssl util-linux coreutils tar age <&3
      break
    fi
  done
}

download() {
  local asset=$1 destination=$2 digest=$3
  if ! printf 'header = "Authorization: Bearer %s"\n' "$github_token" |
      curl -q --config - --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 300 \
        --retry 2 --header 'Accept: application/octet-stream' \
        --output "$destination" "$asset_api/$asset"; then
    die "GitHub download failed. Check connectivity, token expiry and PETZY Contents read access."
  fi
  printf '%s  %s\n' "$digest" "$destination" | sha256sum --check --status ||
    die "Checksum verification failed. The downloaded file was not executed."
}

configure_tunnel() {
  local state=$1 ctl=$2 hostname=$3 answer tunnel_token
  [[ $hostname != "$local_hostname" && ! -e "$state/published" ]] || return 0
  printf '\nOptional public access requires a named Cloudflare Tunnel with %s routed to http://edge:8080.\n' "$hostname"
  prompt "Connect an already authorized tunnel now? [y/N] " answer
  [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 0
  if [[ ! -e "$state/tunnel.token" ]]; then
    password_prompt "Cloudflare connector token: " tunnel_token
    [[ $tunnel_token =~ ^[A-Za-z0-9_+/=-]+$ ]] || die "Enter the connector token alone."
    (set -o noclobber; printf '%s\n' "$tunnel_token" > "$state/tunnel.token") ||
      die "The token file already exists. Its contents were preserved."
    unset tunnel_token
  fi
  if ! "$ctl" publish <&3; then
    printf 'The local stack is running. Check the Cloudflare route, then retry with %s publish.\n' "$ctl" >&2
  fi
}

main() {
  if [[ $(uname -s) != Linux ]] || ! grep -Eq '^ID="?ubuntu"?$' /etc/os-release; then
    die "Run this installer from Ubuntu. On Windows, open your Ubuntu WSL2 terminal."
  fi
  [[ $EUID != 0 ]] || die "Run as your normal Ubuntu user. The installer uses sudo for system dependencies."

  local prepare=false
  case "${1:-}" in
    "") ;;
    --prepare) prepare=true; shift ;;
    *) die "Usage: install.sh [--prepare]" ;;
  esac
  [[ $# == 0 ]] || die "Usage: install.sh [--prepare]"
  local kernel wsl=false engine docker_help state ctl hostname github_token revision
  kernel=$(uname -r)
  case "${kernel,,}" in
    *wsl2*)
      wsl=true
      docker_help="Start Docker Desktop in Windows, select Linux containers and enable this Ubuntu distro under Settings > Resources > WSL Integration. https://docs.docker.com/desktop/features/wsl/"
      ;;
    *microsoft*|*wsl*) die "This installation requires WSL2. In Windows PowerShell run wsl --list --verbose, then wsl --set-version DISTRO 2." ;;
    *) docker_help="Install Docker Engine 28+ and the Docker Compose v2 plugin, start the Docker service and ensure this Ubuntu user can use the local Docker socket. https://docs.docker.com/engine/install/ubuntu/" ;;
  esac

  # The script itself arrives on stdin. Its prompts and sudo read the user's terminal.
  if ! { exec 3<>/dev/tty; } 2>/dev/null; then
    die "An interactive Ubuntu terminal is required for the installer prompts."
  fi
  install_dependencies

  engine=$(env -i PATH="$PATH" HOME="$HOME" docker --host unix:///var/run/docker.sock info --format '{{.OperatingSystem}}' 2>/dev/null) ||
    die "$docker_help"
  if $wsl && [[ $engine != "Docker Desktop" ]]; then die "$docker_help"; fi

  state=${PETZY_STAGING_HOME:-$HOME/.local/share/petzy-staging}
  state=$(realpath -m -- "$state")
  ctl=$state/bin/petzyctl
  if [[ -f "$state/site.env" ]]; then
    hostname=$(sed -n 's/^STAGING_API_HOST=//p' "$state/site.env")
    printf 'Keeping the configured API hostname %s.\n' "$hostname"
  else
    prompt "Staging API hostname [${staging_hostname}] (type local for local-only): " hostname
    hostname=${hostname:-$staging_hostname}
    if [[ $hostname == local ]]; then hostname=$local_hostname; fi
  fi
  [[ $hostname =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ &&
     ${#hostname} -le 253 ]] || die "Enter a DNS hostname such as api-staging.example.com."

  password_prompt "PETZY read-only GitHub token: " github_token
  [[ $github_token =~ ^[A-Za-z0-9_]+$ ]] ||
    die "Enter a GitHub token scoped to PETZY with Contents read access."

  # Global so the EXIT trap still sees it after main returns.
  scratch=$(mktemp -d /tmp/petzy-download.XXXXXXXX)
  trap 'rm -rf -- "$scratch"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  printf 'Downloading and verifying the private PETZY release.\n'
  download "$bundle_asset" "$scratch/release.tar.gz" "$bundle_sha"
  download "$installer_asset" "$scratch/install-staging.sh" "$installer_sha"
  unset github_token

  tar --extract --gzip --file "$scratch/release.tar.gz" --directory "$scratch" \
    --no-same-owner --no-same-permissions -- PETZY.bundle revision
  revision=$(<"$scratch/revision")
  if $prepare; then
    bash "$scratch/install-staging.sh" --prepare "$scratch/PETZY.bundle" "$revision" "$hostname" <&3
    printf 'Release prepared. Run %s restore BACKUP.age on a fresh host, or %s update %s after backing up an existing host.\n' "$ctl" "$ctl" "$revision"
    return
  fi
  bash "$scratch/install-staging.sh" "$scratch/PETZY.bundle" "$revision" "$hostname" <&3

  if [[ $(readlink "$state/current") != "releases/$revision" ]]; then
    printf 'The existing release remains selected. Manage it with %s.\n' "$ctl"
    "$ctl" status
    return
  fi

  if ! $wsl && command -v systemctl >/dev/null &&
      systemctl is-active --quiet docker.service &&
      [[ $(systemctl is-enabled docker.service 2>/dev/null || true) == disabled ]]; then
    printf 'Enabling Docker at Ubuntu startup.\n'
    sudo systemctl enable docker.service <&3 ||
      printf 'Docker is running. To enable startup later, run sudo systemctl enable docker.service.\n' >&2
  fi

  configure_tunnel "$state" "$ctl" "$hostname"
  printf '\nPETZY staging is running.\n'
  if [[ -f "$state/published" ]]; then
    printf 'Public API: https://%s\n' "$hostname"
  else
    printf 'Configured API: https://%s (public access pending Cloudflare Tunnel)\n' "$hostname"
  fi
  printf 'Status:  %s status\nLogs:    %s logs\nRestart: %s restart\nStop:    %s stop\nStart:   %s start\n' \
    "$ctl" "$ctl" "$ctl" "$ctl" "$ctl"
  printf 'More commands: update, backup, restore, beta invite, otp, publish, unpublish.\n'
  if $wsl; then
    printf 'For restart after Windows sign-in, run the Windows setup script from the installed release: %s/current/scripts/setup-staging-windows.ps1\n' "$state"
  fi
}

# A partially downloaded script cannot reach this invocation.
main "$@"
