#!/usr/bin/env bash
# ==============================================================================
# Stalwart Mail Server - Complete All-in-One Automated Installer & Domain Setup
#
# This single script:
# 1. Installs Stalwart Mail Server (Community Edition) and dependencies.
# 2. Configures and bootstraps the primary domain & admin account unattended.
# 3. Creates any additional domains requested with automatic DKIM key management.
# 4. Creates email accounts (mailboxes) for all specified domains.
# 5. Displays the exact DNS records (A, MX, SPF, DKIM, DMARC, rDNS) required
#    for 100% email deliverability without spam folder issues.
# 6. Saves all generated credentials to /root/stalwart-credentials.txt (chmod 600).
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# DEFAULT CONFIGURATION
# You can edit these values or pass them via command-line flags.
# ------------------------------------------------------------------------------
HOSTNAME="${HOSTNAME:-}"                     # e.g., mail.example.com
PRIMARY_DOMAIN="${PRIMARY_DOMAIN:-}"         # e.g., example.com
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"         # Left blank = auto-generated
ENABLE_ACME="${ENABLE_ACME:-false}"          # true = auto TLS via Let's Encrypt
PORT_HTTP="8080"                             # Management / Bootstrap HTTP port

# List of additional domains to configure (space-separated)
# Example: ADDITIONAL_DOMAINS=("company.com" "anotherdomain.org")
ADDITIONAL_DOMAINS=()

# List of email accounts to create in format "user:password@domain" or "user@domain" (auto-generate password)
# Example: ACCOUNTS=("info@example.com" "sales:SecretPass123!@company.com" "support@anotherdomain.org")
ACCOUNTS=()

# ------------------------------------------------------------------------------
# Colors & Formatting
# ------------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color

log_info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
log_succ()  { echo -e "${GREEN}[OK]${NC}   $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()   { echo -e "${RED}[ERR]${NC}  $*"; }
log_step()  { echo -e "\n${BOLD}${BLUE}====> $*${NC}"; }

# ------------------------------------------------------------------------------
# Help / Usage
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
Usage: sudo $0 [OPTIONS]

Options:
  --hostname <fqdn>           Mail server hostname (e.g. mail.example.com)
  --primary-domain <domain>   Primary domain for Stalwart (e.g. example.com)
  --admin-password <pass>     Admin account password (randomly generated if omitted)
  --domains <d1,d2,...>       Comma-separated list of additional domains
  --accounts <u1@d1,u2:p@d2>  Comma-separated list of email accounts to create
                              (Use 'user@domain' or 'user:password@domain')
  --enable-acme               Enable Let's Encrypt automatic TLS provisioning
  -h, --help                  Show this help message

Examples:
  # Quick interactive setup:
  sudo $0

  # Fully automated one-liner:
  sudo $0 \\
    --hostname mail.example.com \\
    --primary-domain example.com \\
    --admin-password "SuperSecretPass123!" \\
    --domains "company.org,anotherdomain.net" \\
    --accounts "admin@example.com,info@company.org,support:SupportPass456!@anotherdomain.net" \\
    --enable-acme
EOF
    exit 0
}

# ------------------------------------------------------------------------------
# Parse CLI Arguments
# ------------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --hostname)
                HOSTNAME="$2"
                shift 2
                ;;
            --primary-domain)
                PRIMARY_DOMAIN="$2"
                shift 2
                ;;
            --admin-password)
                ADMIN_PASSWORD="$2"
                shift 2
                ;;
            --domains)
                IFS=',' read -r -a ADDITIONAL_DOMAINS <<< "$2"
                shift 2
                ;;
            --accounts)
                IFS=',' read -r -a ACCOUNTS <<< "$2"
                shift 2
                ;;
            --enable-acme)
                ENABLE_ACME="true"
                shift
                ;;
            -h|--help)
                show_help
                ;;
            *)
                log_err "Unknown argument: $1"
                show_help
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
generate_password() {
    openssl rand -base64 16 | tr -dc 'a-zA-Z0-9!@#%^&*' | head -c 16
}

