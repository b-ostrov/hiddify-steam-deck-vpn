#!/bin/bash
# Hiddify Linux Installer
# Supported: Ubuntu 22.04+, Debian 12+, SteamOS (Steam Deck)
set -e

# Ensure valid CWD (makeself may clean up its tmpdir before we run)
cd /tmp 2>/dev/null || cd / 2>/dev/null || true

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="/opt/hiddify"
APP_DIR="/home/deck/.local/share/app.hiddify.com"
SYSTEM_APP_DIR="/var/lib/hiddify"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
ok()   { echo -e "${GREEN}✓${NC} $*"; }
warn() { echo -e "${YELLOW}!${NC} $*"; }
err()  { echo -e "${RED}✗${NC} $*"; exit 1; }
info() { echo -e "${BLUE}→${NC} $*"; }

echo ""
echo "  ██╗  ██╗██╗██████╗ ██████╗ ██╗███████╗██╗   ██╗"
echo "  ██║  ██║██║██╔══██╗██╔══██╗██║██╔════╝╚██╗ ██╔╝"
echo "  ███████║██║██║  ██║██║  ██║██║█████╗   ╚████╔╝ "
echo "  ██╔══██║██║██║  ██║██║  ██║██║██╔══╝    ╚██╔╝  "
echo "  ██║  ██║██║██████╔╝██████╔╝██║██║        ██║   "
echo "  ╚═╝  ╚═╝╚═╝╚═════╝ ╚═════╝ ╚═╝╚═╝        ╚═╝   "
echo ""

# Root check: when called from GUI wizard it is already running via sudo -S
# When launched directly (double-click / xterm) — re-exec with sudo automatically
if [ "$EUID" -ne 0 ] && [ -z "$HIDDIFY_WIZARD" ]; then
    echo "Requesting root privileges..."
    exec sudo bash "$0" "$@"
fi

# ── Platform detection ──────────────────────────────────────────────────────────

IS_STEAMDECK=0
if [ -f /etc/os-release ]; then
    . /etc/os-release
    [[ "${ID:-}" == "steamos" ]] && IS_STEAMDECK=1
fi
[ $IS_STEAMDECK -eq 1 ] && info "Steam Deck detected" || info "Platform: ${PRETTY_NAME:-Linux}"

if [ $IS_STEAMDECK -eq 1 ]; then
    INSTALL_LOG="/home/deck/.local/share/app.hiddify.com/install-debug.log"
else
    INSTALL_LOG="/tmp/hiddify-install-debug.log"
fi
mkdir -p "$(dirname "$INSTALL_LOG")" 2>/dev/null || true
touch "$INSTALL_LOG" 2>/dev/null || true
exec > >(tee -a "$INSTALL_LOG") 2>&1
info "Installer debug log: $INSTALL_LOG"

# ── Uninstall menu (shown when already installed) ───────────────────────────────

stop_hiddify_processes() {
    info "  Stopping all Hiddify processes..."

    # Stop system services (including Hiddify v5.9+ HiddifyAdminBG.service)
    systemctl stop hiddify.service 2>/dev/null || true
    systemctl stop HiddifyAdminBG.service 2>/dev/null || true

    # Stop user service (used by Decky plugin)
    su -l deck -c "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus systemctl --user stop hiddify 2>/dev/null" 2>/dev/null || true

    # Stop transient GUI-managed services (app-hiddify@<uuid>.service)
    su -l deck -c "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus systemctl --user list-units 'app-hiddify@*.service' --no-legend --plain --no-pager 2>/dev/null" 2>/dev/null \
        | awk '{print $1}' \
        | while read -r unit; do
            [ -n "$unit" ] && su -l deck -c "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus systemctl --user stop '$unit' 2>/dev/null" 2>/dev/null || true
          done

    # Kill GUI process (may be launched as ./hiddify — match by process name)
    pkill -TERM -x hiddify 2>/dev/null || true
    sleep 1
    pkill -KILL -x hiddify 2>/dev/null || true

    # Kill CLI (HiddifyCli run / admin_bgservice / any variant)
    pkill -TERM -f "HiddifyC[l]i" 2>/dev/null || true
    sleep 1
    pkill -KILL -f "HiddifyC[l]i" 2>/dev/null || true

    # Free gRPC port and remove tun0 interface
    fuser -k 17078/tcp 2>/dev/null || true
    ip link delete tun0 2>/dev/null || true
}

