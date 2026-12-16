#!/usr/bin/env bash
# Builds the CSCS Playground (server + sandbox worker, self-contained for linux-x64, so the server needs
# no .NET install) and installs or updates it on a Linux server over SSH. Written 2026-12-16, when the
# playground moved from the lost Windows server to server2.
#
#   CscsMcp/deploy/deploy-linux.sh                 build, then install/update on the ssh host "server2"
#   CscsMcp/deploy/deploy-linux.sh HOST            the same on another ssh host (an alias from ~/.ssh/config)
#   CscsMcp/deploy/deploy-linux.sh --build-only    only build CscsMcp/bin/cscs-linux-x64.tgz
#
# On the server (needs sudo there) it:
#   - installs bubblewrap if missing and creates the system user "cscs" (no login) on first install;
#   - unpacks into /opt/cscs.new, KEEPS the server's /opt/cscs/appsettings.json (on a first install it
#     writes Urls 0.0.0.0:17578, Isolation "linux", TrustForwardedHeaders true);
#   - writes the systemd unit cscs-playground.service only if it doesn't exist yet;
#   - swaps /opt/cscs.new in (the old version stays as /opt/cscs.prev), restarts, and checks /health
#     ("isolation":"linux") plus one real script run. If either fails it puts the old version back.
# It never touches the firewall: port 17578 must be open to Cloudflare's ranges only (see README).
set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$DEPLOY_DIR/../.." && pwd)"
OUT_DIR="$REPO/CscsMcp/bin"
STAGE="$OUT_DIR/linux-x64-package"
TGZ="$OUT_DIR/cscs-linux-x64.tgz"

BUILD_ONLY=0
HOST=server2
for a in "$@"; do
    case "$a" in
        --build-only) BUILD_ONLY=1 ;;
        -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
        -*) echo "unknown option $a" >&2; exit 2 ;;
        *) HOST="$a" ;;
    esac
done

# Check the SSH connection first, so a closed one fails now and not after a minute of building. Our servers
# ask for a 6-digit code at login, which scp and this script cannot answer: open the connection beforehand.
if [ "$BUILD_ONLY" = 0 ] && ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" true 2>/dev/null; then
    echo "error: no SSH connection to $HOST that works without a prompt. Open it first:  ssh -fN $HOST" >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
rm -rf "$STAGE" "$TGZ"
mkdir -p "$STAGE/app"

# ReadyToRun for the worker: every script starts a new worker process, so its startup time is paid on
# every run. The server starts once and doesn't need it.
echo "Publishing CscsSandbox (linux-x64)..."
dotnet publish "$REPO/CscsSandbox/CscsSandbox.csproj" -c Release -r linux-x64 --self-contained true \
    -p:PublishReadyToRun=true -o "$STAGE/app/sandbox" -v quiet -nologo
echo "Publishing CscsMcp (linux-x64)..."
dotnet publish "$REPO/CscsMcp/CscsMcp.csproj" -c Release -r linux-x64 --self-contained true \
    -o "$STAGE/app" -v quiet -nologo
find "$STAGE" -name '*.pdb' -delete

for f in app/CscsMcp app/appsettings.json app/sandbox/CscsSandbox; do
    [ -f "$STAGE/$f" ] || { echo "error: $f missing from the package" >&2; exit 1; }
done

# No macOS extended attributes in the archive (GNU tar on the server warns about every one of them).
(cd "$STAGE" && COPYFILE_DISABLE=1 tar --no-xattrs -czf "$TGZ" app 2>/dev/null || COPYFILE_DISABLE=1 tar -czf "$TGZ" app)
rm -rf "$STAGE"
echo "Package: $TGZ ($(du -h "$TGZ" | cut -f1))"
[ "$BUILD_ONLY" = 1 ] && exit 0

REMOTE_TGZ="/tmp/cscs-linux-x64-$(date +%Y%m%d%H%M%S).tgz"
echo "Copying to $HOST..."
scp -O -q "$TGZ" "$HOST:$REMOTE_TGZ"   # -O: the plain sftp mode of newer scp fails on our servers