get_public_ip() {
    local ip
    ip=$(curl -4s --max-time 5 https://api.ipify.org 2>/dev/null || \
         curl -4s --max-time 5 https://ifconfig.me 2>/dev/null || \
         hostname -I 2>/dev/null | awk '{print $1}' || echo "YOUR_SERVER_IP")
    echo "$ip"
}

# ------------------------------------------------------------------------------
# Validation & Interactive Prompts (if needed)
# ------------------------------------------------------------------------------
check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_err "This script must be run as root (use sudo)."
        exit 1
    fi
}

prompt_inputs() {
    if [[ -z "$HOSTNAME" ]]; then
        read -rp "Enter mail server hostname (e.g. mail.example.com): " HOSTNAME
    fi
    if [[ -z "$PRIMARY_DOMAIN" ]]; then
        # Default to domain portion of hostname if applicable
        local guessed_domain
        guessed_domain=$(echo "$HOSTNAME" | sed -E 's/^[^.]+\.//')
        read -rp "Enter primary domain [${guessed_domain}]: " input_domain
        PRIMARY_DOMAIN="${input_domain:-$guessed_domain}"
    fi
    if [[ -z "$ADMIN_PASSWORD" ]]; then
        local gen_pass
        gen_pass=$(generate_password)
        read -rp "Enter admin password [Press Enter to use generated: ${gen_pass}]: " input_pass
        ADMIN_PASSWORD="${input_pass:-$gen_pass}"
    fi
}

# ------------------------------------------------------------------------------
# Install Prerequisites
# ------------------------------------------------------------------------------
install_prerequisites() {
    log_step "Step 1: Installing Required Packages"
    
    local missing=()
    for cmd in curl jq openssl tar systemctl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_info "Installing missing utilities: ${missing[*]}"
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq && apt-get install -y -qq curl jq openssl tar
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y -q curl jq openssl tar
        elif command -v yum >/dev/null 2>&1; then
            yum install -y -q curl jq openssl tar
        elif command -v pacman >/dev/null 2>&1; then
            pacman -Sy --noconfirm curl jq openssl tar
        else
            log_warn "Could not detect package manager. Please ensure curl, jq, openssl, tar are installed."
        fi
    fi
    log_succ "All system dependencies verified."
}

# ------------------------------------------------------------------------------
# Install Stalwart
# ------------------------------------------------------------------------------
install_stalwart() {
    log_step "Step 2: Installing Stalwart Mail Server"

    # Stop any existing running service if needed
    if systemctl is-active --quiet stalwart 2>/dev/null; then
        log_info "Stalwart service is currently running. Stopping for reconfiguration..."
        systemctl stop stalwart
    fi

    # Check if Stalwart is already installed
    if ! command -v stalwart >/dev/null 2>&1 && [[ ! -f /usr/local/bin/stalwart ]]; then
        log_info "Downloading and running official Stalwart installer..."
        # If we have install.sh in current dir, use it; otherwise fetch from stalw.art
        if [[ -f "$(dirname "$0")/install.sh" ]]; then
            bash "$(dirname "$0")/install.sh"
        elif [[ -f "./install.sh" ]]; then
            bash "./install.sh"
        else
            curl -sSf https://stalw.art/install.sh | sh
        fi
    else
        log_info "Stalwart binary already present at $(command -v stalwart || echo /usr/local/bin/stalwart)."
    fi

    # Verify directories
    mkdir -p /etc/stalwart /var/lib/stalwart /var/log/stalwart
    if id -u stalwart >/dev/null 2>&1; then
        chown -R stalwart:stalwart /etc/stalwart /var/lib/stalwart /var/log/stalwart 2>/dev/null || true
    fi

    log_succ "Stalwart installation ready."
}