uninstall_hiddify() {
    info "Uninstalling Hiddify..."

    # ── 1. Stop all processes ───────────────────────────────────────────────
    stop_hiddify_processes

    # Disable & remove system services (including Hiddify v5.9+ HiddifyAdminBG.service)
    systemctl disable hiddify.service 2>/dev/null || true
    systemctl disable HiddifyAdminBG.service 2>/dev/null || true
    rm -f /etc/systemd/system/hiddify.service /etc/systemd/system/HiddifyAdminBG.service
    rm -rf /etc/systemd/system/HiddifyAdminBG.service.d /var/lib/hiddify-admin-bgservice
    systemctl daemon-reload 2>/dev/null || true

    # Disable & remove user service
    su -l deck -c "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus systemctl --user disable hiddify 2>/dev/null; systemctl --user daemon-reload 2>/dev/null" 2>/dev/null || true
    rm -f /home/deck/.config/systemd/user/hiddify.service

    # ── 2. Remove Decky plugin ──────────────────────────────────────────────

    PLUGIN_DIR="/home/deck/homebrew/plugins/decky-hiddify"
    if [ -d "$PLUGIN_DIR" ]; then
        info "  Removing Decky plugin..."
        rm -rf "$PLUGIN_DIR"
        systemctl restart plugin_loader 2>/dev/null || true
        ok "Decky plugin removed"
    fi

    # ── 3. Remove sudoers and polkit rules ──────────────────────────────────
    rm -f /etc/sudoers.d/hiddify /etc/sudoers.d/zz-hiddify /etc/sudoers.d/zz-deck-nopasswd
    rm -f /etc/polkit-1/rules.d/10-hiddify.rules
    rm -f /usr/share/polkit-1/rules.d/10-hiddify.rules
    systemctl restart polkit 2>/dev/null || true

    # ── 4. Remove application files and persistent state ────────────────────
    rm -rf "$INSTALL_DIR"
    rm -rf "$APP_DIR"
    rm -rf "$SYSTEM_APP_DIR"

    # ── 5. Remove desktop integration ───────────────────────────────────────
    if [ $IS_STEAMDECK -eq 1 ]; then
        rm -f /home/deck/.local/share/applications/hiddify.desktop
        rm -f /home/deck/Desktop/hiddify.desktop
        rm -f /home/deck/.local/share/icons/hicolor/256x256/apps/hiddify.png
        su -l deck -c "gtk-update-icon-cache ~/.local/share/icons/hicolor/ 2>/dev/null" 2>/dev/null || true
        steamos-readonly enable 2>/dev/null || true
    else
        rm -f /usr/share/applications/hiddify.desktop
        rm -f /usr/share/icons/hicolor/256x256/apps/hiddify.png
        update-desktop-database /usr/share/applications 2>/dev/null || true
    fi

    echo ""
    echo -e "${GREEN}✓ Hiddify fully removed (client, plugin, services, saved state).${NC}"
}

if [ -d "$INSTALL_DIR" ] && [ -f "$INSTALL_DIR/HiddifyCli" ]; then
    if [ "${HIDDIFY_CLEAN_INSTALL:-0}" = "1" ]; then
        info "Clean install requested — removing previous Hiddify installation first..."
        uninstall_hiddify
    else
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo -e "${YELLOW}Hiddify is already installed in $INSTALL_DIR${NC}"
    echo ""
    echo "  [1] Reinstall (update)"
    echo "  [2] Uninstall completely"
    echo "  [3] Cancel"
    echo ""
    read -r -p "Choice [1/2/3]: " CHOICE
    case "$CHOICE" in
        2)
            uninstall_hiddify
            exit 0
            ;;
        3)
            echo "Cancelled."
            exit 0
            ;;
        *)
            info "Reinstalling..."
            ;;
    esac
    fi
fi

# ── [1/6] Install files ─────────────────────────────────────────────────────────

echo ""
info "[1/6] Installing files to $INSTALL_DIR..."

# Stop any running Hiddify / Game Mode / HiddifyAdminBG processes before replacing binaries
stop_hiddify_processes

# SteamOS: /usr is a read-only filesystem; /opt lives on a separate persistent partition
if [ $IS_STEAMDECK -eq 1 ]; then
    steamos-readonly disable 2>/dev/null || true
fi

rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
cp -r "$SCRIPT_DIR/." "$INSTALL_DIR/"

# Remove installer-only files from the install directory
rm -f "$INSTALL_DIR/install.sh" \
      "$INSTALL_DIR/setup.sh" \
      "$INSTALL_DIR/setup-clean.sh" \
      "$INSTALL_DIR/wizard.py" \
      "$INSTALL_DIR/hiddify.service" 2>/dev/null || true

