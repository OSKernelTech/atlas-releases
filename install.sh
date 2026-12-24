#!/usr/bin/env bash
# Atlas Linux one-click installer (APT-managed Debian package).
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/OSKernelTech/atlas-releases/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/OSKernelTech/atlas-releases/main/install.sh | bash -s -- [flags]
#
# Installs the Atlas APT signing key, configures the signed flat APT repository,
# installs the `atlas` package, configures optional auto-upgrades, starts the
# user systemd service when a session bus is available, and optionally triggers
# local offline voice model download.

set -euo pipefail

DEFAULT_APT_URL="https://github.com/OSKernelTech/atlas-releases/releases/download/apt"
DEFAULT_PROXIES=("https://hk.gh-proxy.com/" "https://edgeone.gh-proxy.com/" "https://ghfast.top/" "https://gh-proxy.com/")
PROBE_RANGE="0-524287"
PROBE_MIN_BYTES=65536
PROBE_CONNECT_TIMEOUT=4
PROBE_MAX_TIME=8
KEYRING_DIR="/etc/apt/keyrings"
KEYRING_FILE="/etc/apt/keyrings/atlas.gpg"
APT_LIST_FILE="/etc/apt/sources.list.d/atlas.list"
UNATTENDED_CONF_FILE="/etc/apt/apt.conf.d/51unattended-upgrades-atlas"
UPGRADE_SERVICE_FILE="/etc/systemd/system/atlas-apt-upgrade.service"
UPGRADE_TIMER_FILE="/etc/systemd/system/atlas-apt-upgrade.timer"
APT_INSTALL_RETRIES=10
APT_LOCK_TIMEOUT_SEC=300
APT_LOCK_POLL_SEC=5
HEALTH_TIMEOUT_SEC=20
VOICE_WAIT_TIMEOUT_SEC=900
VOICE_POLL_INTERVAL_SEC=3

APT_URL="${DEFAULT_APT_URL}"
APT_URL_SET=0
PROXY_PREFIX=""
PROXY_SET=0
NO_MIRROR_PROBE=0
DETECTED_ARCH=""
SELECTED_SOURCE_LABEL="direct"
EFFECTIVE_APT_URL=""
AUTO_UPGRADE="daily"
VOICE_MODE="background"
PORT="28765"
DRY_RUN=0
TARGET_USER=""
TMP_DIR=""
VOICE_SUMMARY=""