# ------------------------------------------------------------------------------
# Bootstrap Stalwart Unattended via JMAP API
# ------------------------------------------------------------------------------
bootstrap_stalwart() {
    log_step "Step 3: Bootstrapping Primary Domain & Admin Credentials"

    local env_file="/etc/stalwart/stalwart.env"
    local config_file="/etc/stalwart/config.json"

    # Pin the admin recovery credential in stalwart.env
    log_info "Setting temporary bootstrap credentials..."
    mkdir -p /etc/stalwart
    cat > "$env_file" <<EOF
STALWART_RECOVERY_MODE=true
STALWART_RECOVERY_MODE_PORT=${PORT_HTTP}
STALWART_RECOVERY_ADMIN=admin:${ADMIN_PASSWORD}
STALWART_HOSTNAME=${HOSTNAME}
EOF
    chmod 0640 "$env_file"
    if id -u stalwart >/dev/null 2>&1; then
        chown root:stalwart "$env_file"
    fi

    # Start or restart stalwart in recovery/bootstrap mode
    log_info "Starting Stalwart in bootstrap mode..."
    systemctl restart stalwart || systemctl start stalwart

    # Wait for recovery listener to be responsive
    local max_retries=30
    local retry=0
    local ready=false
    log_info "Waiting for bootstrap API on 127.0.0.1:${PORT_HTTP}..."
    while [[ $retry -lt $max_retries ]]; do
        if curl -s -u "admin:${ADMIN_PASSWORD}" "http://127.0.0.1:${PORT_HTTP}/jmap" >/dev/null 2>&1; then
            ready=true
            break
        fi
        sleep 1
        ((retry++))
    done

    if [[ "$ready" != "true" ]]; then
        log_err "Stalwart bootstrap listener failed to respond within ${max_retries} seconds."
        log_err "Check service logs: journalctl -u stalwart -n 50"
        exit 1
    fi
    log_succ "Stalwart bootstrap service is active."

    # Fetch bootstrap object ID
    log_info "Retrieving bootstrap object..."
    local get_boot_payload
    get_boot_payload=$(cat <<EOF
{
  "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
  "methodCalls": [
    ["x:Bootstrap/get", { "accountId": "0" }, "get-boot"]
  ]
}
EOF
)
    local boot_res
    boot_res=$(curl -s -u "admin:${ADMIN_PASSWORD}" \
        -H "Content-Type: application/json" \
        -d "$get_boot_payload" \
        "http://127.0.0.1:${PORT_HTTP}/jmap")

    local boot_id
    boot_id=$(echo "$boot_res" | jq -r '.methodResponses[0][1].list[0].id // empty')

    if [[ -z "$boot_id" ]]; then
        log_err "Failed to get bootstrap object ID. Response:"
        echo "$boot_res" | jq . || echo "$boot_res"
        exit 1
    fi
    log_info "Bootstrap object ID: ${boot_id}"

    # Send x:Bootstrap/set to configure default hostname, domain, storage, and admin credentials
    log_info "Configuring default domain '${PRIMARY_DOMAIN}' and hostname '${HOSTNAME}'..."
    local set_boot_payload
    set_boot_payload=$(cat <<EOF
{
  "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
  "methodCalls": [
    [
      "x:Bootstrap/set",
      {
        "accountId": "0",
        "update": {
          "${boot_id}": {
            "defaultHostname": "${HOSTNAME}",
            "defaultDomain": "${PRIMARY_DOMAIN}",
            "requestTlsCertificate": ${ENABLE_ACME},
            "generateDkimKeys": true,
            "publishMx": false
          }
        }
      },
      "set-boot"
    ]
  ]
}
EOF
)
    local set_res
    set_res=$(curl -s -u "admin:${ADMIN_PASSWORD}" \
        -H "Content-Type: application/json" \
        -d "$set_boot_payload" \
        "http://127.0.0.1:${PORT_HTTP}/jmap")

    local updated_id
    updated_id=$(echo "$set_res" | jq -r '.methodResponses[0][1].updated | keys[0] // empty')

    if [[ "$updated_id" != "$boot_id" ]]; then
        log_err "Bootstrap set failed. Server response:"
        echo "$set_res" | jq . || echo "$set_res"
        exit 1
    fi
    log_succ "Bootstrap completed successfully! Config file written to ${config_file}."

    # Update stalwart.env to normal mode
    cat > "$env_file" <<EOF
# Stalwart Environment
STALWART_HOSTNAME=${HOSTNAME}
STALWART_RECOVERY_MODE=false
EOF
    chmod 0640 "$env_file"
    if id -u stalwart >/dev/null 2>&1; then
        chown root:stalwart "$env_file"
    fi

    # Restart service into normal mode
    log_info "Restarting Stalwart in production mode..."
    systemctl restart stalwart

    # Wait for normal mode listener
    retry=0
    ready=false
    while [[ $retry -lt $max_retries ]]; do
        if curl -s -u "admin@${PRIMARY_DOMAIN}:${ADMIN_PASSWORD}" "http://127.0.0.1:${PORT_HTTP}/jmap" >/dev/null 2>&1; then
            ready=true
            break
        fi
        sleep 1
        ((retry++))
    done

    if [[ "$ready" != "true" ]]; then
        log_warn "Standard HTTP listener not reachable on port ${PORT_HTTP} yet. Checking service status..."
        systemctl status stalwart --no-pager || true
    else
        log_succ "Stalwart is now running in standard mode."
    fi
}

