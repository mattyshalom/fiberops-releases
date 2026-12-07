#!/usr/bin/env bash
# Install ThinkNet FiberOps on a customer's own server (docs/p14-updates.md, U4).
#
# The one file ThinkNet gives a customer, with their download key. It needs no source code:
#   1. reads ThinkNet's release list and checks its signature (the public key is below);
#   2. downloads the chosen version's image, pinned by digest, with the download key;
#   3. takes the compose file, scripts and settings template out of that image;
#   4. writes .env with fresh secrets, starts FiberOps and waits until it is healthy;
#   5. installs the updater service, so later versions install from the app's Updates screen.
#
#   bash install.sh [--dir /opt/fiberops] [--version 1.2.0] [--no-service]
#
# Asks for the download key, the company name, the first administrator's e-mail and the address
# people will use. For an unattended install set FIBEROPS_REGISTRY_USER, FIBEROPS_REGISTRY_TOKEN,
# FIBEROPS_ORG_NAME, FIBEROPS_ADMIN_EMAIL and FIBEROPS_APP_URL instead. APP_PORT, DB_PORT and
# NMS_TRAP_HOST_PORT, when set, go into .env (for a server where the default ports are taken).
# Needs: Ubuntu 22.04/24.04 (or similar) with Docker and Docker Compose, curl, openssl 3, python3;
# run as a user in the docker group (sudo is asked for once, to install the updater service).
set -euo pipefail

RELEASES_URL=${FIBEROPS_RELEASES_URL:-https://raw.githubusercontent.com/mattyshalom/fiberops-releases/main/releases.json}
# ThinkNet's release signing key (public half). Must match scripts/release-signing.pub.pem.
RELEASE_KEY='-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAAuSEHNDBOX3UNyqO1FXck3F2Xwajl1boMREkGqI/qFc=
-----END PUBLIC KEY-----'
IMAGE_NAME=thinknet-fiberops

say() { printf '\033[1m[install]\033[0m %s\n' "$*"; }
die() { printf '\033[31m[install] %s\033[0m\n' "$*" >&2; exit 1; }
ask() { # VAR "question" [secret]
  local __v=${!1:-}
  if [ -z "$__v" ]; then
    [ -t 0 ] || die "$1 is not set and there is no terminal to ask on."
    if [ "${3:-}" = secret ]; then read -r -s -p "$2: " __v; echo; else read -r -p "$2: " __v; fi
  fi
  [ -n "$__v" ] || die "$2: an answer is needed."
  printf -v "$1" '%s' "$__v"
}

DIR=${FIBEROPS_DIR:-$HOME/fiberops}; VERSION=""; SERVICE=1
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR=$2; shift 2 ;;
    --version) VERSION=$2; shift 2 ;;
    --no-service) SERVICE=""; shift ;;
    *) die "Unknown option $1. Usage: bash install.sh [--dir DIR] [--version X.Y.Z] [--no-service]" ;;
  esac
done