cleanup() {
  if [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

say() {
  printf '%s\n' "$*"
}

warn() {
  printf 'Warning: %s\n' "$*" >&2
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<EOF
Usage:
  install-linux.sh [options]

Options:
  --apt-url <url>                 Signed flat APT repository base URL
                                  (default: ${DEFAULT_APT_URL})
  --proxy <prefix>                Optional GitHub download proxy prefix prepended to --apt-url
                                  (e.g. https://ghproxy.example/)
  --no-mirror-probe               Skip 512 KB download speed probe across direct GitHub and built-in mirrors
  --auto-upgrade <daily|frequent|none>
                                  Automatic upgrade strategy (default: daily)
                                    daily    - configure unattended-upgrades (Atlas:stable)
                                    frequent - install systemd timer checking every 30 min
                                    none     - do not configure automatic upgrades
  --voice <background|wait|none>  Offline SenseVoice-Small (~230 MB) model setup (default: background)
                                    background - trigger install without blocking
                                    wait       - trigger install and wait until localReady
                                    none       - skip voice model installation
  --port <port>                   Atlas local HTTP port, 1-65535 (default: 28765)
  --dry-run                       Print planned actions without modifying the system
  -h, --help                      Show this help message and exit
EOF
}

strip_trailing_slashes() {
  local s="$1"
  while [[ "${s}" == */ ]]; do
    s="${s%/}"
  done
  printf '%s' "${s}"
}

validate_http_url() {
  local label="$1"
  local raw="$2"
  local stripped host_part

  if [ -z "${raw}" ]; then
    die "${label} cannot be empty."
  fi

  case "${raw}" in
    *[[:space:][:cntrl:]\'\"\`\\#]*)
      die "${label} contains invalid characters (whitespace, control chars, quotes, backslashes, or '#')."
      ;;
  esac

  case "${raw}" in
    https://*|http://*) ;;
    *)
      die "${label} must start with https:// or http:// (got: ${raw})"
      ;;
  esac

  stripped="$(strip_trailing_slashes "${raw}")"
  case "${stripped}" in
    https://*|http://*) ;;
    *)
      die "${label} must include a valid host (got: ${raw})"
      ;;
  esac
  host_part="${stripped#http://}"
  if [ "${host_part}" = "${stripped}" ]; then
    host_part="${stripped#https://}"
  fi
  if [ -z "${host_part}" ] || [[ "${host_part}" == /* ]]; then
    die "${label} must include a valid host (got: ${raw})"
  fi

  printf '%s' "${stripped}"
}

validate_port() {
  local p="$1"
  case "${p}" in
    ''|0*|*[!0123456789]*)
      die "Invalid --port '${p}': must be an integer between 1 and 65535."
      ;;
  esac
  if [ "${#p}" -gt 5 ] || [ "${p}" -lt 1 ] || [ "${p}" -gt 65535 ]; then
    die "Invalid --port '${p}': must be an integer between 1 and 65535."
  fi
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --apt-url)
        [ $# -ge 2 ] || die "--apt-url requires a value."
        APT_URL="$2"
        APT_URL_SET=1
        shift 2
        ;;
      --apt-url=*)
        APT_URL="${1#--apt-url=}"
        APT_URL_SET=1
        shift
        ;;
      --proxy)
        [ $# -ge 2 ] || die "--proxy requires a value."
        PROXY_PREFIX="$2"
        PROXY_SET=1
        shift 2
        ;;
      --proxy=*)
        PROXY_PREFIX="${1#--proxy=}"
        PROXY_SET=1
        shift
        ;;
      --no-mirror-probe)
        NO_MIRROR_PROBE=1
        shift
        ;;
      --auto-upgrade)
        [ $# -ge 2 ] || die "--auto-upgrade requires a value (daily, frequent, or none)."
        AUTO_UPGRADE="$2"
        shift 2
        ;;
      --auto-upgrade=*)
        AUTO_UPGRADE="${1#--auto-upgrade=}"
        shift
        ;;
      --voice)
        [ $# -ge 2 ] || die "--voice requires a value (background, wait, or none)."
        VOICE_MODE="$2"
        shift 2
        ;;
      --voice=*)
        VOICE_MODE="${1#--voice=}"
        shift
        ;;
      --port)
        [ $# -ge 2 ] || die "--port requires a value (1-65535)."
        PORT="$2"
        shift 2
        ;;
      --port=*)
        PORT="${1#--port=}"
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1 (use --help for usage)"
        ;;
    esac
  done

  APT_URL="$(validate_http_url "--apt-url" "${APT_URL}")"

  if [ "${PROXY_SET}" -eq 1 ]; then
    PROXY_PREFIX="$(validate_http_url "--proxy" "${PROXY_PREFIX}")"
    EFFECTIVE_APT_URL="${PROXY_PREFIX}/${APT_URL}"
  else
    EFFECTIVE_APT_URL="${APT_URL}"
  fi

  case "${AUTO_UPGRADE}" in
    daily|frequent|none) ;;
    *)
      die "Invalid --auto-upgrade '${AUTO_UPGRADE}': expected daily, frequent, or none."
      ;;
  esac

  case "${VOICE_MODE}" in
    background|wait|none) ;;
    *)
      die "Invalid --voice '${VOICE_MODE}': expected background, wait, or none."
      ;;
  esac

  validate_port "${PORT}"
}

as_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

detect_target_user() {
  if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    TARGET_USER="${SUDO_USER}"
  else
    TARGET_USER="$(id -un 2>/dev/null || printf '%s' "${USER:-}")"
  fi
}

run_user_systemctl() {
  if [ "$(id -u)" -eq 0 ] && [ -n "${TARGET_USER}" ] && [ "${TARGET_USER}" != "root" ]; then
    systemctl --user -M "${TARGET_USER}@" "$@" </dev/null
  else
    systemctl --user "$@" </dev/null
  fi
}

check_environment() {
  local os arch cmd
  os="$(uname -s </dev/null 2>/dev/null || true)"
  if [ "${os}" != "Linux" ]; then
    die "This installer only supports Linux (detected: ${os:-unknown})."
  fi

  for cmd in curl apt-get dpkg; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      die "Required command not found: ${cmd}"
    fi
  done

  if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
    die "Required command not found: sudo (re-run as root or install sudo)."
  fi

  arch="$(dpkg --print-architecture </dev/null 2>/dev/null || true)"
  case "${arch}" in
    arm64|amd64) ;;
    *)
      die "Unsupported Debian architecture '${arch:-unknown}': only arm64 and amd64 are supported."
      ;;
  esac
  DETECTED_ARCH="${arch}"
}

url_host() {
  local u="$1"
  u="${u#https://}"
  u="${u#http://}"
  u="${u%%/*}"
  printf '%s' "${u}"
}

mirror_probe_skip_reason() {
  if [ "${PROXY_SET}" -eq 1 ]; then
    printf 'explicit --proxy specified'
    return 0
  fi
  if [ "${NO_MIRROR_PROBE}" -eq 1 ]; then
    printf -- '--no-mirror-probe specified'
    return 0
  fi
  if [ "${APT_URL_SET}" -eq 1 ] && [ "${APT_URL}" != "${DEFAULT_APT_URL}" ]; then
    printf 'custom --apt-url specified'
    return 0
  fi
  return 1
}

select_fastest_apt_source() {
  local skip_reason=""
  if skip_reason="$(mirror_probe_skip_reason)"; then
    if [ "${PROXY_SET}" -eq 1 ]; then
      SELECTED_SOURCE_LABEL="proxy ($(url_host "${PROXY_PREFIX}"))"
    elif [ "${APT_URL_SET}" -eq 1 ] && [ "${APT_URL}" != "${DEFAULT_APT_URL}" ]; then
      SELECTED_SOURCE_LABEL="custom ($(url_host "${APT_URL}"))"
    else
      SELECTED_SOURCE_LABEL="direct"
    fi
    say "Skipping APT mirror speed probe (${skip_reason}); using ${EFFECTIVE_APT_URL}."
    return 0
  fi

  local labels=("direct")
  local bases=("${APT_URL}")
  local p proxy_norm
  for p in "${DEFAULT_PROXIES[@]}"; do
    proxy_norm="$(strip_trailing_slashes "${p}")"
    labels+=("$(url_host "${proxy_norm}")")
    bases+=("${proxy_norm}/${APT_URL}")
  done

  say "Probing APT download speed across direct GitHub and ${#DEFAULT_PROXIES[@]} built-in mirrors ..."

  local packages_text="" cand_file="" probe_file="Packages" min_bytes=100
  local i
  for ((i = 0; i < ${#bases[@]}; i++)); do
    packages_text="$(LC_ALL=C curl -fsSL --connect-timeout "${PROBE_CONNECT_TIMEOUT}" --max-time "${PROBE_MAX_TIME}" "${bases[i]}/Packages" </dev/null 2>/dev/null || true)"
    [ -n "${packages_text}" ] || continue

    cand_file="$(awk -v want_arch="${DETECTED_ARCH}" '
      function flush() {
        if (arch == want_arch && fname != "") {
          last = fname
        }
        arch = ""
        fname = ""
      }
      { sub(/\r$/, "") }
      /^[[:space:]]*$/ { flush(); next }
      /^Architecture:[[:space:]]*/ {
        val = $0
        sub(/^Architecture:[[:space:]]*/, "", val)
        sub(/[[:space:]]+$/, "", val)
        arch = val
        next
      }
      /^Filename:[[:space:]]*/ {
        val = $0
        sub(/^Filename:[[:space:]]*/, "", val)
        sub(/[[:space:]]+$/, "", val)
        fname = val
        next
      }
      END {
        flush()
        if (last != "") print last
      }
    ' <<<"${packages_text}" 2>/dev/null || true)"
    if [[ "${cand_file}" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*\.deb$ ]] && [[ "${cand_file}" != *".."* ]]; then
      probe_file="${cand_file}"
      min_bytes="${PROBE_MIN_BYTES}"
      break
    fi
    if grep -Eq '^Package:[[:space:]]' <<<"${packages_text}"; then
      probe_file="Packages"
      min_bytes=100
      break
    fi
  done

  local best_speed_bps=0 best_url="" best_label=""
  local label base probe_out code bytes speed_raw speed_bps speed_kbs inrelease_out inrelease_code inrelease_body
  for ((i = 0; i < ${#bases[@]}; i++)); do
    label="${labels[i]}"
    base="${bases[i]}"
    code=""
    bytes=""
    speed_raw=""
    speed_bps=0
    speed_kbs=0
    inrelease_out=""
    inrelease_code=""
    inrelease_body=""

    probe_out="$(LC_ALL=C curl -sSL --connect-timeout "${PROBE_CONNECT_TIMEOUT}" --max-time "${PROBE_MAX_TIME}" -r "${PROBE_RANGE}" -o /dev/null -w '%{http_code} %{size_download} %{speed_download}' "${base}/${probe_file}" </dev/null 2>/dev/null || true)"
    read -r code bytes speed_raw _ <<<"${probe_out}" || true
    case "${bytes}" in
      ''|*[!0-9]*) bytes=0 ;;
    esac
    bytes=$((10#${bytes}))
    speed_bps="${speed_raw%%[.,]*}"
    case "${speed_bps}" in
      ''|*[!0-9]*) speed_bps=0 ;;
    esac
    speed_bps=$((10#${speed_bps}))

    if { [ "${code}" = "206" ] || [ "${code}" = "200" ]; } \
      && [ "${bytes}" -ge "${min_bytes}" ] \
      && [ "${speed_bps}" -gt 0 ]; then
      inrelease_out="$(LC_ALL=C curl -sSL --connect-timeout "${PROBE_CONNECT_TIMEOUT}" --max-time 6 -w $'\n%{http_code}' "${base}/InRelease" </dev/null 2>/dev/null || true)"
      inrelease_code="${inrelease_out##*$'\n'}"
      inrelease_body="${inrelease_out%$'\n'*}"
      speed_kbs=$((speed_bps / 1024))
      if [ "${inrelease_code}" = "200" ] && grep -Fq -- '-----BEGIN PGP SIGNED MESSAGE-----' <<<"${inrelease_body}"; then
        say "  ${label} => ${speed_kbs} KB/s (ok)"
        if [ "${speed_bps}" -gt "${best_speed_bps}" ]; then
          best_speed_bps="${speed_bps}"
          best_url="${base}"
          best_label="${label}"
        fi
      elif [ "${inrelease_code}" = "200" ]; then
        say "  ${label} => ${speed_kbs} KB/s (skipped: InRelease missing PGP signature)"
      else
        say "  ${label} => ${speed_kbs} KB/s (skipped: InRelease HTTP ${inrelease_code:-000})"
      fi
    elif [ "${code}" = "206" ] || [ "${code}" = "200" ]; then
      say "  ${label} => 0 KB/s (incomplete: ${bytes} bytes)"
    else
      say "  ${label} => 0 KB/s (failed/timeout)"
    fi
  done

  if [ "${best_speed_bps}" -gt 0 ]; then
    EFFECTIVE_APT_URL="${best_url}"
    SELECTED_SOURCE_LABEL="${best_label}"
    say "Selected fastest APT source: ${best_label} ($((best_speed_bps / 1024)) KB/s)"
  else
    EFFECTIVE_APT_URL="${APT_URL}"
    SELECTED_SOURCE_LABEL="direct"
    warn "All APT source speed probes failed; falling back to ${APT_URL}."
  fi
}

json_bool_field() {
  local json="$1" key="$2" val=""
  val="$(printf '%s' "${json}" | tr -d '\r\n' | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*(true|false).*/\1/p" | head -n 1 || true)"
  if [ -z "${val}" ] && command -v python3 >/dev/null 2>&1; then
    val="$(printf '%s' "${json}" | python3 -c 'import json,sys
try:
    d = json.loads(sys.stdin.read())
    v = d.get(sys.argv[1])
    if isinstance(v, bool):
        print("true" if v else "false")
except Exception:
    pass' "${key}" 2>/dev/null || true)"
  fi
  printf '%s' "${val}"
}

json_int_field() {
  local json="$1" key="$2" val=""
  val="$(printf '%s' "${json}" | tr -d '\r\n' | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p" | head -n 1 || true)"
  if [ -z "${val}" ] && command -v python3 >/dev/null 2>&1; then
    val="$(printf '%s' "${json}" | python3 -c 'import json,sys
try:
    d = json.loads(sys.stdin.read())
    v = d.get(sys.argv[1])
    if isinstance(v, int) and not isinstance(v, bool):
        print(v)
except Exception:
    pass' "${key}" 2>/dev/null || true)"
  fi
  printf '%s' "${val}"
}

json_str_field() {
  local json="$1" key="$2" val=""
  val="$(printf '%s' "${json}" | tr -d '\r\n' | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]*)\".*/\1/p" | head -n 1 || true)"
  if [ -z "${val}" ] && command -v python3 >/dev/null 2>&1; then
    val="$(printf '%s' "${json}" | python3 -c 'import json,sys
try:
    d = json.loads(sys.stdin.read())
    v = d.get(sys.argv[1])
    if isinstance(v, str):
        print(v)
except Exception:
    pass' "${key}" 2>/dev/null || true)"
  fi
  printf '%s' "${val}"
}

print_dry_run() {
  local list_line="deb [signed-by=${KEYRING_FILE}] ${EFFECTIVE_APT_URL} ./"
  local skip_reason=""
  detect_target_user

  say "Dry run - no changes will be made to the system."
  say ""
  if skip_reason="$(mirror_probe_skip_reason)"; then
    say "0. Mirror speed probe: Skip (${skip_reason})"
  else
    say "0. Mirror speed probe: Probe direct GitHub and ${#DEFAULT_PROXIES[@]} built-in mirrors (first 512 KB)"
  fi
  say "1. APT signing key:"
  say "   Download: ${EFFECTIVE_APT_URL}/atlas.gpg"
  say "   Install:  ${KEYRING_FILE} (mode 0644)"
  say "2. APT source list (${APT_LIST_FILE}):"
  say "   ${list_line}"
  say "3. Scoped APT install:"
  say "   apt-get update -o Dir::Etc::sourcelist=sources.list.d/atlas.list -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 -o Acquire::Retries=3 -o Acquire::http::No-Cache=true -o Acquire::https::No-Cache=true"
  say "   apt-get install -y atlas -o Acquire::Retries=${APT_INSTALL_RETRIES} -o DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT_SEC}"
  say "   If that fails: full apt-get update, then retry the install once"
  say "4. Auto-upgrade (${AUTO_UPGRADE}):"
  case "${AUTO_UPGRADE}" in
    daily)
      say "   Write ${UNATTENDED_CONF_FILE}:"
      say "   Unattended-Upgrade::Allowed-Origins { \"Atlas:stable\"; };"
      ;;
    frequent)
      say "   Write ${UPGRADE_SERVICE_FILE} (scoped apt-get update + apt-get install -y --only-upgrade atlas)"
      say "   Write ${UPGRADE_TIMER_FILE} (check every 30 min)"
      say "   Run: systemctl daemon-reload && systemctl enable --now atlas-apt-upgrade.timer"
      ;;
    none)
      say "   Skip (no auto-upgrade configuration written)"
      ;;
  esac
  say "5. User systemd service:"
  if [ "$(id -u)" -eq 0 ] && { [ -z "${TARGET_USER}" ] || [ "${TARGET_USER}" = "root" ]; }; then
    say "   Skip starting atlas.service (root without SUDO_USER)"
  else
    say "   Start/enable atlas.service for user '${TARGET_USER:-current}'"
  fi
  say "6. Voice model (${VOICE_MODE}):"
  case "${VOICE_MODE}" in
    background)
      say "   Wait up to ${HEALTH_TIMEOUT_SEC}s for HTTP 200 at http://127.0.0.1:${PORT}/device"
      say "   POST http://127.0.0.1:${PORT}/api/v1/voice/install (background, non-blocking)"
      ;;
    wait)
      say "   Wait up to ${HEALTH_TIMEOUT_SEC}s for HTTP 200 at http://127.0.0.1:${PORT}/device"
      say "   POST http://127.0.0.1:${PORT}/api/v1/voice/install"
      say "   Poll GET http://127.0.0.1:${PORT}/api/v1/voice/status every ${VOICE_POLL_INTERVAL_SEC}s (timeout ${VOICE_WAIT_TIMEOUT_SEC}s)"
      ;;
    none)
      say "   Skip voice model installation"
      ;;
  esac
  say "7. Local Web UI: http://127.0.0.1:${PORT}/device"
}