echo "Installing on $HOST..."
ssh "$HOST" "sudo bash -s -- '$REMOTE_TGZ'" <<'REMOTE'
set -euo pipefail
TGZ="$1"
DIR=/opt/cscs NEW=/opt/cscs.new PREV=/opt/cscs.prev UNIT=/etc/systemd/system/cscs-playground.service
trap 'rm -f "$TGZ"' EXIT

command -v bwrap >/dev/null || { echo "installing bubblewrap"; DEBIAN_FRONTEND=noninteractive apt-get install -y -q bubblewrap >/dev/null; }
id cscs >/dev/null 2>&1 || { echo "creating user cscs"; useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cscs; }

rm -rf "$NEW" && mkdir -p "$NEW"
tar -xzf "$TGZ" -C "$NEW" --strip-components=1
if [ -f "$DIR/appsettings.json" ]; then
    cp "$DIR/appsettings.json" "$NEW/appsettings.json"          # the server's own settings win
else
    python3 - "$NEW/appsettings.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); c = d["Cscs"]
c["Urls"] = "http://0.0.0.0:17578"; c["Isolation"] = "linux"; c["TrustForwardedHeaders"] = True
json.dump(d, open(p, "w"), indent=2)
PY
fi
chown -R root:root "$NEW" && chmod -R u=rwX,go=rX "$NEW"
chgrp cscs "$NEW/appsettings.json" && chmod 640 "$NEW/appsettings.json"   # the service reads it, cannot change it

if [ ! -f "$UNIT" ]; then
    echo "writing $UNIT"
    cat > "$UNIT" <<'EOF'
# CSCS Playground MCP (cscs.brainpingpong.com). Written by CscsMcp/deploy/deploy-linux.sh.
# Runs strangers' scripts: own user without rights, each script in bubblewrap (Isolation "linux" in appsettings),
# and this unit hides the server's secrets and caps CPU/memory so the rest of the server keeps its resources.
[Unit]
Description=CSCS Playground MCP (public, sandboxed)
After=network.target

[Service]
User=cscs
Group=cscs
WorkingDirectory=/opt/cscs
ExecStart=/opt/cscs/CscsMcp
Environment=DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
Restart=always
RestartSec=5
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
InaccessiblePaths=-/etc/brainpingpong -/root -/var/lib/mysql -/etc/mysql -/opt/brainpingpong -/var/log/brainpingpong -/var/lib/bpp-crash-alert
CPUQuota=200%
MemoryMax=2G
TasksMax=256

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable cscs-playground.service >/dev/null 2>&1
fi

check() {   # /health must say linux isolation, and one real script must print 42
    local i
    for i in $(seq 1 30); do
        curl -fs -m 3 http://127.0.0.1:17578/health 2>/dev/null | grep -q '"isolation":"linux"' && break
        sleep 1
    done
    curl -fs -m 3 http://127.0.0.1:17578/health | grep -q '"isolation":"linux"' || { echo "health check failed"; return 1; }
    python3 -I - <<'PY'
import json, sys, urllib.request
body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                   "params": {"name": "run_cscs", "arguments": {"script": "print(6 * 7);"}}}).encode()
req = urllib.request.Request("http://127.0.0.1:17578/mcp", data=body, headers={
    "Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
text = urllib.request.urlopen(req, timeout=30).read().decode()
sys.exit(0 if "42" in text and "completed" in text else 1)
PY
    [ $? = 0 ] || { echo "test script failed"; return 1; }
}

systemctl stop cscs-playground.service 2>/dev/null || true
rm -rf "$PREV"
[ -d "$DIR" ] && mv "$DIR" "$PREV"
mv "$NEW" "$DIR"
systemctl start cscs-playground.service

if check; then
    echo "OK: $(curl -fs http://127.0.0.1:17578/health | python3 -c 'import json,sys; d=json.load(sys.stdin); print("status", d["status"], "| isolation", d["isolation"])')"
    ufw status 2>/dev/null | grep -q '^17578' || echo "NOTE: no firewall rule for 17578 yet: open it to Cloudflare's ranges only (see README)."
else
    echo "FAILED: putting the previous version back"
    systemctl stop cscs-playground.service || true
    if [ -d "$PREV" ]; then rm -rf "$DIR"; mv "$PREV" "$DIR"; systemctl start cscs-playground.service; check && echo "previous version is running again"; fi
    exit 1
fi
REMOTE
echo "Done: https://cscs.brainpingpong.com/health"