# Remove conflicting system libs (libssl/libcrypto/libgcc conflict with system versions)
for lib in libcrypto.so.3 libssl.so.3 libgcc_s.so.1; do
    rm -f "$INSTALL_DIR/lib/$lib" 2>/dev/null && warn "  removed conflicting lib: $lib" || true
done

# Set permissions: directory readable by regular users
chmod -R a+rX "$INSTALL_DIR"
chmod +x "$INSTALL_DIR/hiddify" "$INSTALL_DIR/HiddifyCli" 2>/dev/null || true

ok "Files installed"

# ── [2/6] patchelf + setcap ────────────────────────────────────────────────────

echo ""
info "[2/6] Applying patchelf and capabilities..."

# Find patchelf: bundled first, then system
if [ -f "$INSTALL_DIR/_tools/patchelf" ]; then
    PATCHELF="$INSTALL_DIR/_tools/patchelf"
    chmod +x "$PATCHELF"
elif command -v patchelf &>/dev/null; then
    PATCHELF=patchelf
else
    PATCHELF=""
    warn "patchelf not found — binaries will only work from $INSTALL_DIR"
fi

if [ -n "$PATCHELF" ]; then
    # HiddifyCli: replace relative ./lib/hiddify-core.so with bare name + absolute RPATH
    # This allows running from any CWD (cache.db is created in CWD)
    "$PATCHELF" --replace-needed ./lib/hiddify-core.so hiddify-core.so \
        "$INSTALL_DIR/HiddifyCli" 2>/dev/null || true
    "$PATCHELF" --set-rpath "$INSTALL_DIR/lib:$INSTALL_DIR/usr/lib" \
        "$INSTALL_DIR/HiddifyCli" 2>/dev/null || true

    # hiddify GUI: absolute RPATH (required when setcap strips LD_LIBRARY_PATH)
    "$PATCHELF" --set-rpath "$INSTALL_DIR/lib:$INSTALL_DIR/usr/lib" \
        "$INSTALL_DIR/hiddify" 2>/dev/null || true

    # libtray_manager_plugin.so: needs ayatana libs from $INSTALL_DIR/lib
    # DT_RUNPATH of the main binary does not propagate to indirect dependencies
    "$PATCHELF" --set-rpath "$INSTALL_DIR/lib" \
        "$INSTALL_DIR/lib/libtray_manager_plugin.so" 2>/dev/null || true

    ok "patchelf applied (absolute RPATH)"
fi

# setcap: CAP_NET_ADMIN is required to create the TUN interface
# Must be applied AFTER patchelf (patchelf resets capabilities)
if command -v setcap &>/dev/null; then
    setcap 'cap_net_admin,cap_net_bind_service,cap_net_raw=+eip' "$INSTALL_DIR/HiddifyCli"
    setcap 'cap_net_admin,cap_net_bind_service,cap_net_raw=+eip' "$INSTALL_DIR/hiddify"
    ok "setcap applied (CAP_NET_ADMIN, CAP_NET_BIND_SERVICE, CAP_NET_RAW)"
else
    warn "setcap not found — VPN requires root or AmbientCapabilities"
fi

# Passwordless sudo for HiddifyCli and restricted cleanup helpers used by the Decky plugin
SUDOERS_FILE="/etc/sudoers.d/zz-hiddify"
SUDOERS_TMP="/etc/sudoers.d/.zz-hiddify.tmp"
cat > "$SUDOERS_TMP" <<EOF
deck ALL=(root) NOPASSWD: $INSTALL_DIR/HiddifyCli *
deck ALL=(root) NOPASSWD: /usr/bin/ip link delete tun0
deck ALL=(root) NOPASSWD: /usr/bin/fuser -k 17078/tcp
EOF
chown root:root "$SUDOERS_TMP" 2>/dev/null || true
chmod 0440 "$SUDOERS_TMP"
if command -v visudo >/dev/null 2>&1 && ! visudo -cf "$SUDOERS_TMP" >/dev/null 2>&1; then
    rm -f "$SUDOERS_TMP"
    warn "Generated sudoers file failed visudo validation — skipped $SUDOERS_FILE"
else
    mv -f "$SUDOERS_TMP" "$SUDOERS_FILE"
    ok "Passwordless sudo configured for HiddifyCli and restricted cleanup helpers"
fi