install_apt_repo() {
  local key_url="${EFFECTIVE_APT_URL}/atlas.gpg"
  local key_tmp list_line

  TMP_DIR="$(mktemp -d)"
  key_tmp="${TMP_DIR}/atlas.gpg"

  say "Downloading APT signing key from ${key_url} ..."
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 -o "${key_tmp}" "${key_url}" </dev/null \
    || die "Failed to download APT signing key from ${key_url}"

  if [ ! -s "${key_tmp}" ]; then
    die "Downloaded APT signing key is empty: ${key_url}"
  fi

  as_root install -d -m 0755 "${KEYRING_DIR}" </dev/null
  as_root install -m 0644 "${key_tmp}" "${KEYRING_FILE}" </dev/null

  list_line="deb [signed-by=${KEYRING_FILE}] ${EFFECTIVE_APT_URL} ./"
  say "Writing APT source list ${APT_LIST_FILE} ..."
  printf '%s\n' "${list_line}" | as_root tee "${APT_LIST_FILE}" >/dev/null
}

# apt-get has no built-in wait for the package lists lock, which background system updates hold.
apt_update_waiting() {
  local err_file="${TMP_DIR}/apt-update.err"
  local start_sec="${SECONDS}" announced=0

  while true; do
    if as_root env LC_ALL=C apt-get update "$@" </dev/null 2>"${err_file}"; then
      cat "${err_file}" >&2
      return 0
    fi
    if ! grep -Fq 'Could not get lock' "${err_file}" \
      || [ $((SECONDS - start_sec)) -ge "${APT_LOCK_TIMEOUT_SEC}" ]; then
      cat "${err_file}" >&2
      return 1
    fi
    if [ "${announced}" -eq 0 ]; then
      say "Another package update is running; waiting up to ${APT_LOCK_TIMEOUT_SEC}s for it to finish ..."
      announced=1
    fi
    sleep "${APT_LOCK_POLL_SEC}"
  done
}

