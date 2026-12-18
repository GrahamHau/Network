#!/usr/bin/env bash
# singbox-isp-route.sh
# One-click, idempotent server-side residential/ISP outbound & domain split-routing manager for sing-box (>= 1.11).
# Safely backs up config, validates with `sing-box check`, preserves file ownership/mode, and auto-rolls back on failure.

set -euo pipefail

CONFIG_PATH="${SINGBOX_CONFIG:-/etc/sing-box/config.json}"
SERVICE_NAME="${SINGBOX_SERVICE:-sing-box}"
SINGBOX_BIN="${SINGBOX_BIN:-}"
BACKUP_DIR=""

CMD="apply"
TAG="${ISP_TAG:-isp-exit}"
PROTO="${ISP_PROTO:-socks}"
SERVER="${ISP_SERVER:-}"
PORT="${ISP_PORT:-}"
USER_NAME="${ISP_USER:-}"
PASS_WORD="${ISP_PASS:-}"
PROXY_SPEC="${ISP_PROXY:-}"
PRESETS="${ISP_PRESETS:-}"
DOMAINS_CSV="${ISP_DOMAINS:-}"
NO_TEST=0
ALLOW_UDP=0
BACKUP_TARGET=""

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
NC=$'\033[0m'

log()  { echo -e "${BLUE}[singbox-isp-route]${NC} $*"; }
ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERR]${NC} $*" >&2; }

usage() {
  cat <<'EOF'
Usage:
  sudo bash singbox-isp-route.sh [apply|status|test|remove|rollback] [options]

Commands:
  apply       Add or update an ISP/residential outbound and domain split-routing rule (default)
  status      Show configured proxy outbounds (passwords masked) and split-routing rules
  test        Test live connectivity & exit IP of an outbound tag from this VPS
  remove      Remove a tagged outbound and its associated route rules
  rollback    Restore the latest (or specified) backup of config.json

Options:
  --tag <name>            Outbound tag name (default: isp-exit)
  --type <socks|http>     Outbound protocol: socks (SOCKS5) or http (default: socks)
  --proxy <spec>          Shortcut: socks5://user:pass@host:port, http://user:pass@host:port,
                          or IPRoyal format host:port:user:pass
  --server <host>         Proxy server IP or hostname
  --port <port>           Proxy server port
  --user <username>       Proxy username (optional)
  --pass <password>       Proxy password (optional; or set env ISP_PASS)
  --preset <list>         Comma-separated presets: paypal, openai, claude, meta, apple, google
  --domains <list>        Comma-separated custom domain suffixes (combinable with --preset)
  --config <path>         sing-box config path (default: /etc/sing-box/config.json)
  --service <name>        systemd service name (default: sing-box)
  --bin <path>            sing-box binary path (auto-detected if omitted)
  --no-test               Skip pre-apply curl connectivity check
  --allow-udp             Allow UDP through the ISP outbound (default: TCP-only + reject UDP/QUIC
                          on matched domains so Safari/Chrome fall back instantly to HTTP/2)
  -h, --help              Show this help message

Examples:
  # PayPal US residential ISP split-routing (IPRoyal host:port:user:pass format)
  ISP_PROXY="1.2.3.4:12324:user:pass" sudo -E bash singbox-isp-route.sh apply \
    --tag iproyal-us-isp --preset paypal

  # Custom domains + multiple presets
  ISP_PASS="secret" sudo -E bash singbox-isp-route.sh apply \
    --tag us-isp --type socks --server 1.2.3.4 --port 12324 --user myuser \
    --preset paypal,openai --domains example.com,mybank.com

  # Inspect / test / rollback
  sudo bash singbox-isp-route.sh status
  sudo bash singbox-isp-route.sh test --tag iproyal-us-isp
  sudo bash singbox-isp-route.sh rollback
EOF
}