# Polkit rule — allow deck user to configure DNS/routes without password prompts.
# SteamOS can ask through either systemd-resolved (resolve1) or systemd-networkd
# (network1), depending on the caller. Write both /etc and /usr/share locations:
# /etc is the writable overlay; /usr/share is the system policy fallback.
POLKIT_RULE='polkit.addRule(function(action, subject) {
    var YES = polkit.Result.YES;
    var permission = {
        "org.freedesktop.resolve1.set-domains": YES,
        "org.freedesktop.resolve1.set-default-route": YES,
        "org.freedesktop.resolve1.set-dns-servers": YES,
        "org.freedesktop.resolve1.set-dns-over-tls": YES,
        "org.freedesktop.resolve1.set-dnssec": YES,
        "org.freedesktop.resolve1.set-dnssec-negative-trust-anchors": YES,
        "org.freedesktop.resolve1.set-llmnr": YES,
        "org.freedesktop.resolve1.set-mdns": YES,
        "org.freedesktop.resolve1.revert": YES,
        "org.freedesktop.resolve1.flush-caches": YES,
        "org.freedesktop.resolve1.reset-server-features": YES,
        "org.freedesktop.resolve1.reset-statistics": YES,
        "org.freedesktop.network1.set-domains": YES,
        "org.freedesktop.network1.set-default-route": YES,
        "org.freedesktop.network1.set-dns-servers": YES,
        "org.freedesktop.network1.set-dns-over-tls": YES,
        "org.freedesktop.network1.set-dnssec": YES,
        "org.freedesktop.network1.set-dnssec-negative-trust-anchors": YES,
        "org.freedesktop.network1.set-llmnr": YES,
        "org.freedesktop.network1.set-mdns": YES,
        "org.freedesktop.network1.revert-dns": YES,
        "org.freedesktop.network1.reconfigure": YES,
        "org.freedesktop.network1.reload": YES,
        "org.freedesktop.network1.renew": YES,
        "org.freedesktop.network1.forcerenew": YES,
        "org.freedesktop.NetworkManager.network-control": YES,
        "org.freedesktop.NetworkManager.reload": YES,
        "org.freedesktop.NetworkManager.settings.modify.global-dns": YES,
        "org.freedesktop.NetworkManager.settings.modify.system": YES,
        "org.freedesktop.NetworkManager.settings.modify.own": YES,
        "org.freedesktop.NetworkManager.wifi.share.open": YES
    };
    if (subject.user == "deck") {
        return permission[action.id];
    }
});
'

install_polkit_rule() {
    local polkit_dir="$1"
    local polkit_tmp="$polkit_dir/.10-hiddify.rules.tmp"
    mkdir -p "$polkit_dir" 2>/dev/null || return 1
    printf '%s' "$POLKIT_RULE" > "$polkit_tmp" 2>/dev/null || return 1
    chown root:root "$polkit_tmp" 2>/dev/null || true
    chmod 0644 "$polkit_tmp" 2>/dev/null || return 1
    mv -f "$polkit_tmp" "$polkit_dir/10-hiddify.rules" 2>/dev/null || return 1
}

POLKIT_WRITTEN=0
for POLKIT_DIR in /etc/polkit-1/rules.d /usr/share/polkit-1/rules.d; do
    if install_polkit_rule "$POLKIT_DIR"; then
        POLKIT_WRITTEN=1
        info "  polkit rule written to $POLKIT_DIR"
    else
        warn "  could not write polkit rule to $POLKIT_DIR"
    fi
done
if [ "$POLKIT_WRITTEN" -eq 1 ]; then
    systemctl restart polkit 2>/dev/null || true
    ok "Polkit rule configured (no password for DNS/route/NM changes)"
else
    warn "Polkit rule was not installed; DNS/route changes may still ask for authentication"
fi

# GUI wrapper script (used by the desktop shortcut)
# Stop Game Mode managed VPN service before launching Desktop GUI so they never
# collide on 127.0.0.1:17078 (Hiddify v5.9+ uses mTLS gRPC) or tun0.
# Also ensure USER is set (required by Hiddify v5.9+ to own control.secret) and
# bring up HiddifyAdminBG.service if installed and stopped (issue #22).
cat > "$INSTALL_DIR/hiddify-gui" << 'WRAPPER'
#!/bin/bash
export USER="${USER:-$(id -un)}"
systemctl --user stop hiddify 2>/dev/null || true
DIR="$(dirname "$(readlink -f "$0")")"
if [ -f /etc/systemd/system/HiddifyAdminBG.service ] && ! systemctl is-active --quiet HiddifyAdminBG.service 2>/dev/null; then
    sudo -n "$DIR/HiddifyCli" admin_bgservice start >/dev/null 2>&1 || true
fi
cd "$DIR"
exec ./hiddify "$@"
WRAPPER
chmod a+rx "$INSTALL_DIR/hiddify-gui"

