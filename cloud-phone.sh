#!/usr/bin/env bash
set -Eeuo pipefail

readonly ANDROID_NAME="cloud-phone"
readonly AUTH_NAME="cloud-phone-auth"
readonly TUNNEL_NAME="cloud-phone-tunnel"
readonly NETWORK_NAME="cloud-phone-net"
readonly DATA_VOLUME="cloud-phone-data"
readonly ANDROID_IMAGE="budtmo/docker-android:emulator_playstore_14.0"
readonly CADDY_IMAGE="caddy:2-alpine"
readonly CLOUDFLARED_IMAGE="cloudflare/cloudflared:latest"
readonly EMULATOR_DEVICE="Samsung Galaxy S10"
readonly CONFIG_DIR="/etc/cloud-phone"
readonly CREDENTIALS_FILE="${CONFIG_DIR}/credentials"
readonly CADDYFILE="${CONFIG_DIR}/Caddyfile"
readonly PASSWORD_HASH_FILE="${CONFIG_DIR}/password.hash"
readonly MANAGED_LABEL="com.cloudpcs.managed"
readonly MANAGED_VALUE="cloudpcs-cloudflare-v1"
AUTH_USERNAME=""
AUTH_PASSWORD=""
CREDENTIALS_CREATED=0

info() { printf '[cloud-phone] %s\n' "$*"; }
warn() { printf '[cloud-phone] WARNING: %s\n' "$*" >&2; }
die()  { printf '[cloud-phone] ERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "Run this script with sudo so Docker and /dev/kvm can be accessed."
}

require_docker() {
  command -v docker >/dev/null 2>&1 || die "Docker Engine/CLI is missing. Install Docker first, then rerun this command."
  docker info >/dev/null 2>&1 || die "Docker is not available to this command. Run with sudo and make sure the Docker service is running."
}