if [[ $# -gt 0 ]]; then
  case "$1" in
    apply|status|test|remove|rollback)
      CMD="$1"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
  esac
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)      TAG="$2"; shift 2 ;;
    --type)     PROTO="$2"; shift 2 ;;
    --proxy)    PROXY_SPEC="$2"; shift 2 ;;
    --server)   SERVER="$2"; shift 2 ;;
    --port)     PORT="$2"; shift 2 ;;
    --user)     USER_NAME="$2"; shift 2 ;;
    --pass)     PASS_WORD="$2"; shift 2 ;;
    --preset)   PRESETS="$2"; shift 2 ;;
    --domains)  DOMAINS_CSV="$2"; shift 2 ;;
    --config)   CONFIG_PATH="$2"; shift 2 ;;
    --service)  SERVICE_NAME="$2"; shift 2 ;;
    --bin)      SINGBOX_BIN="$2"; shift 2 ;;
    --no-test)  NO_TEST=1; shift ;;
    --allow-udp) ALLOW_UDP=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *)
      if [[ "$CMD" == "rollback" && -z "$BACKUP_TARGET" ]]; then
        BACKUP_TARGET="$1"; shift
      else
        err "Unknown argument: $1"
        usage
        exit 1
      fi
      ;;
  esac
done

detect_singbox_bin() {
  if [[ -n "$SINGBOX_BIN" && -x "$SINGBOX_BIN" ]]; then
    return
  fi
  for candidate in /usr/local/bin/sing-box /usr/bin/sing-box "$(command -v sing-box 2>/dev/null || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      SINGBOX_BIN="$candidate"
      return
    fi
  done
  err "Could not find sing-box binary. Pass --bin /path/to/sing-box."
  exit 1
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "Please run as root (e.g., sudo -E bash $0 ...)."
    exit 1
  fi
}

require_python3() {
  if ! command -v python3 >/dev/null 2>&1; then
    err "python3 is required for safe JSON manipulation."
    exit 1
  fi
}

parse_proxy_spec() {
  [[ -z "$PROXY_SPEC" ]] && return
  local parsed
  parsed="$(PROXY_SPEC="$PROXY_SPEC" python3 - <<'PY'
import os, urllib.parse, sys
spec = os.environ["PROXY_SPEC"].strip()
if "://" in spec:
    u = urllib.parse.urlparse(spec)
    scheme = u.scheme.lower()
    proto = "http" if scheme in ("http", "https") else "socks"
    print(proto)
    print(u.hostname or "")
    print(str(u.port or ""))
    print(urllib.parse.unquote(u.username or ""))
    print(urllib.parse.unquote(u.password or ""))
else:
    parts = spec.split(":")
    if len(parts) == 4:
        host, port, user, pwd = parts
        print("")
        print(host)
        print(port)
        print(user)
        print(pwd)
    elif len(parts) == 2:
        host, port = parts
        print("")
        print(host)
        print(port)
        print("")
        print("")
    else:
        sys.exit(2)
PY
)" || { err "Invalid --proxy format. Use socks5://user:pass@host:port or host:port:user:pass"; exit 1; }

  local p_proto p_host p_port p_user p_pass
  {
    IFS= read -r p_proto
    IFS= read -r p_host
    IFS= read -r p_port
    IFS= read -r p_user
    IFS= read -r p_pass
  } <<< "$parsed"

  [[ -n "$p_proto" ]] && PROTO="$p_proto"
  [[ -z "$SERVER" && -n "$p_host" ]] && SERVER="$p_host"
  [[ -z "$PORT" && -n "$p_port" ]] && PORT="$p_port"
  [[ -z "$USER_NAME" && -n "$p_user" ]] && USER_NAME="$p_user"
  [[ -z "$PASS_WORD" && -n "$p_pass" ]] && PASS_WORD="$p_pass"
}