apt_install_atlas() {
  as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y atlas \
    -o "Acquire::Retries=${APT_INSTALL_RETRIES}" -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT_SEC}" </dev/null
}

install_atlas_package() {
  say "Updating Atlas APT index ..."
  apt_update_waiting \
    -o Dir::Etc::sourcelist=sources.list.d/atlas.list \
    -o Dir::Etc::sourceparts=- \
    -o APT::Get::List-Cleanup=0 \
    -o Acquire::Retries=3 \
    -o Acquire::http::No-Cache=true \
    -o Acquire::https::No-Cache=true \
    || die "Failed to update the Atlas APT index. Check the apt errors above, then re-run this installer."

  say "Installing atlas package ..."
  if apt_install_atlas; then
    return 0
  fi

  # A fresh system may have empty or stale distro indexes, so dependencies cannot be resolved yet.
  say "First attempt failed; refreshing the system package lists and trying once more ..."
  apt_update_waiting -o Acquire::Retries=3 \
    || warn "Refreshing the system package lists reported errors; trying the install anyway."
  apt_install_atlas \
    || die "Failed to install atlas package. Check the apt errors above, then re-run this installer."
}

configure_auto_upgrade() {
  local ua_status=""

  case "${AUTO_UPGRADE}" in
    daily)
      say "Configuring daily automatic upgrades via unattended-upgrades ..."
      printf '%s\n' 'Unattended-Upgrade::Allowed-Origins { "Atlas:stable"; };' \
        | as_root tee "${UNATTENDED_CONF_FILE}" >/dev/null
      if command -v dpkg-query >/dev/null 2>&1; then
        ua_status="$(dpkg-query -W -f='${Status}' unattended-upgrades </dev/null 2>/dev/null || true)"
        case "${ua_status}" in
          *"install ok installed"*) ;;
          *)
            say "Tip: 'unattended-upgrades' does not appear to be installed."
            say "     To enable daily upgrades, run: sudo apt-get install -y unattended-upgrades"
            ;;
        esac
      fi
      ;;
    frequent)
      say "Configuring frequent automatic upgrades (every 30 min) via systemd timer ..."
      cat <<'EOF' | as_root tee "${UPGRADE_SERVICE_FILE}" >/dev/null