check_start_requirements() {
  require_root
  [[ "$(uname -m)" == "x86_64" ]] || die "This upstream Android emulator image requires an x86_64 Linux host; detected $(uname -m)."

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    if [[ "${ID:-unknown}" != "ubuntu" ]]; then
      warn "The upstream project documents Ubuntu hosts. This distro may work, but is not verified here."
    fi
  fi

  require_docker
  [[ -c /dev/kvm ]] || die "/dev/kvm is missing. Enable CPU virtualization/KVM (or nested virtualization in your VPS) first."
  [[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is not readable and writable by root. Fix the host's KVM setup first."
  command -v openssl >/dev/null 2>&1 || die "OpenSSL is required to generate a strong login. Install openssl and retry."

  local ram_mib cpu_count docker_root free_kib
  ram_mib="$(awk '/MemTotal:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null || printf '0')"
  cpu_count="$(nproc 2>/dev/null || printf '0')"
  info "Host check: architecture=$(uname -m), RAM=${ram_mib}MiB, CPUs=${cpu_count}, KVM=available"
  if [[ "$ram_mib" -lt 6144 ]]; then
    warn "Less than 6 GiB RAM detected. The emulator may be slow or fail under load; 8 GiB or more is preferable."
  fi
  if [[ "$cpu_count" -lt 4 ]]; then
    warn "Fewer than 4 CPU threads detected. Performance may be poor."
  fi

  docker_root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  if [[ -n "$docker_root" && -d "$docker_root" ]]; then
    free_kib="$(df -Pk "$docker_root" | awk 'NR == 2 { print $4 }')"
    if [[ -n "$free_kib" && "$free_kib" -lt 12582912 ]]; then
      warn "Less than 12 GiB free in Docker storage. The image and Android data may need substantial disk space."
    fi
  fi
}

ensure_image() {
  local image="$1"
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    info "Downloading image: $image"
    docker pull "$image"
  fi
}

container_exists() {
  docker container inspect "$1" >/dev/null 2>&1
}

verify_managed_container() {
  local name="$1" expected_image="$2" label image bindings
  label="$(docker inspect -f '{{ index .Config.Labels "com.cloudpcs.managed" }}' "$name" 2>/dev/null || true)"
  image="$(docker inspect -f '{{.Config.Image}}' "$name" 2>/dev/null || true)"
  bindings="$(docker inspect -f '{{json .HostConfig.PortBindings}}' "$name" 2>/dev/null || true)"
  [[ "$label" == "$MANAGED_VALUE" && "$image" == "$expected_image" ]] || die "A container named '$name' exists but was not created by this launcher. Inspect it before changing or removing it."
  [[ "$bindings" == "null" || "$bindings" == "{}" ]] || die "Container '$name' has host-published ports. Refusing to reuse it; inspect the container before changing it."
}

stop_for_auth_config_change() {
  if container_exists "$TUNNEL_NAME"; then
    verify_managed_container "$TUNNEL_NAME" "$CLOUDFLARED_IMAGE"
    if [[ "$(docker inspect -f '{{.State.Running}}' "$TUNNEL_NAME")" == "true" ]]; then
      docker stop "$TUNNEL_NAME" >/dev/null
      info "Stopped the managed tunnel before repairing the login proxy config."
    fi
  fi
  if container_exists "$AUTH_NAME"; then
    verify_managed_container "$AUTH_NAME" "$CADDY_IMAGE"
    if [[ "$(docker inspect -f '{{.State.Running}}' "$AUTH_NAME")" == "true" ]]; then
      docker stop "$AUTH_NAME" >/dev/null
    fi
    docker rm "$AUTH_NAME" >/dev/null
  fi
}

load_or_create_credentials() {
  umask 077
  mkdir -p "$CONFIG_DIR"
  chmod 700 "$CONFIG_DIR"

  if [[ ! -f "$CREDENTIALS_FILE" ]]; then
    local new_user new_password
    new_user="cp$(openssl rand -hex 8)"
    new_password="$(openssl rand -hex 24)"
    printf 'username=%s\npassword=%s\n' "$new_user" "$new_password" > "$CREDENTIALS_FILE"
    CREDENTIALS_CREATED=1
  fi
  chmod 600 "$CREDENTIALS_FILE"

  AUTH_USERNAME="$(sed -n 's/^username=//p' "$CREDENTIALS_FILE" | head -n 1)"
  AUTH_PASSWORD="$(sed -n 's/^password=//p' "$CREDENTIALS_FILE" | head -n 1)"
  [[ "$AUTH_USERNAME" =~ ^cp[0-9a-f]{16}$ ]] || die "Saved username in '$CREDENTIALS_FILE' is invalid."
  [[ "$AUTH_PASSWORD" =~ ^[0-9a-f]{48}$ ]] || die "Saved password in '$CREDENTIALS_FILE' is invalid."

  local password_hash config_tmp
  if [[ -s "$PASSWORD_HASH_FILE" && "$CREDENTIALS_CREATED" -eq 0 ]]; then
    password_hash="$(cat "$PASSWORD_HASH_FILE")"
  fi
  if [[ ! "${password_hash:-}" =~ ^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$ ]]; then
    ensure_image "$CADDY_IMAGE"
    password_hash="$(docker run --rm "$CADDY_IMAGE" hash-password --plaintext "$AUTH_PASSWORD")"
    [[ "$password_hash" =~ ^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$ ]] || die "Could not create a valid Caddy bcrypt password hash."
    printf '%s\n' "$password_hash" > "$PASSWORD_HASH_FILE"
    chmod 600 "$PASSWORD_HASH_FILE"
  fi

  config_tmp="$(mktemp "${CONFIG_DIR}/Caddyfile.XXXXXX")"
  cat > "$config_tmp" <<EOF
# Managed CloudPcs authentication proxy configuration.
:8080 {
  basic_auth {
    ${AUTH_USERNAME} ${password_hash}
  }
  reverse_proxy android:6080
}
EOF
  chmod 600 "$config_tmp"
  if ! cmp -s "$config_tmp" "$CADDYFILE"; then
    stop_for_auth_config_change
    mv -f "$config_tmp" "$CADDYFILE"
  else
    rm -f "$config_tmp"
  fi
}

ensure_network() {
  if docker network inspect "$NETWORK_NAME" >/dev/null 2>&1; then
    local label
    label="$(docker network inspect -f '{{ index .Labels "com.cloudpcs.managed" }}' "$NETWORK_NAME" 2>/dev/null || true)"
    [[ "$label" == "$MANAGED_VALUE" ]] || die "Docker network '$NETWORK_NAME' already exists but is not marked as managed by this launcher."
  else
    docker network create --label "${MANAGED_LABEL}=${MANAGED_VALUE}" "$NETWORK_NAME" >/dev/null
  fi
}

ensure_data_volume() {
  if docker volume inspect "$DATA_VOLUME" >/dev/null 2>&1; then
    local label
    label="$(docker volume inspect -f '{{ index .Labels "com.cloudpcs.managed" }}' "$DATA_VOLUME" 2>/dev/null || true)"
    [[ "$label" == "$MANAGED_VALUE" ]] || die "Docker volume '$DATA_VOLUME' already exists but is not marked as managed by this launcher. It was left untouched; inspect or back it up before deciding what to do."
  else
    docker volume create --label "${MANAGED_LABEL}=${MANAGED_VALUE}" "$DATA_VOLUME" >/dev/null
  fi
}

start_android() {
  if container_exists "$ANDROID_NAME"; then
    verify_managed_container "$ANDROID_NAME" "$ANDROID_IMAGE"
    [[ "$(docker inspect -f '{{.State.Running}}' "$ANDROID_NAME")" == "true" ]] || docker start "$ANDROID_NAME" >/dev/null
    return
  fi
  docker run --detach \
    --name "$ANDROID_NAME" \
    --label "${MANAGED_LABEL}=${MANAGED_VALUE}" \
    --restart unless-stopped \
    --network "$NETWORK_NAME" \
    --network-alias android \
    --device /dev/kvm \
    --env "EMULATOR_DEVICE=${EMULATOR_DEVICE}" \
    --env "WEB_VNC=true" \
    --mount "type=volume,source=${DATA_VOLUME},target=/home/androidusr" \
    --shm-size=2g \
    "$ANDROID_IMAGE" >/dev/null
}

start_auth_proxy() {
  if container_exists "$AUTH_NAME"; then
    verify_managed_container "$AUTH_NAME" "$CADDY_IMAGE"
    [[ "$(docker inspect -f '{{.State.Running}}' "$AUTH_NAME")" == "true" ]] || docker start "$AUTH_NAME" >/dev/null
    return
  fi
  docker run --detach \
    --name "$AUTH_NAME" \
    --label "${MANAGED_LABEL}=${MANAGED_VALUE}" \
    --restart unless-stopped \
    --network "$NETWORK_NAME" \
    --network-alias cloud-phone-auth \
    --mount "type=bind,source=${CADDYFILE},target=/etc/caddy/Caddyfile,readonly" \
    "$CADDY_IMAGE" >/dev/null
}

start_tunnel() {
  if container_exists "$TUNNEL_NAME"; then
    verify_managed_container "$TUNNEL_NAME" "$CLOUDFLARED_IMAGE"
    [[ "$(docker inspect -f '{{.State.Running}}' "$TUNNEL_NAME")" == "true" ]] || docker start "$TUNNEL_NAME" >/dev/null
    return
  fi
  docker run --detach \
    --name "$TUNNEL_NAME" \
    --label "${MANAGED_LABEL}=${MANAGED_VALUE}" \
    --restart unless-stopped \
    --network "$NETWORK_NAME" \
    "$CLOUDFLARED_IMAGE" tunnel --no-autoupdate --url "http://${AUTH_NAME}:8080" >/dev/null
}

get_tunnel_url() {
  local started_at="${1:-}"
  if [[ -n "$started_at" ]]; then
    docker logs --since "$started_at" --tail 200 "$TUNNEL_NAME" 2>&1 | grep -Eo 'https://[[:alnum:]-]+\.trycloudflare\.com' | tail -n 1 || true
  else
    docker logs --tail 200 "$TUNNEL_NAME" 2>&1 | grep -Eo 'https://[[:alnum:]-]+\.trycloudflare\.com' | tail -n 1 || true
  fi
}

start_phone() {
  check_start_requirements
  ensure_image "$ANDROID_IMAGE"
  ensure_image "$CLOUDFLARED_IMAGE"
  load_or_create_credentials
  ensure_network
  ensure_data_volume

  info "Starting Android emulator, authenticated web proxy, and outbound Cloudflare tunnel. No host ports are published."
  start_android
  start_auth_proxy
  start_tunnel

  local tunnel_url="" tunnel_started_at
  tunnel_started_at="$(docker inspect -f '{{.State.StartedAt}}' "$TUNNEL_NAME")"
  for _ in {1..30}; do
    tunnel_url="$(get_tunnel_url "$tunnel_started_at")"
    [[ -n "$tunnel_url" ]] && break
    sleep 2
  done

  if [[ -n "$tunnel_url" ]]; then
    info "Public HTTPS URL: ${tunnel_url}"
  else
    warn "Tunnel URL was not found yet. Check with: sudo bash ./cloud-phone.sh status"
    warn "If it remains unavailable, inspect: sudo bash ./cloud-phone.sh logs tunnel"
  fi
  info "Login username: ${AUTH_USERNAME}"
  if [[ "$CREDENTIALS_CREATED" -eq 1 ]]; then
    info "Login password: ${AUTH_PASSWORD}"
  else
    info "Saved password was not reprinted; retrieve it with: sudo bash ./cloud-phone.sh credentials"
  fi
  info "Credentials are stored root-only at ${CREDENTIALS_FILE}."
  info "First Android boot can take several minutes."
}

show_status() {
  require_docker
  local name url
  for name in "$ANDROID_NAME" "$AUTH_NAME" "$TUNNEL_NAME"; do
    if container_exists "$name"; then
      docker ps -a --filter "name=^/${name}$" --format 'Container: {{.Names}} | Status: {{.Status}} | Image: {{.Image}}'
    else
      info "Container '$name' is not created."
    fi
  done
  if container_exists "$TUNNEL_NAME"; then
    if [[ "$(docker inspect -f '{{.State.Running}}' "$TUNNEL_NAME")" == "true" ]]; then
      local started_at
      started_at="$(docker inspect -f '{{.State.StartedAt}}' "$TUNNEL_NAME")"
      url="$(get_tunnel_url "$started_at")"
      [[ -z "$url" ]] || info "Current public URL: ${url}"
    else
      info "Tunnel is stopped; any previous Quick Tunnel URL is inactive."
    fi
  fi
}

show_credentials() {
  require_root
  [[ -r "$CREDENTIALS_FILE" ]] || die "No saved login yet. Start the cloud phone first."
  cat "$CREDENTIALS_FILE"
}

stop_phone() {
  require_root
  require_docker
  local name
  for name in "$TUNNEL_NAME" "$AUTH_NAME" "$ANDROID_NAME"; do
    if container_exists "$name" && [[ "$(docker inspect -f '{{.State.Running}}' "$name")" == "true" ]]; then
      docker stop "$name" >/dev/null
      info "Stopped $name."
    fi
  done
  info "Saved login and Android data are retained. A later Quick Tunnel start gets a new URL."
}

show_logs() {
  require_docker
  local service="${1:-tunnel}" name
  case "$service" in
    android) name="$ANDROID_NAME" ;;
    auth)    name="$AUTH_NAME" ;;
    tunnel)  name="$TUNNEL_NAME" ;;
    *) die "Choose logs service: android, auth, or tunnel." ;;
  esac
  container_exists "$name" || die "Container '$name' is not created yet."
  docker logs --tail 100 --follow "$name"
}