interactive_prompt_if_needed() {
  if [[ "$CMD" != "apply" ]]; then return; fi
  if [[ -n "$SERVER" && -n "$PORT" ]]; then return; fi
  if [[ ! -t 0 ]]; then
    err "Missing --server/--port (or --proxy / ISP_PROXY) in non-interactive mode."
    exit 1
  fi
  log "Interactive setup (press Enter to keep defaults):"
  read -r -p "Outbound tag [$TAG]: " in_tag
  [[ -n "$in_tag" ]] && TAG="$in_tag"
  read -r -p "Protocol (socks/http) [$PROTO]: " in_proto
  [[ -n "$in_proto" ]] && PROTO="$in_proto"
  read -r -p "Proxy (host:port:user:pass OR server host): " in_first
  if [[ "$in_first" == *:* ]]; then
    PROXY_SPEC="$in_first"
    parse_proxy_spec
  else
    SERVER="$in_first"
    read -r -p "Port: " PORT
    read -r -p "Username (optional): " USER_NAME
    read -r -s -p "Password (optional): " PASS_WORD
    echo ""
  fi
  if [[ -z "$PRESETS" && -z "$DOMAINS_CSV" ]]; then
    read -r -p "Presets (paypal,openai,claude,meta,apple,google) [paypal]: " in_preset
    PRESETS="${in_preset:-paypal}"
    read -r -p "Extra domain suffixes (comma-separated, optional): " DOMAINS_CSV
  fi
}

test_proxy_connectivity() {
  local proto="$1" host="$2" port="$3" user="$4" pass="$5"
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl not found; skipping connectivity test."
    return 0
  fi
  local auth=""
  if [[ -n "$user" ]]; then
    auth="${user}:${pass}@"
  fi
  local out_ip=""
  if [[ "$proto" == "http" ]]; then
    out_ip="$(curl -fsS --max-time 10 -x "http://${auth}${host}:${port}" https://api.ipify.org 2>/dev/null || true)"
  else
    out_ip="$(curl -fsS --max-time 10 --socks5-hostname "${auth}${host}:${port}" https://api.ipify.org 2>/dev/null || true)"
  fi
  if [[ -z "$out_ip" ]]; then
    err "Proxy test failed (${proto}://${host}:${port}). Verify credentials/port or pass --no-test."
    return 1
  fi
  ok "Proxy reachable from this VPS -> exit IP: ${out_ip}"
}

backup_config() {
  BACKUP_DIR="$(dirname "$CONFIG_PATH")/backups"
  mkdir -p "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  local ts
  ts="$(date +%Y%m%dT%H%M%S)"
  LAST_BACKUP="${BACKUP_DIR}/config.json.bak-${ts}"
  cp -p "$CONFIG_PATH" "$LAST_BACKUP"
  chmod 600 "$LAST_BACKUP"
  ok "Backup saved: ${LAST_BACKUP}"
}

atomic_install_and_restart() {
  local tmp_file="$1"
  local backup_file="$2"

  # Validate with sing-box before touching live config
  if ! "$SINGBOX_BIN" check -c "$tmp_file"; then
    err "sing-box config validation failed; live config untouched."
    rm -f "$tmp_file"
    exit 1
  fi

  # Preserve original uid:gid and mode
  local orig_uid orig_gid orig_mode
  orig_uid="$(stat -c '%u' "$CONFIG_PATH")"
  orig_gid="$(stat -c '%g' "$CONFIG_PATH")"
  orig_mode="$(stat -c '%a' "$CONFIG_PATH")"

  chown "${orig_uid}:${orig_gid}" "$tmp_file"
  chmod "$orig_mode" "$tmp_file"
  mv -f "$tmp_file" "$CONFIG_PATH"

  log "Restarting ${SERVICE_NAME}..."
  if ! systemctl restart "$SERVICE_NAME"; then
    err "${SERVICE_NAME} failed to start! Rolling back to ${backup_file}..."
    cp -p "$backup_file" "$CONFIG_PATH"
    chown "${orig_uid}:${orig_gid}" "$CONFIG_PATH"
    chmod "$orig_mode" "$CONFIG_PATH"
    systemctl restart "$SERVICE_NAME" || true
    exit 1
  fi

  sleep 1
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    err "${SERVICE_NAME} is not active after restart! Rolling back to ${backup_file}..."
    cp -p "$backup_file" "$CONFIG_PATH"
    chown "${orig_uid}:${orig_gid}" "$CONFIG_PATH"
    chmod "$orig_mode" "$CONFIG_PATH"
    systemctl restart "$SERVICE_NAME" || true
    exit 1
  fi
  ok "${SERVICE_NAME} is active and healthy."
}