# ------------------------------------------------------------------------------
# Manage Additional Domains & Accounts via JMAP API
# ------------------------------------------------------------------------------
call_jmap() {
    local payload="$1"
    curl -s -u "admin@${PRIMARY_DOMAIN}:${ADMIN_PASSWORD}" \
        -H "Content-Type: application/json" \
        -d "$payload" \
        "http://127.0.0.1:${PORT_HTTP}/jmap"
}

get_domain_ids() {
    local payload
    payload=$(cat <<EOF
{
  "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
  "methodCalls": [
    ["x:Domain/query", { "accountId": "0" }, "q0"],
    ["x:Domain/get", { "accountId": "0", "#ids": { "resultOf": "q0", "name": "x:Domain/query", "path": "/ids" } }, "g0"]
  ]
}
EOF
)
    call_jmap "$payload"
}

provision_domains() {
    if [[ ${#ADDITIONAL_DOMAINS[@]} -eq 0 ]]; then
        return 0
    fi

    log_step "Step 4: Provisioning Additional Domains"

    local existing_domains_json
    existing_domains_json=$(get_domain_ids)

    for dom in "${ADDITIONAL_DOMAINS[@]}"; do
        dom=$(echo "$dom" | tr -d ' ' | tr '[:upper:]' '[:lower:]')
        [[ -z "$dom" ]] && continue
        if [[ "$dom" == "$PRIMARY_DOMAIN" ]]; then
            continue
        fi

        # Check if domain exists
        local exists
        exists=$(echo "$existing_domains_json" | jq -r --arg d "$dom" \
            '.methodResponses[] | select(.[0]=="x:Domain/get") | .[1].list[] | select(.name == $d) | .id // empty')

        if [[ -n "$exists" ]]; then
            log_info "Domain '${dom}' already exists (ID: ${exists}). Skipping creation."
            continue
        fi

        log_info "Creating domain '${dom}'..."
        local add_dom_payload
        add_dom_payload=$(cat <<EOF
{
  "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
  "methodCalls": [
    [
      "x:Domain/set",
      {
        "accountId": "0",
        "create": {
          "d_${dom//./_}": {
            "name": "${dom}",
            "enable": true,
            "certificateManagement": { "@type": "manual" },
            "dkimManagement": { "@type": "automatic" }
          }
        }
      },
      "set-domain"
    ]
  ]
}
EOF
)
        local dom_res
        dom_res=$(call_jmap "$add_dom_payload")
        local new_id
        new_id=$(echo "$dom_res" | jq -r '.methodResponses[0][1].created | to_entries[0].value.id // empty')

        if [[ -n "$new_id" ]]; then
            log_succ "Domain '${dom}' created successfully (ID: ${new_id})."
        else
            log_err "Failed to create domain '${dom}'. Response:"
            echo "$dom_res" | jq . || echo "$dom_res"
        fi
    done
}

provision_accounts() {
    log_step "Step 5: Provisioning Email Accounts"

    # Refresh domains map
    local domains_json
    domains_json=$(get_domain_ids)

    # Always ensure default admin user is listed in our output
    CREATED_ACCOUNTS+=("admin@${PRIMARY_DOMAIN} | Password: ${ADMIN_PASSWORD} (Role: Administrator)")

    if [[ ${#ACCOUNTS[@]} -eq 0 ]]; then
        log_info "No additional user accounts specified. You can add more anytime in the web admin."
        return 0
    fi

    for entry in "${ACCOUNTS[@]}"; do
        entry=$(echo "$entry" | tr -d ' ')
        [[ -z "$entry" ]] && continue

        local user_part=""
        local dom_part=""
        local pass_part=""

        if [[ "$entry" == *":"*"@"* ]]; then
            # Format: user:password@domain
            user_part=$(echo "$entry" | cut -d: -f1)
            pass_part=$(echo "$entry" | cut -d: -f2 | cut -d@ -f1)
            dom_part=$(echo "$entry" | cut -d@ -f2)
        elif [[ "$entry" == *"@"* ]]; then
            # Format: user@domain
            user_part=$(echo "$entry" | cut -d@ -f1)
            dom_part=$(echo "$entry" | cut -d@ -f2)
            pass_part=$(generate_password)
        else
            log_warn "Invalid account format '${entry}'. Expected user@domain or user:password@domain."
            continue
        fi

        user_part=$(echo "$user_part" | tr '[:upper:]' '[:lower:]')
        dom_part=$(echo "$dom_part" | tr '[:upper:]' '[:lower:]')

        # Find domain ID
        local dom_id
        dom_id=$(echo "$domains_json" | jq -r --arg d "$dom_part" \
            '.methodResponses[] | select(.[0]=="x:Domain/get") | .[1].list[] | select(.name == $d) | .id // empty')

        if [[ -z "$dom_id" ]]; then
            log_err "Domain '${dom_part}' not found on server for account '${user_part}@${dom_part}'. Skipping."
            continue
        fi

        log_info "Creating mailbox '${user_part}@${dom_part}'..."
        local add_acc_payload
        add_acc_payload=$(cat <<EOF
{
  "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
  "methodCalls": [
    [
      "x:Account/set",
      {
        "accountId": "0",
        "create": {
          "acc_${user_part}": {
            "@type": "User",
            "name": "${user_part}",
            "domainId": "${dom_id}",
            "description": "${user_part}@${dom_part}",
            "roles": { "@type": "User" },
            "credentials": [
              {
                "@type": "Password",
                "secret": "${pass_part}"
              }
            ]
          }
        }
      },
      "set-acc"
    ]
  ]
}
EOF
)
        local acc_res
        acc_res=$(call_jmap "$add_acc_payload")
        local new_acc_id
        new_acc_id=$(echo "$acc_res" | jq -r '.methodResponses[0][1].created | to_entries[0].value.id // empty')

        if [[ -n "$new_acc_id" ]]; then
            log_succ "Account '${user_part}@${dom_part}' created successfully."
            CREATED_ACCOUNTS+=("${user_part}@${dom_part} | Password: ${pass_part}")
        else
            log_err "Failed to create account '${user_part}@${dom_part}'. Response:"
            echo "$acc_res" | jq . || echo "$acc_res"
        fi
    done
}

# ------------------------------------------------------------------------------
# Extract DKIM & Output Complete DNS Configuration Guide
# ------------------------------------------------------------------------------
print_dns_and_summary() {
    log_step "Step 6: Generating DNS Records & Setup Summary"

    local server_ip
    server_ip=$(get_public_ip)

    # All active domains
    local all_domains=("$PRIMARY_DOMAIN" "${ADDITIONAL_DOMAINS[@]}")

    local report_file="/root/stalwart-credentials.txt"
    {
        echo "================================================================================"
        echo "STALWART MAIL SERVER - INSTALLATION & CREDENTIALS REPORT"
        echo "Generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo "Server Hostname: ${HOSTNAME}"
        echo "Server Public IP: ${server_ip}"
        echo "================================================================================"
        echo ""
        echo "--- WEB MANAGEMENT CONSOLE ---"
        echo "URL:      http://${server_ip}:${PORT_HTTP}/admin  (or https://${HOSTNAME}/admin)"
        echo "Username: admin@${PRIMARY_DOMAIN}"
        echo "Password: ${ADMIN_PASSWORD}"
        echo ""
        echo "--- EMAIL CLIENT CONNECTION SETTINGS ---"
        echo "IMAP Server:  ${HOSTNAME} (Port: 993, SSL/TLS)"
        echo "SMTP Server:  ${HOSTNAME} (Port: 465, SSL/TLS, or Port: 587, STARTTLS)"
        echo "POP3 Server:  ${HOSTNAME} (Port: 995, SSL/TLS)"
        echo "JMAP / Web:   http://${HOSTNAME}:${PORT_HTTP}/jmap"
        echo "Username:     Full email address (e.g. user@yourdomain.com)"
        echo ""
        echo "--- PROVISIONED EMAIL ACCOUNTS ---"
        for acc in "${CREATED_ACCOUNTS[@]}"; do
            echo "- ${acc}"
        done
        echo ""
        echo "================================================================================"
        echo "REQUIRED DNS RECORDS FOR EMAIL DELIVERABILITY"
        echo "Add these records in your DNS management console (Cloudflare, Namecheap, Route53, etc.)"
        echo "================================================================================"
    } > "$report_file"

    chmod 0600 "$report_file"

    # Display on screen and append to report
    cat "$report_file"

    for dom in "${all_domains[@]}"; do
        dom=$(echo "$dom" | tr -d ' ' | tr '[:upper:]' '[:lower:]')
        [[ -z "$dom" ]] && continue

        cat <<EOF | tee -a "$report_file"

--------------------------------------------------------------------------------
DNS RECORDS FOR DOMAIN: ${dom}
--------------------------------------------------------------------------------
1. Mail Server Host (A Record)
   Type:  A
   Host:  ${HOSTNAME%%.*} (or '${HOSTNAME}.')
   Value: ${server_ip}
   TTL:   300 / Auto

2. Mail Exchanger (MX Record)
   Type:     MX
   Host:     @ (or '${dom}.')
   Value:    ${HOSTNAME}.
   Priority: 10
   TTL:      300 / Auto

3. Sender Policy Framework (SPF Record)
   Type:  TXT
   Host:  @ (or '${dom}.')
   Value: v=spf1 mx ip4:${server_ip} ~all
   TTL:   300 / Auto

4. DMARC Policy (DMARC Record)
   Type:  TXT
   Host:  _dmarc (or '_dmarc.${dom}.')
   Value: v=DMARC1; p=quarantine; rua=mailto:postmaster@${dom}
   TTL:   300 / Auto

5. DomainKeys Identified Mail (DKIM Record)
   Stalwart automatically manages DKIM key pairs for '${dom}'.
   To view the exact selector and public key:
   - Log into Web Admin at http://${server_ip}:${PORT_HTTP}/admin
   - Navigate to: Management -> Domains -> ${dom} -> Signatures (DKIM)
   - Add the TXT record:
     Host:  <selector>._domainkey (e.g. s1._domainkey.${dom})
     Value: v=DKIM1; k=rsa; p=<public_key>

6. Reverse DNS (PTR Record - CRITICAL)
   Log into your VPS hosting provider (Hetzner, OVH, DigitalOcean, Linode, AWS, etc.):
   Set the PTR record of IP '${server_ip}' to: ${HOSTNAME}
   (Without a matching PTR record, Gmail and Outlook will reject your emails!)

7. Autoconfig / Autodiscover (Optional - for Thunderbird & Outlook automatic setup)
   Type:  CNAME
   Host:  autoconfig
   Value: ${HOSTNAME}.

   Type:  CNAME
   Host:  autodiscover
   Value: ${HOSTNAME}.
EOF
    done

    echo ""
    log_succ "Installation & Setup complete!"
    log_succ "A copy of all credentials and DNS settings has been saved to: ${report_file}"
}

# ------------------------------------------------------------------------------
# Main Flow
# ------------------------------------------------------------------------------
CREATED_ACCOUNTS=()

main() {
    echo -e "${BOLD}${CYAN}"
    echo "======================================================================"
    echo "     Stalwart Mail Server - Complete Automated All-in-One Installer   "
    echo "======================================================================"
    echo -e "${NC}"

    parse_args "$@"
    check_root
    prompt_inputs
    install_prerequisites
    install_stalwart
    bootstrap_stalwart
    provision_domains
    provision_accounts
    print_dns_and_summary
}

main "$@"