setup_admin_bg_service() {
    local owner="$1"
    local bg_dir="/var/lib/hiddify-admin-bgservice"
    local bg_unit="/etc/systemd/system/HiddifyAdminBG.service"
    local bg_dropin_dir="/etc/systemd/system/HiddifyAdminBG.service.d"

    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        warn "  systemd not active — skipping HiddifyAdminBG.service setup"
        return 0
    fi

    if [ -z "$owner" ] || ! id -u "$owner" >/dev/null 2>&1; then
        owner="root"
    fi

    info "  Configuring HiddifyAdminBG.service for Desktop VPN mode (owner: $owner)..."

    # Remove any stale unit so kardianos/service cannot hit its disabled-unit
    # Uninstall() early-return / 'Init already exists' bug on reinstall.
    systemctl stop HiddifyAdminBG.service 2>/dev/null || true
    systemctl disable HiddifyAdminBG.service 2>/dev/null || true
    rm -f "$bg_unit"
    systemctl daemon-reload 2>/dev/null || true

    # Repair 0700 directories left by AppImage or strict umasks (upstream
    # hiddify/hiddify-app#2822 / hiddify-core 6f90f99) and clear stale build.id.
    if [ -L "$bg_dir" ]; then
        rm -f "$bg_dir"
    fi
    mkdir -p "$bg_dir"
    chown root:root "$bg_dir"
    chmod 0711 "$bg_dir"
    rm -f "$bg_dir/build.id"

    # Guarantee readable build.id (0644) across future restarts/reboots even if
    # the host sets a restrictive systemd DefaultUMask.
    mkdir -p "$bg_dropin_dir"
    cat > "$bg_dropin_dir/10-umask.conf" << 'DROPIN'
[Service]
UMask=0022
DROPIN
    chmod 0644 "$bg_dropin_dir/10-umask.conf"
    systemctl daemon-reload 2>/dev/null || true

    local install_out=""
    if ! install_out="$( (umask 0022 && "$INSTALL_DIR/HiddifyCli" admin_bgservice install "$owner") 2>&1 )"; then
        warn "  HiddifyAdminBG.service install returned non-zero: $install_out"
    fi

    local expected_build_id=""
    expected_build_id="$("$INSTALL_DIR/HiddifyCli" admin_bgservice build-id 2>/dev/null | awk 'NF {print $1; exit}' || true)"

    local ready=0
    local i
    for i in $(seq 1 20); do
        chmod 0711 "$bg_dir" 2>/dev/null || true
        if [ -f "$bg_dir/control.secret" ]; then
            chown "$owner" "$bg_dir/control.secret" 2>/dev/null || true
            chmod 0600 "$bg_dir/control.secret" 2>/dev/null || true
        fi
        if [ -f "$bg_dir/build.id" ]; then
            chmod 0644 "$bg_dir/build.id" 2>/dev/null || true
        fi

        local stamped=""
        [ -f "$bg_dir/build.id" ] && stamped="$(tr -d '[:space:]' < "$bg_dir/build.id" 2>/dev/null || true)"

        local port_up=0
        if command -v ss >/dev/null 2>&1; then
            ss -ltn 2>/dev/null | grep -q ':18020[[:space:]]' && port_up=1 || true
        elif timeout 1 bash -c 'exec 3<>/dev/tcp/127.0.0.1/18020' 2>/dev/null; then
            port_up=1
        fi

        if systemctl is-active --quiet HiddifyAdminBG.service 2>/dev/null \
           && [ -n "$stamped" ] \
           && { [ -z "$expected_build_id" ] || [ "$stamped" = "$expected_build_id" ]; } \
           && [ "$port_up" -eq 1 ]; then
            ready=1
            break
        fi
        sleep 0.5
    done

    chmod 0711 "$bg_dir" 2>/dev/null || true
    [ -f "$bg_dir/control.secret" ] && chown "$owner" "$bg_dir/control.secret" 2>/dev/null && chmod 0600 "$bg_dir/control.secret" 2>/dev/null || true
    [ -f "$bg_dir/build.id" ] && chmod 0644 "$bg_dir/build.id" 2>/dev/null || true

    if [ "$ready" -eq 1 ]; then
        if [ "$owner" != "root" ] && ! su -s /bin/sh "$owner" -c "test -r '$bg_dir/control.secret' && test -r '$bg_dir/build.id'" 2>/dev/null; then
            warn "  HiddifyAdminBG.service is running, but $owner cannot read $bg_dir credentials"
        else
            ok "HiddifyAdminBG.service installed and ready (Desktop VPN mode)"
        fi
    else
        warn "  HiddifyAdminBG.service did not become ready within 10s (Desktop VPN mode may prompt for auth)"
        journalctl -u HiddifyAdminBG.service -n 20 --no-pager 2>/dev/null || true
    fi
}

