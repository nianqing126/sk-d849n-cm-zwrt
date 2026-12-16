#!/usr/bin/env bash
# Reproducible ZWRT (ImmortalWrt 25.12.1 + Linux 7.3.7) build script for Skyworth SK-D847N
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/build/zwrt}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"

ZWRT_REPO="${ZWRT_REPO:-https://github.com/fxfall/ZWRT.git}"
ZWRT_COMMIT="${ZWRT_COMMIT:-d3e73022c7eadf5e5f6b7bc523175f0337638af0}"
JOBS="${JOBS:-$(nproc)}"

mkdir -p "$(dirname "$WORK_DIR")" "$OUT_DIR"

if [ ! -d "$WORK_DIR/.git" ]; then
    echo "==> Initializing ZWRT repo ($ZWRT_COMMIT)..."
    mkdir -p "$WORK_DIR"
    git -C "$WORK_DIR" init
    git -C "$WORK_DIR" remote add origin "$ZWRT_REPO"
fi

echo "==> Checking out pinned ZWRT commit $ZWRT_COMMIT..."
git -C "$WORK_DIR" fetch origin --tags
git -C "$WORK_DIR" checkout -f "$ZWRT_COMMIT"
git -C "$WORK_DIR" clean -fd -e dl -e .ccache

echo "==> Applying SK-D847N patches (tolerant: skip patches that no longer apply on next)..."
for p in "$ROOT_DIR"/zwrt/patches/*.patch; do
    [ -e "$p" ] || continue
    echo "    applying $(basename "$p")"
    if git -C "$WORK_DIR" apply "$p"; then
        echo "    OK: $(basename "$p")"
    else
        echo "    SKIPPED (not applicable on next): $(basename "$p")"
    fi
done

echo "==> Copying SK-D847N overlay files..."
cp -a "$ROOT_DIR"/zwrt/overlay/. "$WORK_DIR/"

# GitHub web-upload drops the executable bit. Restore +x for scripts that are
# executed directly by procd/hotplug (source-included files do not need this).
echo "==> Restoring executable bits on overlay scripts..."
SMP_BASE="$WORK_DIR/target/linux/zte/zx279133/base-files/etc"
for f in \
    "$SMP_BASE/hotplug.d/net/30-sk-d847n-rps" \
    "$SMP_BASE/init.d/sk-d847n-smp" \
    "$SMP_BASE/uci-defaults/99-sk-d847n-smp" \
    "$WORK_DIR/package/base-files/files/etc/init.d/boardjson-fix" \
    "$WORK_DIR/package/base-files/files/etc/uci-defaults/99-boardjson-fix"
do
    if [ -f "$f" ]; then
        chmod +x "$f" && echo "    +x: $(basename "$f")"
    fi
done

# next already ships PCIe + pinctrl support (242-pci-zx279133-pcie.patch,
# 110-pinctrl-zx279133.patch). The legacy overlay files below are duplicates
# and would make the in-tree 242 patch fail ("pcie-zx279133.c already exists").
# Remove them so next's built-in (more complete, MSI-capable) driver is used.
echo "==> Removing legacy PCIe overlay files superseded by next..."
rm -f "$WORK_DIR/target/linux/zte/files/drivers/pci/controller/dwc/pcie-zx279133.c"
rm -f "$WORK_DIR/target/linux/zte/patches-7.3/246-pinctrl-zx279133-pcie.patch"
rm -f "$WORK_DIR/target/linux/zte/patches-7.3/247-pci-dwc-zx279133-pcie.patch"

cd "$WORK_DIR"

echo "==> Updating and installing feeds..."
./scripts/feeds update -a
./scripts/feeds install -a

# SK-D847N LuCI cosmetic fix (2026-12-13):
# The "Really switch protocol?" confirm button shows on every interface on
# some mobile browsers. Root cause: interfaces.js builds the button's depends
# against `uci.get(...proto)`, but the protocol dropdown falls back to
# default 'none' during mobile JS init, so 'none' != saved proto -> button
# stays visible. Fix: make the dropdown default to the interface's actual
# saved proto, so the button only appears when the user really changes proto.
# This is purely cosmetic; it does not touch network config or WOE.
echo "==> Patching LuCI interfaces.js (auto-detect current protocol)..."
IFACE_JS="$WORK_DIR/feeds/luci/modules/luci-mod-network/htdocs/luci-static/resources/view/network/interfaces.js"
if [ -f "$IFACE_JS" ] && grep -q "proto_select.default = 'none';" "$IFACE_JS"; then
    sed -i "s/proto_select.default = 'none';/proto_select.default = uci.get('network', s.section, 'proto') || 'none';/" "$IFACE_JS"
    echo "    OK: patched $IFACE_JS"
else
    echo "    WARN: interfaces.js not found or upstream changed; skip patch (cosmetic only, safe)"
fi

# SK-D847N: append the build date/time to the END of LuCI "Firmware Version".
# The value is rendered in luci-mod-status include/10_system.js as:
#   [firmware, luciversion.branch].filter(Boolean).join(' / ')
# which yields the original two-line text from the screenshot. Appending after
# that join keeps every original field intact and only adds " (Build ...)"
# at the very end. Cosmetic only - does not touch network/WoE/config.
echo "==> Appending build date/time to LuCI Firmware Version..."
STATUS_JS="$WORK_DIR/feeds/luci/modules/luci-mod-status/htdocs/luci-static/resources/view/status/include/10_system.js"
BUILD_STAMP="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M') CST"
if [ -f "$STATUS_JS" ]; then
    STATUS_JS="$STATUS_JS" BUILD_STAMP="$BUILD_STAMP" python3 - <<'PY'
import os
p = os.environ["STATUS_JS"]
stamp = os.environ["BUILD_STAMP"]
with open(p, encoding="utf-8") as f:
    s = f.read()
needle = "[firmware, luciversion.branch].filter(Boolean).join(' / ')"
replacement = needle + " + ' (Build %s)'" % stamp
if needle in s:
    s = s.replace(needle, replacement, 1)
    with open(p, "w", encoding="utf-8") as f:
        f.write(s)
  