cmd_status() {
  CONFIG_PATH="$CONFIG_PATH" python3 - <<'PY'
import json, os

cfg = json.load(open(os.environ["CONFIG_PATH"]))
print("=== Outbounds ===")
for o in cfg.get("outbounds", []):
    t = o.get("type")
    tag = o.get("tag")
    if t in ("socks", "http"):
        user = o.get("username", "")
        has_pw = "yes" if o.get("password") else "no"
        print(f"  - tag={tag} type={t} server={o.get('server')}:{o.get('server_port')} user={user} password_set={has_pw}")
    else:
        print(f"  - tag={tag} type={t}")

print("\n=== Route Rules ===")
route = cfg.get("route", {})
for idx, r in enumerate(route.get("rules", []), 1):
    if r.get("action"):
        keys = {k: v for k, v in r.items() if k != "action"}
        print(f"  {idx}. action={r['action']} {keys if keys else ''}")
    else:
        ds = r.get("domain_suffix", [])
        extra = {k: v for k, v in r.items() if k not in ("domain_suffix", "outbound")}
        print(f"  {idx}. outbound={r.get('outbound')} domain_suffix({len(ds)})={ds} {extra if extra else ''}")
print(f"  final: {route.get('final')}")
PY
}

cmd_test() {
  local info
  info="$(CONFIG_PATH="$CONFIG_PATH" TAG="$TAG" python3 - <<'PY'
import json, os, sys
cfg = json.load(open(os.environ["CONFIG_PATH"]))
tag = os.environ["TAG"]
for o in cfg.get("outbounds", []):
    if o.get("tag") == tag and o.get("type") in ("socks", "http"):
        print(o.get("type", "socks"))
        print(o.get("server", ""))
        print(str(o.get("server_port", "")))
        print(o.get("username", ""))
        print(o.get("password", ""))
        sys.exit(0)
sys.exit(1)
PY
)" || { err "Outbound tag '${TAG}' (socks/http) not found in ${CONFIG_PATH}."; exit 1; }

  local t_proto t_host t_port t_user t_pass
  {
    IFS= read -r t_proto
    IFS= read -r t_host
    IFS= read -r t_port
    IFS= read -r t_user
    IFS= read -r t_pass
  } <<< "$info"

  test_proxy_connectivity "$t_proto" "$t_host" "$t_port" "$t_user" "$t_pass"
}