# ── [3/6] systemd service ──────────────────────────────────────────────────────

echo ""
info "[3/6] Configuring systemd service..."

if [ $IS_STEAMDECK -eq 1 ]; then
    # SteamOS: user service (lives in /home — survives OS A/B updates)
    # HiddifyCli gets caps via setcap (user services don't support AmbientCapabilities)
    SERVICE_DIR="/home/deck/.config/systemd/user"
    mkdir -p "$APP_DIR" "$SYSTEM_APP_DIR"
    if [ -d "$APP_DIR/data" ] && [ ! -L "$APP_DIR/data" ]; then
        mkdir -p "$SYSTEM_APP_DIR/data"
        cp -a "$APP_DIR/data/." "$SYSTEM_APP_DIR/data/" 2>/dev/null || true
        rm -rf "$APP_DIR/data"
    fi
    if [ ! -e "$APP_DIR/data" ]; then
        mkdir -p "$SYSTEM_APP_DIR/data"
        ln -s "$SYSTEM_APP_DIR/data" "$APP_DIR/data"
    fi
    if [ -d "$APP_DIR/configs" ] && [ ! -L "$APP_DIR/configs" ]; then
        mkdir -p "$SYSTEM_APP_DIR/configs"
        cp -a "$APP_DIR/configs/." "$SYSTEM_APP_DIR/configs/" 2>/dev/null || true
        rm -rf "$APP_DIR/configs"
    fi
    if [ ! -e "$APP_DIR/configs" ]; then
        mkdir -p "$SYSTEM_APP_DIR/configs"
        ln -s "$SYSTEM_APP_DIR/configs" "$APP_DIR/configs"
    fi
    if [ -f "$APP_DIR/db.sqlite" ] && [ ! -L "$APP_DIR/db.sqlite" ]; then
        cp -a "$APP_DIR/db.sqlite" "$SYSTEM_APP_DIR/db.sqlite" 2>/dev/null || true
        rm -f "$APP_DIR/db.sqlite"
    fi
    if [ ! -e "$APP_DIR/db.sqlite" ]; then
        touch "$SYSTEM_APP_DIR/db.sqlite"
        ln -s "$SYSTEM_APP_DIR/db.sqlite" "$APP_DIR/db.sqlite"
    fi
    mkdir -p "$SERVICE_DIR"

    HIDDIFY_SETTINGS_PATH="$APP_DIR/data/decky-hiddify-settings.json"
    cat > "$HIDDIFY_SETTINGS_PATH" << 'JSON'
{
  "region": "ru",
  "balancer-strategy": "round-robin",
  "block-ads": false,
  "use-xray-core-when-possible": false,
  "execute-config-as-is": false,
  "log-level": "warn",
  "resolve-destination": false,
  "ipv6-mode": "ipv4_only",
  "remote-dns-address": "tcp://8.8.8.8",
  "remote-dns-domain-strategy": "",
  "direct-dns-address": "1.1.1.1",
  "direct-dns-domain-strategy": "",
  "mixed-port": 12334,
  "tproxy-port": 12335,
  "direct-port": 12337,
  "redirect-port": 12336,
  "tun-implementation": "gvisor",
  "mtu": 9000,
  "strict-route": true,
  "connection-test-url": "http://captive.apple.com/hotspot-detect.html",
  "url-test-interval": 600,
  "enable-clash-api": true,
  "clash-api-port": 16756,
  "enable-tun": true,
  "set-system-proxy": false,
  "bypass-lan": false,
  "allow-connection-from-lan": false,
  "enable-fake-dns": false,
  "independent-dns-cache": true,
  "rules": [],
  "tls-tricks": {
    "enable-fragment": false,
    "fragment-size": "10-30",
    "fragment-sleep": "2-8",
    "mixed-sni-case": false,
    "enable-padding": false,
    "padding-size": "1-1500"
  },
  "warp": {
    "enable": false,
    "mode": "warp_over_proxy",
    "wireguard-config": "",
    "license-key": "",
    "account-id": "",
    "access-token": "",
    "clean-ip": "auto",
    "clean-port": 0,
    "noise": "1-3",
    "noise-size": "10-30",
    "noise-delay": "10-30",
    "noise-mode": "m4"
  },
  "warp2": {
    "enable": false,
    "mode": "warp_over_proxy",
    "wireguard-config": "",
    "license-key": "",
    "account-id": "",
    "access-token": "",
    "clean-ip": "auto",
    "clean-port": 0,
    "noise": "1-3",
    "noise-size": "10-30",
    "noise-delay": "10-30",
    "noise-mode": "m4"
  }
}
JSON

    cat > "$SERVICE_DIR/hiddify.service" << EOF
