#!/usr/bin/env bash
# Reproducible ZWRT (ImmortalWrt 25.12.1 + Linux 7.3.7) build script for Skyworth SK-D849N
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/build/zwrt}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"

ZWRT_REPO="${ZWRT_REPO:-https://github.com/fxfall/ZWRT.git}"
# ZWRT_REF selects which upstream baseline to build:
#   latest  -> the current HEAD of the default 'next' branch (default)
#   pinned  -> the locked, known-good commit below (opt-in, reproducible)
#   <other> -> any commit SHA / branch / tag you pass explicitly
# ZWRT_COMMIT is kept as the pinned value and as a manual override.
ZWRT_PINNED_COMMIT="d3e73022c7eadf5e5f6b7bc523175f0337638af0"
ZWRT_REF="${ZWRT_REF:-latest}"
JOBS="${JOBS:-$(nproc)}"

mkdir -p "$(dirname "$WORK_DIR")" "$OUT_DIR"

if [ ! -d "$WORK_DIR/.git" ]; then
    echo "==> Initializing ZWRT repo..."
    mkdir -p "$WORK_DIR"
    git -C "$WORK_DIR" init
    git -C "$WORK_DIR" remote add origin "$ZWRT_REPO"
fi

# Fetch all branches + tags (full history not needed; refs must be available).
echo "==> Fetching ZWRT refs from $ZWRT_REPO ..."
git -C "$WORK_DIR" fetch origin --tags '+refs/heads/*:refs/remotes/origin/*'

# Resolve the requested ref into a concrete commit.
case "$ZWRT_REF" in
  pinned|lock|locked)
    ZWRT_COMMIT="$ZWRT_PINNED_COMMIT"
    echo "==> Baseline: PINNED commit $ZWRT_COMMIT"
    ;;
  latest|next)
    ZWRT_COMMIT="$(git -C "$WORK_DIR" rev-parse refs/remotes/origin/next)"
    echo "==> Baseline: LATEST next HEAD $ZWRT_COMMIT"
    ;;
  master)
    ZWRT_COMMIT="$(git -C "$WORK_DIR" rev-parse refs/remotes/origin/master)"
    echo "==> Baseline: master HEAD $ZWRT_COMMIT"
    ;;
  *)
    # Explicit commit / branch / tag supplied by the caller.
    ZWRT_COMMIT="${ZWRT_COMMIT:-$ZWRT_REF}"
    echo "==> Baseline: CUSTOM ref $ZWRT_COMMIT"
    ;;
esac

echo "==> Checking out ZWRT commit $ZWRT_COMMIT ..."
git -C "$WORK_DIR" checkout -f "$ZWRT_COMMIT"
git -C "$WORK_DIR" clean -fd -e dl -e .ccache

# Issue #297 handling. DEFAULT: follow upstream (HW BA Reorder ON, relying on
# upstream e8e63f4f56 reliability hardening). The optional block below, enabled
# by ZWRT_KEEP_HW_REORDER=0, keeps WOE 0-CPU hardware offload armed
# (mt7915e zte_woe_en stays true), but skip the ZX279133 hardware BA
# Reorder engine which parks WOE RX frames without releasing them.
# WOE frames use the PPU D-16b path in arrival order; mac80211 does BA
# reordering in software. Set ZWRT_KEEP_HW_REORDER=0 to disable it.
# NOTE: default now FOLLOWS upstream (HW BA Reorder stays ON) relying on
# upstream e8e63f4f56 watchdog/telemetry. Set ZWRT_KEEP_HW_REORDER=0 to
# disable HW BA Reorder. The replacement keeps exactly 5 lines so the
# added-file hunk header (@@ -0,0 +1,N @@) in the 200 patch stays valid.
WOE_PATCH="$WORK_DIR/package/kernel/mt76/patches/200-zte-mt7915-woe-0cpu-offload.patch"
if [ "${ZWRT_KEEP_HW_REORDER:-1}" != "1" ] && [ -f "$WOE_PATCH" ]; then
    python3 - "$WOE_PATCH" <<'PYEOF_WOE'
import sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    src = f.read()
old = (
    "+\tif (!zte_woe_reorder_init(true,\n"
    "+\t\t\t\t  totalram_pages() <= MT7915_ZTE_WOE_LOWMEM_PAGES ?\n"
    "+\t\t\t\t  ZTE_WOE_REORDER_DEFAULT_BAIDS :\n"
    "+\t\t\t\t  ZTE_WOE_REORDER_MAX_BAIDS))\n"
    "+\t\tctx->reorder_ready = true;\n"
)
new = (
    "+\tif (!zte_woe_reorder_init(false, 0U)) /* #297: keep WOE, skip HW BA reorder */\n"
    "+\t\tctx->reorder_ready = false;\n"
    "+\t\t/* upstream dynamic BAID selection removed for #297 */\n"
    "+\t\t/* (kept 5 lines to preserve new-file hunk line count) */\n"
    "+\t\t(void)0;\n"
)
if old in src:
    with open(path, "w", encoding="utf-8") as f:
        f.write(src.replace(old, new, 1))
    print("==> WOE #297 fix: zte_woe_en stays true, HW BA reorder disabled")
elif new in src:
    print("==> WOE #297 fix: already applied")
else:
    print("ERROR: #297 WOE reorder_init hook not found (upstream changed 200 patch).", file=sys.stderr)
    print("       Refusing to build WOE-enabled kernel with broken HW BA reorder.", file=sys.stderr)
    print("       Re-check 200-zte-mt7915-woe-0cpu-offload.patch or check upstream 200 patch anchor.", file=sys.stderr)
    sys.exit(1)
PYEOF_WOE
fi

# Record the exact baseline used into out/ for traceability.
mkdir -p "$OUT_DIR"
echo "ZWRT_REF=$ZWRT_REF" > "$OUT_DIR/BASELINE.txt"
echo "ZWRT_COMMIT=$ZWRT_COMMIT" >> "$OUT_DIR/BASELINE.txt"
git -C "$WORK_DIR" log -1 --format='ZWRT_DATE=%cI%nZWRT_SUBJECT=%s' >> "$OUT_DIR/BASELINE.txt"