[Unit]
Description=Upgrade Atlas from signed APT repository
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=DEBIAN_FRONTEND=noninteractive
ExecStart=/usr/bin/apt-get update -o Dir::Etc::sourcelist=sources.list.d/atlas.list -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 -o Acquire::Retries=3 -o Acquire::http::No-Cache=true -o Acquire::https::No-Cache=true
ExecStart=/usr/bin/apt-get install -y --only-upgrade atlas -o Acquire::Retries=3
EOF
      cat <<'EOF' | as_root tee "${UPGRADE_TIMER_FILE}" >/dev/null
[Unit]
Description=Periodic Atlas APT upgrade check

[Timer]
OnBootSec=5min
OnUnitActiveSec=30min
Persistent=true

[Install]
WantedBy=timers.target
EOF
      if command -v systemctl >/dev/null 2>&1; then
        as_root systemctl daemon-reload </dev/null
        as_root systemctl enable --now atlas-apt-upgrade.timer </dev/null
      else
        warn "systemctl not found; wrote timer units but could not enable atlas-apt-upgrade.timer."
      fi
      ;;
    none)
      say "Skipping automatic upgrade configuration (--auto-upgrade none)."
      ;;
  esac
}

ensure_user_service() {
  if ! command -v systemctl >/dev/null 2>&1; then
    warn "systemctl not found; skipping atlas.service startup."
    return 0
  fi

  if [ "$(id -u)" -eq 0 ] && { [ -z "${TARGET_USER}" ] || [ "${TARGET_USER}" = "root" ]; }; then
    say "Note: Running as root without SUDO_USER; skipping user systemd service start."
    say "      Log in as a regular user and run: systemctl --user enable --now atlas.service"
    return 0
  fi

  if run_user_systemctl daemon-reload >/dev/null 2>&1 \
    && run_user_systemctl enable --now atlas.service >/dev/null 2>&1; then
    say "User service atlas.service is enabled and started for '${TARGET_USER}'."
  else
    say "Note: No active user systemd session bus for '${TARGET_USER}' right now."
    say "      atlas.service is enabled globally and will start on next login,"
    say "      or run manually: systemctl --user enable --now atlas.service"
  fi
}

