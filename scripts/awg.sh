#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/common.sh"
vpnica_require_root
cd "$PROJECT_ROOT"
source .env
PUBLIC_HOST="$(vpnica_validate_host "$VPNICA_PUBLIC_HOST")" || vpnica_die "Некорректный адрес сервера."
export AWG_PORT="${AWG_PORT:-51820}"
[[ "$AWG_PORT" =~ ^[1-9][0-9]{0,4}$ && "$AWG_PORT" -le 65535 && "$AWG_PORT" -ne "$OPENVPN_PORT" ]] || \
  vpnica_die "Укажите корректный AWG_PORT, отличный от OPENVPN_PORT."

umask 077
STATE="$PROJECT_ROOT/state/awg"
COMPOSE=(docker compose -f "$PROJECT_ROOT/compose.awg.yaml")
install -d -m 0700 "$STATE/server" "$STATE/keys"
exec 9>"$STATE/.lock"
flock 9

mode=standard
if [[ -f "$STATE/server/awg0.conf" ]] && grep -q '^HeaderProtectionKey[[:space:]]*=' "$STATE/server/awg0.conf"; then
  mode=extended
fi
recreate=()

generate_keys() {
  "${COMPOSE[@]}" run --rm -T --no-deps --entrypoint /bin/sh -v "$STATE/keys:/keys" awg -ec '
    umask 077
    for name do
      key=$(awg genkey)
      {
        printf "%s\n" "$key"
        if [ "$name" != header ]; then
          printf "%s\n" "$key" | awg pubkey
          if [ "$name" != server ]; then awg genpsk; fi
        fi
      } > /keys/.new
      mv /keys/.new "/keys/$name"
    done
  ' sh "$@"
}

case "$*" in
  install|"install --extended"|"install --standard")
    if [[ $# -eq 2 && "${2#--}" != "$mode" ]]; then
      mode="${2#--}"
      recreate=(--force-recreate)
    fi
    if ! docker inspect vpnica-awg >/dev/null 2>&1 && ss -H -lun "sport = :$AWG_PORT" | grep -q .; then
      vpnica_die "UDP/$AWG_PORT уже занят другим процессом."
    fi
    missing=()
    if [[ ! -e "$STATE/server/awg0.conf" ]]; then
      for name in server 1 2 3 4 5; do
        [[ -e "$STATE/keys/$name" ]] || missing+=("$name")
      done
    fi
    if [[ "$mode" == extended && ! -e "$STATE/keys/header" ]]; then
      missing+=(header)
    fi
    if (( ${#missing[@]} )); then generate_keys "${missing[@]}"; fi
    ;;
  export) ;;
  "rotate "[1-5])
    [[ $# -eq 2 && -f "$STATE/server/awg0.conf" ]] || vpnica_die "Сначала установите AmneziaWG."
    generate_keys "$2"
    ;;
  *) vpnica_die "Использование: vpnica awg install [--extended|--standard] | export | rotate <1-5>" ;;
esac

python3 - "$PUBLIC_HOST" "$AWG_PORT" "$1" "$mode" <<'PY'
import ipaddress
import re
import sys
import tempfile
import zipfile
from pathlib import Path

host, port, action, settings = sys.argv[1:]
state = Path("state/awg")
output = Path("outputs")
android = output / "android"
android.mkdir(parents=True, exist_ok=True)
# AmneziaWG для Android использует имя файла в качестве короткого имени туннеля.
short = host.rsplit(".", 1)[-1] if host.replace(".", "").isdigit() else host.split(".")[0][:6]

def save(path, data):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as tmp:
        tmp.write(data)
    Path(tmp.name).replace(path)

ccd = Path("state/openvpn/server/ccd/family-split-exact")
networks = []
for line in ccd.read_text().splitlines():
    if line.startswith('push "route '):
        _, address, mask = line.split('"')[1].split()
        networks.append(ipaddress.IPv4Network((address, mask)))
if not networks:
    sys.exit("Отсутствуют маршруты family-split-exact.")
dns = ("8.8.8.8", "8.8.4.4")
networks.extend(ipaddress.IPv4Network(ip) for ip in dns)
split = ", ".join(map(str, ipaddress.collapse_addresses(networks)))

def keys(name, count):
    lines = (state / "keys" / str(name)).read_text().splitlines()
    if len(lines) != count or not all(re.fullmatch(r"[A-Za-z0-9+/]{43}=", key) for key in lines):
        sys.exit(f"Повреждены ключи AmneziaWG для {name}. Восстановите резервную копию.")
    return lines

options = """Jc = 4
Jmin = 45
Jmax = 895
"""
if settings == "extended":
    header, = keys("header", 1)
    options += f"""S1 = 16
S2 = 16
S3 = 16
S4 = 16
H1 = 1
H2 = 2
H3 = 3
H4 = 4
HeaderProtectionKey = {header}
RandomTrailers = on
ContentPaddingAddition = 8-32"""
else:
    options += """S1 = 58
S2 = 38
S3 = 24
S4 = 16
H1 = 166574118
H2 = 1249670843
H3 = 2431713059
H4 = 3428061392"""
secret, public = keys("server", 2)
server = f"""[Interface]
PrivateKey = {secret}
ListenPort = 51820
{options}
"""
for number in range(1, 6):
    private, peer, psk = keys(number, 3)
    address = f"10.77.35.{number + 1}/32"
    server += f"""
[Peer]
PublicKey = {peer}
PresharedKey = {psk}
AllowedIPs = {address}
"""
    for mode, routes in (("full", "0.0.0.0/0"), ("split", split)):
        save(output / f"{host}-{mode}-{number}.conf", f"""[Interface]
PrivateKey = {private}
Address = {address}
DNS = {', '.join(dns)}
MTU = 1300
{options}

[Peer]
PublicKey = {public}
PresharedKey = {psk}
AllowedIPs = {routes}
Endpoint = {host}:{port}
PersistentKeepalive = 25
""")
    with tempfile.NamedTemporaryFile(dir=android, delete=False) as tmp:
        with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for mode in ("full", "split"):
                archive.write(output / f"{host}-{mode}-{number}.conf", f"{short}-{mode}-{number}.conf")
    Path(tmp.name).replace(android / f"{host}-{number}.zip")
if action != "export":
    save(state / "server/awg0.conf", server)
PY

if [[ "$1" != export ]]; then
  "${COMPOSE[@]}" up -d --wait "${recreate[@]}" awg
  docker exec vpnica-awg awg syncconf awg0 /etc/awg/awg0.conf
  "$SCRIPT_DIR/firewall.sh" awg-open
fi