echo "==> Applying SK-D849N patches (tolerant: skip patches that no longer apply on next)..."
for p in "$ROOT_DIR"/zwrt/patches/*.patch; do
    [ -e "$p" ] || continue
    echo "    applying $(basename "$p")"
    if git -C "$WORK_DIR" apply "$p"; then
        echo "    OK: $(basename "$p")"
    else
        echo "    SKIPPED (not applicable on next): $(basename "$p")"
    fi
done

echo "==> Copying SK-D849N overlay files..."
cp -a "$ROOT_DIR"/zwrt/overlay/. "$WORK_DIR/"

# GitHub web-upload drops the executable bit. Restore +x for scripts that are
# executed directly by procd/hotplug (source-included files do not need this).
echo "==> Restoring executable bits on overlay scripts..."
SMP_BASE="$WORK_DIR/target/linux/zte/zx279133/base-files/etc"
for f in \
    "$SMP_BASE/hotplug.d/net/30-sk-d849n-rps" \
    "$SMP_BASE/init.d/sk-d849n-smp" \
    "$SMP_BASE/uci-defaults/99-sk-d849n-smp" \
    "$WORK_DIR/package/base-files/files/etc/init.d/boardjson-fix" \
    "$WORK_DIR/package/base-files/files/etc/uci-defaults/99-boardjson-fix"
do
    if [ -f "$f" ]; then
        chmod +x "$f" && echo "    +x: $(basename "$f")"
    fi
done

# Optional per-variant identity marker (used by the matrix workflow):
# writes /etc/zwrt-variant into the firmware so a running device can be
# traced back to the exact ZWRT commit.
if [ -n "${FW_VARIANT_ID:-}" ]; then
    VARIANT_FILE="$WORK_DIR/package/base-files/files/etc/zwrt-variant"
    mkdir -p "$(dirname "$VARIANT_FILE")"
    {
        echo "VARIANT=${FW_VARIANT_ID}"
        echo "COMMIT=${FW_VARIANT_SHA:-$ZWRT_COMMIT}"
        echo "SHORT=${FW_VARIANT_SHORT:-}"
        echo "COMMIT_DATE=${FW_VARIANT_DATE:-}"
        echo "TITLE=${FW_VARIANT_TITLE:-}"
        echo "BUILD_TIME=$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    } > "$VARIANT_FILE"
    echo "    variant marker: $VARIANT_FILE"
fi

# Embed build date/time (and variant id when present) into release metadata
# so LuCI's "Firmware Version" (boardinfo.release.description) shows when the
# firmware was built. When the workflow passes FW_VERSION=vYYYYMMDD-HHMM,
# reuse that exact timestamp so page text matches the firmware filename.
BUILD_STAMP="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M') CST"
if [[ "${FW_VERSION:-}" =~ ^v([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})$ ]]; then
    BUILD_STAMP="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]} CST"
fi
BUILD_LABEL="Build ${BUILD_STAMP}"
if [ -n "${FW_VARIANT_ID:-}" ]; then
    BUILD_LABEL="${BUILD_LABEL} / ${FW_VARIANT_ID}-${FW_VARIANT_SHORT:-}"
fi
RELEASE_T="$WORK_DIR/package/base-files/files/etc/openwrt_release"
if [ -f "$RELEASE_T" ]; then
    if grep -q '(Build ' "$RELEASE_T"; then
        echo "    release description already contains Build tag, skip"
    else
        sed -i "s|^\(DISTRIB_DESCRIPTION='.*\)'\$|\1 (${BUILD_LABEL})'|" "$RELEASE_T"
        echo "    release description: $RELEASE_T (${BUILD_LABEL})"
    fi
fi
OSREL_T="$WORK_DIR/package/base-files/files/usr/lib/os-release"
if [ -f "$OSREL_T" ]; then
    if grep -q '(Build ' "$OSREL_T"; then
        echo "    release metadata already contains Build tag, skip"
    else
        sed -i "s|^\(OPENWRT_RELEASE=.*\)\"\$|\1 (${BUILD_LABEL})\"|" "$OSREL_T"
        echo "    release metadata: $OSREL_T (${BUILD_LABEL})"
    fi
    if [ -n "${FW_VARIANT_ID:-}" ] && ! grep -q '^ZWRT_VARIANT=' "$OSREL_T"; then
        printf 'ZWRT_VARIANT="%s-%s"\n' "$FW_VARIANT_ID" "${FW_VARIANT_SHORT:-}" >> "$OSREL_T"
    fi
fi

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

# SK-D849N LuCI cosmetic fix (2026-12-13):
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

echo "==> Configuring skyworth_sk-d849n..."
cp "$ROOT_DIR/zwrt/defconfig" .config
rm -rf tmp
make defconfig

echo "==> Downloading sources..."
make download -j8

echo "==> Building ZWRT firmware with $JOBS jobs..."
make -j"$JOBS" || make -j1 V=s

BIN_DIR="$WORK_DIR/bin/targets/zte/zx279133"
echo "==> Firmware files in $BIN_DIR:"
ls -lh "$BIN_DIR"/* 2>/dev/null || true

# next v3.0 renamed the distro to "ZWRT 25.12-SNAPSHOT", so image names no
# longer start with "immortalwrt-". Match by suffix instead of hardcoded name.
find_img() {
    # $1 = glob pattern; fail clearly if nothing matched
    local f
    f=$(find "$BIN_DIR" -maxdepth 1 -type f -name "$1" | head -n1)
    if [ -z "$f" ]; then
        echo "ERROR: no file matching '$1' in $BIN_DIR" >&2
        echo "Available files:" >&2
        ls -1 "$BIN_DIR" >&2
        return 1
    fi
    echo "$f"
}

cp "$(find_img '*-initramfs.itb')" \
   "$OUT_DIR/sk-d849n-zwrt-initramfs.itb"
cp "$(find_img '*-squashfs-sysupgrade.bin')" \
   "$OUT_DIR/sk-d849n-zwrt-sysupgrade.bin"
cp "$(find_img '*.manifest')" \
   "$OUT_DIR/sk-d849n-zwrt.manifest"

(
    cd "$OUT_DIR"
    sha256sum \
        sk-d849n-zwrt-initramfs.itb \
        sk-d849n-zwrt-sysupgrade.bin \
        sk-d849n-zwrt.manifest > SHA256SUMS
)

echo "==> Build complete! Outputs in $OUT_DIR:"
ls -lh "$OUT_DIR"