cmd_apply() {
  parse_proxy_spec
  interactive_prompt_if_needed

  if [[ -z "$SERVER" || -z "$PORT" ]]; then
    err "Missing --server and --port (or --proxy)."
    exit 1
  fi
  if [[ "$PROTO" != "socks" && "$PROTO" != "http" ]]; then
    err "--type must be 'socks' or 'http'."
    exit 1
  fi
  if [[ -z "$PRESETS" && -z "$DOMAINS_CSV" ]]; then
    err "Specify at least one --preset (e.g. paypal) or --domains."
    exit 1
  fi

  if [[ "$NO_TEST" -eq 0 ]]; then
    log "Testing outbound proxy connectivity from this VPS..."
    test_proxy_connectivity "$PROTO" "$SERVER" "$PORT" "$USER_NAME" "$PASS_WORD"
  fi

  backup_config
  local tmp_file
  tmp_file="$(mktemp "$(dirname "$CONFIG_PATH")/.config.json.tmp.XXXXXX")"

  CONFIG_PATH="$CONFIG_PATH" TMP_FILE="$tmp_file" \
  TAG="$TAG" PROTO="$PROTO" SERVER="$SERVER" PORT="$PORT" \
  USER_NAME="$USER_NAME" PASS_WORD="$PASS_WORD" \
  PRESETS="$PRESETS" DOMAINS_CSV="$DOMAINS_CSV" ALLOW_UDP="$ALLOW_UDP" \
  python3 - <<'PY'
import json, os, sys

PRESET_MAP = {
    "paypal": [
        "paypal.com",
        "paypalobjects.com",
        "paypal-mktg.com",
        "paypal-communication.com",
        "braintreegateway.com",
        "braintree-api.com",
        "venmo.com",
        "xoom.com",
        "paydiant.com",
    ],
    "openai": [
        "openai.com",
        "chatgpt.com",
        "oaistatic.com",
        "oaiusercontent.com",
        "auth0.openai.com",
    ],
    "claude": [
        "claude.ai",
        "claude.com",
        "anthropic.com",
        "claudeusercontent.com",
        "clau.de",
    ],
    "meta": [
        "meta.com",
        "meta.ai",
        "muse.ai",
        "facebook.com",
        "instagram.com",
    ],
    "apple": [
        "apple.com",
        "icloud.com",
        "itunes.apple.com",
        "mzstatic.com",
    ],
    "google": [
        "google.com",
        "googleapis.com",
        "googleusercontent.com",
        "gstatic.com",
        "gmail.com",
    ],
}

cfg = json.load(open(os.environ["CONFIG_PATH"]))
tag = os.environ["TAG"].strip()
proto = os.environ["PROTO"].strip()
server = os.environ["SERVER"].strip()
port = int(os.environ["PORT"].strip())
user = os.environ.get("USER_NAME", "")
pwd = os.environ.get("PASS_WORD", "")

domains = []
for p in [x.strip().lower() for x in os.environ.get("PRESETS", "").split(",") if x.strip()]:
    if p not in PRESET_MAP:
        print(f"Unknown preset: {p}. Supported: {', '.join(PRESET_MAP.keys())}", file=sys.stderr)
        sys.exit(1)
    domains.extend(PRESET_MAP[p])

for d in [x.strip().lower().lstrip(".") for x in os.environ.get("DOMAINS_CSV", "").split(",") if x.strip()]:
    domains.append(d)

# Deduplicate preserving order
seen = set()
dedup_domains = []
for d in domains:
    if d not in seen:
        seen.add(d)
        dedup_domains.append(d)

if not dedup_domains:
    print("No domains resolved.", file=sys.stderr)
    sys.exit(1)

allow_udp = os.environ.get("ALLOW_UDP", "0") == "1"

outbound = {
    "type": proto,
    "tag": tag,
    "server": server,
    "server_port": port,
}
if proto == "socks":
    outbound["version"] = "5"
if not allow_udp:
    outbound["network"] = "tcp"
if user:
    outbound["username"] = user
if pwd:
    outbound["password"] = pwd

outbounds = cfg.setdefault("outbounds", [])
replaced = False
for i, o in enumerate(outbounds):
    if o.get("tag") == tag:
        outbounds[i] = outbound
        replaced = True
        break
if not replaced:
    outbounds.append(outbound)

route = cfg.setdefault("route", {})
rules = route.setdefault("rules", [])

# Ensure sniff rule exists at index 0 for sing-box >= 1.11
has_sniff = any(r.get("action") == "sniff" for r in rules)
if not has_sniff:
    rules.insert(0, {"action": "sniff"})

# Track any previous domain_suffix set for this tag so companion UDP reject rules are cleaned up cleanly
old_domain_sets = [
    tuple(r.get("domain_suffix", []))
    for r in rules
    if r.get("outbound") == tag and "domain_suffix" in r
]
target_domain_sets = set(old_domain_sets) | {tuple(dedup_domains)}

# Remove previous route rule(s) targeting this tag and matching companion UDP/QUIC reject rule(s)
rules = [
    r for r in rules
    if not (r.get("outbound") == tag and "domain_suffix" in r)
    and not (
        r.get("action") == "reject"
        and r.get("network") == "udp"
        and tuple(r.get("domain_suffix", [])) in target_domain_sets
    )
]

# Insert after sniff and ip_is_private security rules
insert_at = 0
for idx, r in enumerate(rules):
    if r.get("action") == "sniff" or r.get("ip_is_private") is True:
        insert_at = idx + 1
    else:
        break

if not allow_udp:
    rules.insert(insert_at, {
        "domain_suffix": dedup_domains,
        "network": "udp",
        "action": "reject",
    })
    insert_at += 1
    rules.insert(insert_at, {
        "domain_suffix": dedup_domains,
        "network": "tcp",
        "outbound": tag,
    })
else:
    rules.insert(insert_at, {
        "domain_suffix": dedup_domains,
        "outbound": tag,
    })
route["rules"] = rules

with open(os.environ["TMP_FILE"], "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")

print(f"Prepared outbound '{tag}' ({proto}://{server}:{port}) for {len(dedup_domains)} domain suffixes.")
PY

  atomic_install_and_restart "$tmp_file" "$LAST_BACKUP"
  ok "Split-routing applied cleanly for tag '${TAG}'."
}

