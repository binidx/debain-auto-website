#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"
DEFAULT_BACKEND_HOST="127.0.0.1"

DOMAIN=""
BACKEND_HOST="${DEFAULT_BACKEND_HOST}"
BACKEND_PORT=""
CERTBOT_EMAIL=""
ENABLE_HTTPS="yes"
ENABLE_REDIRECT="yes"
CHECK_DNS_FIRST="yes"

log() {
  local level="$1"
  shift
  printf '[%s] %s\n' "$level" "$*"
}

info() {
  log INFO "$@"
}

warn() {
  log WARN "$@" >&2
}

error() {
  log ERROR "$@" >&2
}

fail() {
  error "$@"
  exit 1
}

trap 'error "Command failed at line ${LINENO}: ${BASH_COMMAND}"' ERR

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    fail "Please run as root: sudo bash ${SCRIPT_NAME}"
  fi
}

require_debian() {
  if [[ ! -r /etc/os-release ]]; then
    fail "Cannot detect operating system."
  fi

  # shellcheck disable=SC1091
  source /etc/os-release
  if [[ "${ID:-}" != "debian" ]]; then
    fail "This script currently supports Debian only. Detected: ${PRETTY_NAME:-unknown}"
  fi

  command -v systemctl >/dev/null 2>&1 || fail "systemctl is required but not found."
}

require_nginx() {
  command -v nginx >/dev/null 2>&1 || fail "nginx is required but not found."
}

require_certbot() {
  command -v certbot >/dev/null 2>&1 || fail "certbot is required but not found."
}

prompt_non_empty() {
  local prompt_text="$1"
  local __resultvar="$2"
  local input=""

  while true; do
    read -r -p "${prompt_text}: " input
    input="${input//[$'\r\n']/}"
    if [[ -n "${input}" ]]; then
      printf -v "${__resultvar}" '%s' "${input}"
      return 0
    fi
    warn "This value cannot be empty."
  done
}

prompt_with_default() {
  local prompt_text="$1"
  local default_value="$2"
  local __resultvar="$3"
  local input=""

  read -r -p "${prompt_text} [${default_value}]: " input
  input="${input//[$'\r\n']/}"
  if [[ -z "${input}" ]]; then
    input="${default_value}"
  fi
  printf -v "${__resultvar}" '%s' "${input}"
}

ask_yes_no() {
  local prompt_text="$1"
  local default_value="$2"
  local answer=""
  local normalized=""

  while true; do
    if [[ "${default_value}" == "yes" ]]; then
      read -r -p "${prompt_text} [Y/n]: " answer
    else
      read -r -p "${prompt_text} [y/N]: " answer
    fi

    answer="${answer//[$'\r\n']/}"
    if [[ -z "${answer}" ]]; then
      normalized="${default_value}"
    else
      normalized="$(printf '%s' "${answer}" | tr '[:upper:]' '[:lower:]')"
    fi

    case "${normalized}" in
      y|yes) return 0 ;;
      n|no) return 1 ;;
      *)
        warn "Please answer yes or no."
        ;;
    esac
  done
}