[Unit]
Description=Hiddify VPN Core Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
# CWD: cache.db is created here (user-writable); hiddify-core.so is found via absolute RUNPATH
WorkingDirectory=/home/deck/.local/share/app.hiddify.com
Environment=HOME=/home/deck USER=deck
ExecStart=$INSTALL_DIR/HiddifyCli run -c /home/deck/.local/share/app.hiddify.com/data/current-config.json --tun -d /home/deck/.local/share/app.hiddify.com/data/decky-hiddify-settings.json
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
EOF

    chown deck:deck "$SERVICE_DIR/hiddify.service"
    export XDG_RUNTIME_DIR="/run/user/1000"
    su -l deck -c "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus systemctl --user daemon-reload && systemctl --user disable hiddify" 2>/dev/null || true
    chown -R deck:deck "$APP_DIR" "$SYSTEM_APP_DIR" 2>/dev/null || true

    ok "User systemd service configured (Steam Deck, manual start only)"
    setup_admin_bg_service "deck"
else
    # Regular Linux: system service with AmbientCapabilities
    CURRENT_USER="${SUDO_USER:-$(logname 2>/dev/null || echo root)}"
    USER_HOME=$(eval echo "~$CURRENT_USER")
    USER_DATA_DIR="$USER_HOME/.local/share/app.hiddify.com"

    cat > "/etc/systemd/system/hiddify.service" << EOF
[Unit]
Description=Hiddify VPN Core Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$USER_DATA_DIR
Environment=HOME=$USER_HOME USER=$CURRENT_USER
ExecStart=$INSTALL_DIR/HiddifyCli run -c $USER_DATA_DIR/data/current-config.json --tun
Restart=on-failure
RestartSec=5
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl disable hiddify 2>/dev/null || true
    ok "System systemd service configured (manual start only)"
    setup_admin_bg_service "$CURRENT_USER"
fi

# ── [4/6] /dev/net/tun ────────────────────────────────────────────────────────

echo ""
info "[4/6] TUN device..."

modprobe tun 2>/dev/null || true
if [ ! -c /dev/net/tun ]; then
    mkdir -p /dev/net
    mknod /dev/net/tun c 10 200
    chmod 0666 /dev/net/tun
    ok "/dev/net/tun created"
else
    ok "/dev/net/tun already exists"
fi

# ── [5/6] Desktop integration ──────────────────────────────────────────────────

echo ""
info "[5/6] Desktop integration..."

if [ $IS_STEAMDECK -eq 1 ]; then
    DECK_HOME="/home/deck"
    mkdir -p "$DECK_HOME/.local/share/icons/hicolor/256x256/apps"
    mkdir -p "$DECK_HOME/.local/share/applications"

    # Application icon
    [ -f "$INSTALL_DIR/hiddify.png" ] && \
        cp "$INSTALL_DIR/hiddify.png" "$DECK_HOME/.local/share/icons/hicolor/256x256/apps/hiddify.png"

    # Create app data directory (required as CWD for HiddifyCli)
    mkdir -p "$DECK_HOME/.local/share/app.hiddify.com/data"

    cat > "$DECK_HOME/.local/share/applications/hiddify.desktop" << EOF
[Desktop Entry]
Type=Application
Name=Hiddify
Exec=$INSTALL_DIR/hiddify-gui
Icon=hiddify
Terminal=false
StartupWMClass=app.hiddify.com
Categories=Network;Internet;
MimeType=x-scheme-handler/hiddify;x-scheme-handler/v2ray;x-scheme-handler/sing-box;
EOF

    # Desktop shortcut
    mkdir -p "$DECK_HOME/Desktop"
    cat > "$DECK_HOME/Desktop/hiddify.desktop" << EOF
[Desktop Entry]
Type=Application
Name=Hiddify
Exec=$INSTALL_DIR/hiddify-gui
Icon=hiddify
Terminal=false
StartupWMClass=app.hiddify.com
Categories=Network;Internet;
MimeType=x-scheme-handler/hiddify;x-scheme-handler/v2ray;x-scheme-handler/sing-box;
EOF

    chown -R deck:deck \
        "$DECK_HOME/.local/share/icons/hicolor/256x256/apps/hiddify.png" \
        "$DECK_HOME/.local/share/applications/hiddify.desktop" \
        "$DECK_HOME/Desktop/hiddify.desktop" \
        "$DECK_HOME/.local/share/app.hiddify.com" 2>/dev/null || true

    # Mark desktop file as trusted (KDE Plasma requires this to launch from desktop)
    chmod +x "$DECK_HOME/Desktop/hiddify.desktop"
    su -l deck -c "gio set ~/Desktop/hiddify.desktop metadata::trusted true 2>/dev/null" 2>/dev/null || true

    # Update KDE icon cache
    su -l deck -c "gtk-update-icon-cache ~/.local/share/icons/hicolor/ 2>/dev/null" 2>/dev/null || true

    steamos-readonly enable 2>/dev/null || true

