#!/bin/bash
set -u

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; }
tty_read() { read -rp "$1" "$2" < /dev/tty; }

REPO="https://github.com/aerodevxp/egpudocksettings"

if [ "$EUID" -ne 0 ]; then
    error "Run as root: sudo bash $0"
    exit 1
fi

for c in git curl; do
    command -v "$c" >/dev/null 2>&1 || { error "Missing required command: $c"; exit 1; }
done

# Target user
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    USER_NAME="$SUDO_USER"
else
    USER_NAME=$(getent passwd 1000 | cut -d: -f1)
fi
[ -z "$USER_NAME" ] && { error "Could not determine target user"; exit 1; }

USER_HOME=$(getent passwd "$USER_NAME" | cut -d: -f6)
[ -z "$USER_HOME" ] && { error "No home directory for $USER_NAME"; exit 1; }

TARGET="$USER_HOME/.docksettings"
SCRIPT="$TARGET/docksettings.sh"

info "Target user: ${CYAN}$USER_NAME${NC} (${CYAN}$USER_HOME${NC})"
info "Install path: ${CYAN}$TARGET${NC}"

echo ""
echo -e "${CYAN}=== Configuration ===${NC}"
echo "Docksettings keeps per-GPU copies of tracked config files and shader caches."
echo "Tracked paths live in docksettings_db.csv / cachesettings_db.csv in the repo."
echo ""

# ============================================================
# Fetch
# ============================================================
if [ -d "$TARGET/.git" ]; then
    info "Existing checkout found, updating..."

    DIRTY=0
    sudo -u "$USER_NAME" git -C "$TARGET" diff --quiet || DIRTY=1
    sudo -u "$USER_NAME" git -C "$TARGET" diff --cached --quiet || DIRTY=1

    if [ "$DIRTY" = 1 ]; then
        warn "Local modifications detected — stashing for the update."
        sudo -u "$USER_NAME" git -C "$TARGET" stash push -u -m "install.sh $(date +%s)" || {
            error "Stash failed; aborting rather than pulling over your edits."
            exit 1
        }
        STASHED=1
    else
        STASHED=0
    fi

    if ! sudo -u "$USER_NAME" git -c pull.rebase=false -C "$TARGET" pull --no-edit; then
        error "Pull failed."
        if [ "$STASHED" = 1 ]; then
            warn "Your edits are safe in: git -C $TARGET stash list"
        fi
        exit 1
    fi

    if [ "$STASHED" = 1 ]; then
        if sudo -u "$USER_NAME" git -C "$TARGET" stash pop; then
            info "Local edits re-applied."
        else
            warn "Stash did not apply cleanly — upstream changed the same lines."
            sudo -u "$USER_NAME" git -C "$TARGET" checkout -- .
            for f in docksettings_db.csv cachesettings_db.csv; do
                if sudo -u "$USER_NAME" git -C "$TARGET" checkout 'stash@{0}' -- "$f" 2>/dev/null; then
                    info "Kept your $f from the stash."
                fi
            done
            warn "Upstream version of docksettings.sh kept (your local copy is in the stash)."
            warn "Review with: git -C $TARGET stash show -p"
        fi
    fi
elif [ -d "$TARGET" ] && [ -n "$(ls -A "$TARGET" 2>/dev/null)" ]; then
    warn "$TARGET exists and is not a git checkout. Leaving contents alone."
else
    info "Cloning..."
    sudo -u "$USER_NAME" git clone "$REPO" "$TARGET" || { error "Clone failed"; exit 1; }
fi
# ============================================================
# Profile tree
# ============================================================
info "Preparing profile tree..."
sudo -u "$USER_NAME" mkdir -p \
    "$TARGET/docksettings/profiles/igpu" \
    "$TARGET/docksettings/profiles/egpu" \
    "$TARGET/docksettings/backups" \
    "$TARGET/docksettings/cachedata/profiles/igpu" \
    "$TARGET/docksettings/cachedata/profiles/egpu"

for f in "$TARGET/docksettings/master_map.txt" "$TARGET/docksettings/cachedata/cache_map.txt"; do
    [ -f "$f" ] || sudo -u "$USER_NAME" touch "$f"
done

if [ ! -f "$TARGET/docksettings/global_state" ]; then
    sudo -u "$USER_NAME" printf 'unknown\n' > "$TARGET/docksettings/global_state"
    info "Initialised state to 'unknown' (first run backs up to both profiles)."
fi

chown -R "$USER_NAME":"$USER_NAME" "$TARGET/docksettings"

# ============================================================
# udev rule
# ============================================================
echo ""
echo -e "${CYAN}=== udev rule ===${NC}"
echo "The shipped rule fires on any VGA-class PCI add/remove, which also trips on"
echo "the iGPU at boot and can fight a separate watcher service."
echo ""

INSTALL_RULE="n"
tty_read "Install udev rule? (y/N): " INSTALL_RULE || true

if [ "$INSTALL_RULE" = "y" ] || [ "$INSTALL_RULE" = "Y" ]; then
    EGPU_ID=""
    echo ""
    lspci -nn | grep -E 'VGA|3D|Display' || true
    echo ""
    tty_read "eGPU PCI ID to restrict the rule to (blank = any VGA device): " EGPU_ID || true

    RULE=/etc/udev/rules.d/99-egpu-config.rules

    if [ -n "$EGPU_ID" ]; then
        VENDOR="0x${EGPU_ID%%:*}"
        DEVICE="0x${EGPU_ID##*:}"
        MATCH=", ATTR{vendor}==\"$VENDOR\", ATTR{device}==\"$DEVICE\""
        info "Rule restricted to $VENDOR:$DEVICE"
    else
        MATCH=""
        warn "Unrestricted rule — it will also fire on iGPU add/remove."
    fi

    cat > "$RULE" << RULE_EOF
ACTION=="add", SUBSYSTEM=="pci", ATTR{class}=="0x030000"$MATCH, RUN+="$SCRIPT -u -g egpu"
ACTION=="remove", SUBSYSTEM=="pci", ATTR{class}=="0x030000"$MATCH, RUN+="$SCRIPT -u -g igpu"
RULE_EOF

    chmod 644 "$RULE"
    udevadm control --reload-rules
    info "Installed $RULE"
fi

# ============================================================
# Initial run
# ============================================================
echo ""
SEED="n"
tty_read "Run an initial pass now to populate profiles? (Y/n): " SEED || true

if [ "$SEED" != "n" ] && [ "$SEED" != "N" ]; then
    RENDER=$(ls /dev/dri/renderD* 2>/dev/null | wc -l)
    HW="igpu"
    [ "$RENDER" -gt 1 ] && HW="egpu"
    info "Hardware reports ${CYAN}$HW${NC} — running once to seed profiles."
    sudo -u "$USER_NAME" "$SCRIPT" -g "$HW" || warn "Initial run returned non-zero; review the log."
else
    info "Skipped. Run it yourself with: $SCRIPT -g igpu"
fi

# ============================================================
# Summary
# ============================================================
echo ""
info "=== Done ==="
echo "  Script:  $SCRIPT"
echo "  Log:     $TARGET/docksettings/global.log"
echo "  DBs:     $TARGET/docksettings_db.csv, $TARGET/cachesettings_db.csv"
echo "  State:   $TARGET/docksettings/global_state ($(cat "$TARGET/docksettings/global_state" 2>/dev/null))"
echo ""
echo "Add files to track by editing the CSVs (absolute paths, or ~ / \$HOME)."
echo "Switch with: sudo -u $USER_NAME $SCRIPT -g egpu   (or -g igpu)"