wait_for_health() {
  local url="http://127.0.0.1:${PORT}/device"
  local elapsed=0
  local code=""

  say "Waiting up to ${HEALTH_TIMEOUT_SEC}s for Atlas at ${url} ..."
  while [ "${elapsed}" -lt "${HEALTH_TIMEOUT_SEC}" ]; do
    code="$(curl -sS --max-time 2 -o /dev/null -w '%{http_code}' "${url}" </dev/null 2>/dev/null || true)"
    if [ "${code}" = "200" ]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done

  return 1
}

setup_voice() {
  local base="http://127.0.0.1:${PORT}"
  local install_url="${base}/api/v1/voice/install"
  local status_url="${base}/api/v1/voice/status"
  local start_sec=0
  local install_body="" install_ready=""
  local body="" local_ready="" installing="" stage="" pct="" err=""
  local last_stage="" last_pct=""

  if [ "${VOICE_MODE}" = "none" ]; then
    VOICE_SUMMARY="skipped (--voice none)"
    return 0
  fi

  if ! wait_for_health; then
    warn "Atlas did not respond with HTTP 200 within ${HEALTH_TIMEOUT_SEC}s; skipping voice model setup."
    VOICE_SUMMARY="deferred (Atlas HTTP endpoint not ready yet)"
    return 0
  fi

  if ! install_body="$(curl -fsS --max-time 10 -X POST "${install_url}" </dev/null 2>/dev/null)"; then
    warn "Failed to trigger voice model installation at ${install_url}."
    VOICE_SUMMARY="failed to trigger (retry from Web UI)"
    return 0
  fi

  if [ "${VOICE_MODE}" = "background" ]; then
    install_ready="$(json_bool_field "${install_body}" "ready")"
    if [ "${install_ready}" = "true" ]; then
      say "Offline voice model is already ready."
      VOICE_SUMMARY="ready"
    else
      say "Offline SenseVoice-Small (~230 MB) voice model download started in the background."
      say "Installation is complete and does not wait for the download to finish."
      VOICE_SUMMARY="downloading in background (~230 MB SenseVoice-Small)"
    fi
    return 0
  fi

  say "Waiting for offline SenseVoice-Small (~230 MB) voice model download ..."
  start_sec="${SECONDS}"
  while [ $((SECONDS - start_sec)) -le "${VOICE_WAIT_TIMEOUT_SEC}" ]; do
    body="$(curl -fsS --max-time 10 "${status_url}" </dev/null 2>/dev/null || true)"
    if [ -n "${body}" ]; then
      local_ready="$(json_bool_field "${body}" "localReady")"
      installing="$(json_bool_field "${body}" "installing")"
      stage="$(json_str_field "${body}" "stage")"
      pct="$(json_int_field "${body}" "pct")"
      err="$(json_str_field "${body}" "error")"

      if [ "${stage}" != "${last_stage}" ] || [ "${pct}" != "${last_pct}" ]; then
        if [ -n "${stage}" ] || [ -n "${pct}" ]; then
          say "  Voice status: ${stage:-working}${pct:+ (${pct}%)}"
        fi
        last_stage="${stage}"
        last_pct="${pct}"
      fi

      if [ "${local_ready}" = "true" ]; then
        say "Offline voice model is ready."
        VOICE_SUMMARY="ready"
        return 0
      fi

      if [ -n "${err}" ] && [ "${installing}" != "true" ]; then
        warn "Voice model installation reported an error: ${err}"
        VOICE_SUMMARY="warning: ${err}"
        return 0
      fi
    fi

    if [ $((SECONDS - start_sec)) -ge "${VOICE_WAIT_TIMEOUT_SEC}" ]; then
      break
    fi
    sleep "${VOICE_POLL_INTERVAL_SEC}"
  done

  warn "Timed out after ${VOICE_WAIT_TIMEOUT_SEC}s waiting for offline voice model; it may continue in the background."
  VOICE_SUMMARY="still downloading (timed out waiting)"
}

print_summary() {
  local version="unknown"
  if command -v dpkg-query >/dev/null 2>&1; then
    version="$(dpkg-query -W -f='${Version}' atlas </dev/null 2>/dev/null || true)"
    [ -n "${version}" ] || version="unknown"
  fi

  say ""
  say "Atlas installation summary"
  say "  Version:      ${version}"
  say "  APT URL:      ${EFFECTIVE_APT_URL}"
  say "  APT source:   ${SELECTED_SOURCE_LABEL}"
  say "  Auto-upgrade: ${AUTO_UPGRADE}"
  say "  Voice model:  ${VOICE_SUMMARY}"
  say "  Web UI:       http://127.0.0.1:${PORT}/device"
}

main() {
  parse_args "$@"

  if [ "${DRY_RUN}" -eq 1 ]; then
    print_dry_run
    exit 0
  fi

  check_environment
  detect_target_user
  select_fastest_apt_source
  install_apt_repo
  install_atlas_package
  configure_auto_upgrade
  ensure_user_service
  setup_voice
  print_summary
}

main "$@"