usage() {
  cat <<'USAGE'
Usage: sudo bash ./cloud-phone.sh [start|status|stop|logs [android|auth|tunnel]|credentials]

  start                Start Android 14 behind a generated login and Cloudflare Quick Tunnel (default)
  status               Show container status and the current temporary URL
  stop                 Stop all containers without deleting saved data
  logs [service]       Follow logs for android, auth, or tunnel (default: tunnel)
  credentials          Print the saved username/password (root-only file)
USAGE
}

ACTION="${1:-start}"
case "$ACTION" in
  start)
    [[ "$#" -le 1 ]] || { usage >&2; exit 2; }
    start_phone
    ;;
  status)
    [[ "$#" -eq 1 ]] || { usage >&2; exit 2; }
    show_status
    ;;
  stop)
    [[ "$#" -eq 1 ]] || { usage >&2; exit 2; }
    stop_phone
    ;;
  logs)
    [[ "$#" -le 2 ]] || { usage >&2; exit 2; }
    show_logs "${2:-tunnel}"
    ;;
  credentials)
    [[ "$#" -eq 1 ]] || { usage >&2; exit 2; }
    show_credentials
    ;;
  -h|--help|help)
    [[ "$#" -eq 1 ]] || { usage >&2; exit 2; }
    usage
    ;;
  *)
    usage >&2
    die "Unknown command '$ACTION'."
    ;;
esac