cmd_remove() {
  backup_config
  local tmp_file
  tmp_file="$(mktemp "$(dirname "$CONFIG_PATH")/.config.json.tmp.XXXXXX")"

  CONFIG_PATH="$CONFIG_PATH" TMP_FILE="$tmp_file" TAG="$TAG" python3 - <<'PY'
import json, os

cfg = json.load(open(os.environ["CONFIG_PATH"]))
tag = os.environ["TAG"].strip()

cfg["outbounds"] = [o for o in cfg.get("outbounds", []) if o.get("tag") != tag]
route = cfg.get("route", {})
if "rules" in route:
    old_domain_sets = {
        tuple(r.get("domain_suffix", []))
        for r in route["rules"]
        if r.get("outbound") == tag and "domain_suffix" in r
    }
    route["rules"] = [
        r for r in route["rules"]
        if r.get("outbound") != tag
        and not (
            r.get("action") == "reject"
            and r.get("network") == "udp"
            and tuple(r.get("domain_suffix", [])) in old_domain_sets
        )
    ]

with open(os.environ["TMP_FILE"], "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
print(f"Removed outbound & route rules for tag '{tag}'.")
PY

  atomic_install_and_restart "$tmp_file" "$LAST_BACKUP"
  ok "Removed '${TAG}' cleanly."
}

cmd_rollback() {
  BACKUP_DIR="$(dirname "$CONFIG_PATH")/backups"
  local target="$BACKUP_TARGET"
  if [[ -z "$target" ]]; then
    target="$(ls -1t "${BACKUP_DIR}"/config.json.bak-* 2>/dev/null | head -n 1 || true)"
  fi
  if [[ -z "$target" || ! -f "$target" ]]; then
    err "No backup found in ${BACKUP_DIR}."
    exit 1
  fi
  local tmp_file
  tmp_file="$(mktemp "$(dirname "$CONFIG_PATH")/.config.json.tmp.XXXXXX")"
  cp -p "$target" "$tmp_file"
  atomic_install_and_restart "$tmp_file" "$target"
  ok "Rolled back to ${target}."
}

require_python3

if [[ ! -f "$CONFIG_PATH" ]]; then
  err "Config file not found: ${CONFIG_PATH}"
  exit 1
fi

case "$CMD" in
  status)
    cmd_status
    ;;
  test)
    cmd_test
    ;;
  apply)
    require_root
    detect_singbox_bin
    cmd_apply
    ;;
  remove)
    require_root
    detect_singbox_bin
    cmd_remove
    ;;
  rollback)
    require_root
    detect_singbox_bin
    cmd_rollback
    ;;
  *)
    usage
    exit 1
    ;;
esac