is_valid_domain() {
  local value="$1"
  [[ "${value}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

prompt_domain() {
  local label="$1"

  while true; do
    prompt_non_empty "${label}" DOMAIN
    DOMAIN="$(printf '%s' "${DOMAIN}" | tr '[:upper:]' '[:lower:]')"
    if is_valid_domain "${DOMAIN}"; then
      return 0
    fi
    warn "Invalid domain format. Example: ai.binidx.site"
  done
}

prompt_port() {
  while true; do
    prompt_non_empty "Step 2/7 - Enter the backend service port" BACKEND_PORT
    if [[ "${BACKEND_PORT}" =~ ^[0-9]+$ ]] && (( BACKEND_PORT >= 1 && BACKEND_PORT <= 65535 )); then
      return 0
    fi
    warn "Port must be a number between 1 and 65535."
  done
}

prompt_backend_host() {
  prompt_with_default "Step 3/7 - Enter the backend host" "${DEFAULT_BACKEND_HOST}" BACKEND_HOST
}

prompt_email() {
  read -r -p "Step 4/7 - Enter the Let's Encrypt email (leave blank to skip): " CERTBOT_EMAIL
  CERTBOT_EMAIL="${CERTBOT_EMAIL//[$'\r\n']/}"
}

prompt_https_options() {
  if ask_yes_no "Step 5/7 - Enable HTTPS with Let's Encrypt?" "yes"; then
    ENABLE_HTTPS="yes"
    if ask_yes_no "Step 6/7 - Redirect all HTTP traffic to HTTPS?" "yes"; then
      ENABLE_REDIRECT="yes"
    else
      ENABLE_REDIRECT="no"
    fi
  else
    ENABLE_HTTPS="no"
    ENABLE_REDIRECT="no"
  fi

  if ask_yes_no "Step 7/7 - Before making changes, check whether DNS already points to this server?" "yes"; then
    CHECK_DNS_FIRST="yes"
  else
    CHECK_DNS_FIRST="no"
  fi
}

print_install_summary() {
  cat <<EOF

Install summary
  Domain:          ${DOMAIN}
  Backend host:    ${BACKEND_HOST}
  Backend port:    ${BACKEND_PORT}
  Enable HTTPS:    ${ENABLE_HTTPS}
  Force redirect:  ${ENABLE_REDIRECT}
  DNS pre-check:   ${CHECK_DNS_FIRST}
  Certbot email:   ${CERTBOT_EMAIL:-<skipped>}

EOF
}

get_public_ip() {
  local ip=""
  local url=""

  for url in \
    "https://api.ipify.org" \
    "https://ifconfig.me/ip" \
    "https://checkip.amazonaws.com"; do
    if ip="$(curl -4fsS --max-time 8 "${url}" 2>/dev/null | tr -d '[:space:]')"; then
      if [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf '%s\n' "${ip}"
        return 0
      fi
    fi
  done

  ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  if [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s\n' "${ip}"
    return 0
  fi

  return 1
}

dns_points_to_server() {
  local public_ip="$1"
  local resolved_ips=""

  resolved_ips="$(getent ahostsv4 "${DOMAIN}" 2>/dev/null | awk '{print $1}' | sort -u)"
  if [[ -z "${resolved_ips}" ]]; then
    warn "The domain does not currently resolve to any IPv4 address from this server."
    return 1
  fi

  while IFS= read -r ip; do
    if [[ "${ip}" == "${public_ip}" ]]; then
      return 0
    fi
  done <<< "${resolved_ips}"

  warn "Resolved IPv4 for ${DOMAIN}: $(printf '%s' "${resolved_ips}" | paste -sd ',' -)"
  warn "Detected server IPv4: ${public_ip}"
  return 1
}

check_dns_or_confirm() {
  local public_ip=""

  if [[ "${CHECK_DNS_FIRST}" != "yes" ]]; then
    warn "Skipping DNS pre-check because you chose to skip it."
    return 0
  fi

  if ! public_ip="$(get_public_ip)"; then
    warn "Unable to determine this server's public IPv4 automatically."
    if ask_yes_no "Continue without DNS verification?" "no"; then
      return 0
    fi
    fail "DNS check aborted."
  fi

  if dns_points_to_server "${public_ip}"; then
    info "DNS check passed: ${DOMAIN} resolves to ${public_ip}."
    return 0
  fi

  warn "DNS does not appear to point to this server yet."
  if ask_yes_no "Continue anyway?" "no"; then
    return 0
  fi

  fail "Please update DNS first, then rerun the script."
}

check_backend_port_or_confirm() {
  if ss -lnt 2>/dev/null | grep -Eq "[:.]${BACKEND_PORT}[[:space:]]"; then
    info "Backend port ${BACKEND_PORT} is listening."
    return 0
  fi

  warn "No listening socket was detected on port ${BACKEND_PORT}."
  if ask_yes_no "Continue anyway?" "no"; then
    return 0
  fi

  fail "Please start your backend service first, then rerun the script."
}

install_packages() {
  info "Installing required packages..."
  apt-get update
  apt-get install -y nginx certbot python3-certbot-nginx curl
  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl start nginx
}

nginx_test_and_reload() {
  nginx -t
  systemctl reload nginx
}

write_nginx_config() {
  local config_path="/etc/nginx/sites-available/${DOMAIN}"
  local enabled_path="/etc/nginx/sites-enabled/${DOMAIN}"
  local timestamp=""

  timestamp="$(date +%Y%m%d%H%M%S)"
  if [[ -f "${config_path}" ]]; then
    cp "${config_path}" "${config_path}.bak.${timestamp}"
    warn "Existing config backed up to ${config_path}.bak.${timestamp}"
  fi

  cat > "${config_path}" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location / {
        proxy_pass http://${BACKEND_HOST}:${BACKEND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }
}
EOF

  ln -sfn "${config_path}" "${enabled_path}"
  nginx_test_and_reload
  info "Nginx config written to ${config_path}"
}

issue_certificate() {
  local certbot_args=(
    --nginx
    -d "${DOMAIN}"
    --non-interactive
    --agree-tos
  )

  if [[ -n "${CERTBOT_EMAIL}" ]]; then
    certbot_args+=(--email "${CERTBOT_EMAIL}")
  else
    certbot_args+=(--register-unsafely-without-email)
  fi

  if [[ "${ENABLE_REDIRECT}" == "yes" ]]; then
    certbot_args+=(--redirect)
  else
    certbot_args+=(--no-redirect)
  fi

  info "Requesting Let's Encrypt certificate for ${DOMAIN}..."
  certbot "${certbot_args[@]}"
  systemctl enable certbot.timer >/dev/null 2>&1 || true
  systemctl start certbot.timer >/dev/null 2>&1 || true
}

print_install_verification() {
  local http_status=""
  local https_status=""

  http_status="$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' "http://${DOMAIN}/" || true)"
  printf '\nVerification\n'
  printf '  HTTP check:   %s\n' "${http_status:-unavailable}"

  if [[ "${ENABLE_HTTPS}" == "yes" ]]; then
    https_status="$(curl -sS -o /dev/null -w '%{http_code}' "https://${DOMAIN}/" || true)"
    printf '  HTTPS check:  %s\n' "${https_status:-unavailable}"
    printf '  Renew timer:  %s\n' "$(systemctl is-enabled certbot.timer 2>/dev/null || printf 'unknown')"
    printf '  Next timer:   %s\n' "$(systemctl list-timers --all 2>/dev/null | grep 'certbot.timer' | awk '{$1=$1; print}' || printf 'not found')"
    printf '\n'
    certbot certificates | sed -n "/Certificate Name: ${DOMAIN}/,+6p" || true
  fi
}

backup_path_for_removal() {
  local original_path="$1"
  local timestamp=""

  timestamp="$(date +%Y%m%d%H%M%S)"
  printf '%s.removed.%s\n' "${original_path}" "${timestamp}"
}

cert_exists() {
  certbot certificates 2>/dev/null | grep -Fq "Certificate Name: ${DOMAIN}"
}

delete_certificate_if_requested() {
  if ! ask_yes_no "Also delete the Let's Encrypt certificate for ${DOMAIN}?" "no"; then
    info "Keeping existing certificate."
    return 0
  fi

  require_certbot
  if ! cert_exists; then
    warn "No certbot certificate named ${DOMAIN} was found."
    return 0
  fi

  certbot delete --non-interactive --cert-name "${DOMAIN}"
  info "Deleted certificate ${DOMAIN}."
}

run_uninstall() {
  local config_path=""
  local enabled_path=""
  local backup_path=""

  require_nginx
  prompt_domain "Step 1/2 - Enter the domain to uninstall"
  config_path="/etc/nginx/sites-available/${DOMAIN}"
  enabled_path="/etc/nginx/sites-enabled/${DOMAIN}"

  printf '\nUninstall summary\n'
  printf '  Domain:       %s\n' "${DOMAIN}"
  printf '  Config file:  %s\n' "${config_path}"
  printf '  Enabled link: %s\n\n' "${enabled_path}"

  if ! ask_yes_no "Proceed with uninstall for ${DOMAIN}?" "no"; then
    fail "Aborted by user."
  fi

  if [[ -L "${enabled_path}" || -e "${enabled_path}" ]]; then
    rm -f "${enabled_path}"
    info "Removed enabled site link ${enabled_path}"
  else
    warn "No enabled site link found for ${DOMAIN}"
  fi

  if [[ -f "${config_path}" ]]; then
    backup_path="$(backup_path_for_removal "${config_path}")"
    cp "${config_path}" "${backup_path}"
    rm -f "${config_path}"
    info "Removed site config ${config_path}"
    info "Backup saved to ${backup_path}"
  else
    warn "No site config found for ${DOMAIN}"
  fi

  nginx_test_and_reload
  delete_certificate_if_requested
  info "Uninstall finished for ${DOMAIN}."
}

collect_backups() {
  local pattern="/etc/nginx/sites-available/${DOMAIN}.bak.*"
  local matches=()
  local path=""

  shopt -s nullglob
  for path in ${pattern}; do
    matches+=("${path}")
  done
  shopt -u nullglob

  if (( ${#matches[@]} == 0 )); then
    return 1
  fi

  printf '%s\n' "${matches[@]}" | sort -r
}

choose_backup_path() {
  local backups=()
  local i=0
  local input=""

  mapfile -t backups < <(collect_backups) || fail "No backups found for ${DOMAIN}."

  printf '\nAvailable backups for %s\n' "${DOMAIN}"
  for (( i = 0; i < ${#backups[@]}; i++ )); do
    printf '  %d) %s\n' "$((i + 1))" "${backups[$i]}"
  done
  printf '\n'

  while true; do
    read -r -p "Select a backup number to restore [1]: " input
    input="${input//[$'\r\n']/}"
    if [[ -z "${input}" ]]; then
      SELECTED_BACKUP="${backups[0]}"
      return 0
    fi

    if [[ "${input}" =~ ^[0-9]+$ ]] && (( input >= 1 && input <= ${#backups[@]} )); then
      SELECTED_BACKUP="${backups[$((input - 1))]}"
      return 0
    fi

    warn "Please enter a valid number from the list."
  done
}

run_rollback() {
  local config_path=""
  local enabled_path=""
  local rollback_backup=""
  local restore_timestamp=""

  require_nginx
  prompt_domain "Step 1/2 - Enter the domain to roll back"
  config_path="/etc/nginx/sites-available/${DOMAIN}"
  enabled_path="/etc/nginx/sites-enabled/${DOMAIN}"
  choose_backup_path

  printf '\nRollback summary\n'
  printf '  Domain:           %s\n' "${DOMAIN}"
  printf '  Selected backup:  %s\n\n' "${SELECTED_BACKUP}"

  if ! ask_yes_no "Restore this backup now?" "no"; then
    fail "Aborted by user."
  fi

  if [[ -f "${config_path}" ]]; then
    restore_timestamp="$(date +%Y%m%d%H%M%S)"
    rollback_backup="${config_path}.rollback-before-restore.${restore_timestamp}"
    cp "${config_path}" "${rollback_backup}"
    info "Current config backed up to ${rollback_backup}"
  fi

  cp "${SELECTED_BACKUP}" "${config_path}"
  ln -sfn "${config_path}" "${enabled_path}"
  nginx_test_and_reload
  info "Rollback finished for ${DOMAIN}."
}

run_install() {
  prompt_domain "Step 1/7 - Enter the domain to publish"
  prompt_port
  prompt_backend_host
  prompt_email
  prompt_https_options
  print_install_summary

  if ! ask_yes_no "Apply this install configuration now?" "yes"; then
    fail "Aborted by user."
  fi

  install_packages
  check_dns_or_confirm
  check_backend_port_or_confirm
  write_nginx_config

  if [[ "${ENABLE_HTTPS}" == "yes" ]]; then
    issue_certificate
  fi

  print_install_verification
  info "Install finished for ${DOMAIN}."
}

choose_mode() {
  local input=""

  cat <<'EOF'
Debian Nginx + Certbot Manager

Choose one mode:
  1) install   - Create or update a reverse proxy site and optional HTTPS
  2) uninstall - Remove a site and optionally delete its certificate
  3) rollback  - Restore a previous nginx site backup for one domain
EOF

  while true; do
    read -r -p "Enter mode [install/uninstall/rollback]: " input
    input="$(printf '%s' "${input}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"

    case "${input}" in
      1|install)
        MODE="install"
        return 0
        ;;
      2|uninstall)
        MODE="uninstall"
        return 0
        ;;
      3|rollback)
        MODE="rollback"
        return 0
        ;;
      *)
        warn "Please enter install, uninstall, or rollback."
        ;;
    esac
  done
}

main() {
  require_root
  require_debian
  choose_mode

  case "${MODE}" in
    install)
      run_install
      ;;
    uninstall)
      run_uninstall
      ;;
    rollback)
      run_rollback
      ;;
    *)
      fail "Unsupported mode: ${MODE}"
      ;;
  esac
}

main "$@"