# --- Checks -------------------------------------------------------------------------------------
for t in docker curl openssl python3 base64; do command -v "$t" >/dev/null || die "$t is missing. Install it first (see the setup guide, section 1c)."; done
docker compose version >/dev/null 2>&1 || die "Docker Compose is missing (docker compose version fails)."
docker info >/dev/null 2>&1 || die "Docker is not reachable for $(id -un). Add the user to the docker group (sudo usermod -aG docker $(id -un)), sign in again, and rerun."
openssl version | grep -qE '^OpenSSL [3-9]' || die "OpenSSL 3 or newer is needed to check ThinkNet's signature."
[ ! -e "$DIR/.env" ] || die "FiberOps is already installed in $DIR. Update it from the app's Updates screen."
mkdir -p "$DIR"; cd "$DIR"; DIR=$(pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT

# --- 1. The signed release list ------------------------------------------------------------------
say "Reading ThinkNet's release list ..."
if [ -n "${FIBEROPS_RELEASE_KEY:-}" ]; then cp "$FIBEROPS_RELEASE_KEY" "$work/key.pem"; else printf '%s\n' "$RELEASE_KEY" > "$work/key.pem"; fi
curl -fsSL --max-time 30 "$RELEASES_URL" -o "$work/releases.json" || die "Could not download the release list ($RELEASES_URL)."
curl -fsSL --max-time 30 "$RELEASES_URL.sig" | base64 -d > "$work/releases.sig" 2>/dev/null || die "Could not download the release list's signature."
openssl pkeyutl -verify -pubin -inkey "$work/key.pem" -rawin -in "$work/releases.json" -sigfile "$work/releases.sig" >/dev/null 2>&1 \
  || die "The release list's signature does not match ThinkNet's key. Nothing was installed; tell ThinkNet."
WANT=$VERSION
read -r VERSION IMAGE < <(python3 - "$work/releases.json" "$WANT" <<'PY'
import json, re, sys
data, want = json.load(open(sys.argv[1])), sys.argv[2]
ok = [r for r in data.get("releases", []) if re.fullmatch(r"\d{1,4}\.\d{1,4}\.\d{1,4}", str(r.get("version", "")))
      and re.fullmatch(r"[a-z0-9.-]+(:[0-9]{1,5})?(/[a-z0-9._-]+)+@sha256:[0-9a-f]{64}", str(r.get("image", "")))]
ok.sort(key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True)
pick = next((r for r in ok if r["version"] == want), None) if want else (ok[0] if ok else None)
print(f'{pick["version"]} {pick["image"]}' if pick else "")
PY
) || true
IMAGE=${IMAGE%$'\r'}
[ -n "${IMAGE:-}" ] || { [ -n "$WANT" ] && die "Version $WANT is not in the release list."; die "The release list has no versions yet."; }
say "Installing FiberOps $VERSION."

# --- 2. The image ----------------------------------------------------------------------------------
ask FIBEROPS_REGISTRY_USER "Download key user name (from ThinkNet)"
ask FIBEROPS_REGISTRY_TOKEN "Download key (from ThinkNet; not shown)" secret
printf '%s' "$FIBEROPS_REGISTRY_TOKEN" | docker login "${IMAGE%%/*}" -u "$FIBEROPS_REGISTRY_USER" --password-stdin >/dev/null 2>&1 \
  || die "The download key was refused. Check it with ThinkNet."
say "Downloading FiberOps $VERSION (a few minutes) ..."
docker pull -q "$IMAGE" >/dev/null || die "The image could not be downloaded."
docker tag "$IMAGE" "$IMAGE_NAME:$VERSION"

# --- 3. Its files ------------------------------------------------------------------------------------
cid=$(docker create "$IMAGE_NAME:$VERSION")
docker cp "$cid:/opt/fiberops-bundle/." "$DIR/" >/dev/null 2>&1 || { docker rm "$cid" >/dev/null; die "Version $VERSION has no install files (it predates installable releases). Choose a newer --version."; }
docker rm "$cid" >/dev/null
chmod 755 scripts/*.sh

# --- 4. Settings, then start -------------------------------------------------------------------------
ask FIBEROPS_ORG_NAME "Company name (as staff should see it)"
ask FIBEROPS_ADMIN_EMAIL "First administrator's e-mail"
ask FIBEROPS_APP_URL "Address people will open, e.g. https://ops.example.com"
admin_password=$(openssl rand -hex 9)
set_env() { # KEY VALUE: replace the line in .env, or add it
  K="$1" V="$2" awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"]; gsub(/\\/, "\\\\", v); gsub(/"/, "\\\"", v) }
    $0 ~ "^" k "=" { print k "=\"" v "\""; done = 1; next } { print }
    END { if (!done) print k "=\"" v "\"" }' .env > .env.tmp && chmod 600 .env.tmp && mv .env.tmp .env
}
cp .env.example .env; chmod 600 .env
set_env SESSION_SECRET "$(openssl rand -base64 48 | tr -d '\n')"
set_env POSTGRES_PASSWORD "$(openssl rand -hex 24)"
set_env RADIUS_DB_PASSWORD "$(openssl rand -hex 16)"
set_env GRAFANA_DB_PASSWORD "$(openssl rand -hex 16)"
set_env GRAFANA_ADMIN_PASSWORD "$(openssl rand -hex 16)"
set_env BOOTSTRAP_ORG_NAME "$FIBEROPS_ORG_NAME"
set_env BOOTSTRAP_ADMIN_EMAIL "$FIBEROPS_ADMIN_EMAIL"
set_env BOOTSTRAP_ADMIN_PASSWORD "$admin_password"
set_env BOOTSTRAP_SERVER_OWNER "true"
set_env SEED_DEMO_DATA "false"
set_env APP_URL "${FIBEROPS_APP_URL%/}"
set_env FIBEROPS_REGISTRY_USER "$FIBEROPS_REGISTRY_USER"
set_env FIBEROPS_REGISTRY_TOKEN "$FIBEROPS_REGISTRY_TOKEN"
# Ports and the like, when the defaults clash with something already on this server.
for k in APP_PORT DB_PORT NMS_TRAP_HOST_PORT COMPOSE_PROJECT_NAME; do [ -z "${!k:-}" ] || set_env "$k" "${!k}"; done
[ -z "${FIBEROPS_RELEASES_URL:-}" ] || set_env FIBEROPS_RELEASES_URL "$FIBEROPS_RELEASES_URL"
[ -z "${FIBEROPS_RELEASE_KEY:-}" ] || set_env FIBEROPS_RELEASE_KEY "$FIBEROPS_RELEASE_KEY"
mkdir -p .deploy backups

say "Starting FiberOps (the database is created on first start) ..."
APP_VERSION=$VERSION docker compose up -d --no-build >/dev/null 2>&1 || { docker compose logs --tail 30 migrate >&2 || true; die "FiberOps did not start. The messages above say why."; }
port=$(grep -E '^APP_PORT=' .env | tail -1 | cut -d= -f2- | tr -d '"'); port=${port:-3000}
until=$((SECONDS + 300))
until curl -fsS --max-time 5 "http://127.0.0.1:$port/api/health" >/dev/null 2>&1; do
  [ "$SECONDS" -lt "$until" ] || die "FiberOps did not become healthy within 5 minutes. See: docker compose logs app migrate"
  sleep 5
done
echo "$VERSION" > .deploy/current
# The account exists now; the bootstrap never changes it again, so the password leaves .env.
set_env BOOTSTRAP_ADMIN_PASSWORD ""

# --- 5. The updater -----------------------------------------------------------------------------------
if [ -n "$SERVICE" ]; then
  say "Installing the updater service (sudo asks for your password) ..."
  sudo "$DIR/scripts/updater.sh" install || say "The updater was not installed. Run later: sudo $DIR/scripts/updater.sh install"
fi

cat <<EOF

FiberOps $VERSION is running in $DIR, on http://127.0.0.1:$port.

  Sign in:   ${FIBEROPS_APP_URL%/}  (once HTTPS is set up; sign-in needs HTTPS)
  E-mail:    $FIBEROPS_ADMIN_EMAIL
  Password:  $admin_password   (shown only now; you choose your own at the first sign-in)

Next: give it an HTTPS address (setup guide, section 1a: Cloudflare Tunnel, or a reverse proxy to
127.0.0.1:$port), then follow the setup guide from section 2. The guide is in $DIR/docs.
Keep $DIR/.env safe: it holds the secrets that unlock stored passwords and keys.
EOF