else
    install -Dm644 "$INSTALL_DIR/hiddify.png" \
        "/usr/share/icons/hicolor/256x256/apps/hiddify.png" 2>/dev/null || true

    cat > "/usr/share/applications/hiddify.desktop" << EOF
[Desktop Entry]
Type=Application
Name=Hiddify
Exec=$INSTALL_DIR/hiddify-gui
Icon=hiddify
Terminal=false
StartupWMClass=app.hiddify.com
Categories=Network;Internet;
MimeType=x-scheme-handler/hiddify;x-scheme-handler/v2ray;x-scheme-handler/sing-box;
EOF

    update-desktop-database /usr/share/applications 2>/dev/null || true
    gtk-update-icon-cache /usr/share/icons/hicolor/ 2>/dev/null || true
fi

ok "Desktop integration done"

# ── [6/6] Decky plugin ────────────────────────────────────────────────────────

if [ $IS_STEAMDECK -eq 1 ]; then
    echo ""
    info "[6/6] Updating Decky plugin..."

    PLUGINS_DIR="/home/deck/homebrew/plugins"
    PLUGIN_DIR="$PLUGINS_DIR/decky-hiddify"
    PLUGIN_ZIP="$INSTALL_DIR/decky-hiddify.zip"
    TMP_PLUGIN_DIR="/tmp/hiddify-decky-plugin"

    if [ ! -d "$PLUGINS_DIR" ]; then
        warn "Decky Loader plugins directory not found — skipping plugin install"
    elif [ ! -f "$PLUGIN_ZIP" ]; then
        warn "Bundled decky-hiddify.zip not found — skipping plugin install"
    elif ! command -v unzip >/dev/null 2>&1; then
        warn "unzip is not installed — skipping plugin install"
    else
        rm -rf "$TMP_PLUGIN_DIR"
        mkdir -p "$TMP_PLUGIN_DIR"

        if unzip -oq "$PLUGIN_ZIP" -d "$TMP_PLUGIN_DIR"; then
            rm -rf "$PLUGIN_DIR"

            if [ -d "$TMP_PLUGIN_DIR/decky-hiddify" ]; then
                mv "$TMP_PLUGIN_DIR/decky-hiddify" "$PLUGIN_DIR"
            else
                mkdir -p "$PLUGIN_DIR"
                cp -r "$TMP_PLUGIN_DIR/." "$PLUGIN_DIR/"
            fi

            chown -R deck:deck "$PLUGIN_DIR" 2>/dev/null || true
            chown -R deck:deck "$APP_DIR" 2>/dev/null || true
            find "$PLUGIN_DIR" -type d -exec chmod 755 {} + 2>/dev/null || true
            find "$PLUGIN_DIR" -type f -exec chmod 644 {} + 2>/dev/null || true
            chmod +x "$PLUGIN_DIR/main.py" 2>/dev/null || true

            systemctl restart plugin_loader 2>/dev/null || true
            ok "Decky plugin updated from bundled ZIP"
        else
            warn "Failed to extract decky-hiddify.zip — plugin left unchanged"
        fi

        rm -rf "$TMP_PLUGIN_DIR"
    fi
fi

# ── Done ──────────────────────────────────────────────────────────────────────

echo ""
ok "Debug logs: $INSTALL_LOG and /home/deck/.local/share/app.hiddify.com/decky-debug.log"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "${GREEN}✓ Hiddify installed!${NC}"
echo ""
echo "VPN control:"
if [ $IS_STEAMDECK -eq 1 ]; then
    echo "  Start:   systemctl --user start hiddify"
    echo "  Stop:    systemctl --user stop hiddify"
    echo "  Status:  systemctl --user status hiddify"
    echo ""
    echo "  Or use the Decky plugin in Quick Access (··· button)"
else
    echo "  Start:   sudo systemctl start hiddify"
    echo "  Stop:    sudo systemctl stop hiddify"
    echo "  Status:  sudo systemctl status hiddify"
fi
echo ""
echo "  GUI:   $INSTALL_DIR/hiddify-gui"
echo "  Logs:  journalctl -u hiddify -f"
echo ""
[ $IS_STEAMDECK -eq 1 ] && echo "  Hiddify will appear in the application menu → Internet"
