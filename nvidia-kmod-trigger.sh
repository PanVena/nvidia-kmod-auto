#!/usr/bin/env bash
#
# nvidia-kmod-trigger.sh
#
# Automatically rebuilds the nvidia akmod driver when a new kernel is installed.
#
# Logic:
#   1. If every installed kernel already has nvidia.ko -> exit 0 (fast path).
#   2. Install missing kernel-devel packages.
#   3. Patch the kmodsrc tarball for kernel >= 7.4 (idempotent).
#   4. Run akmods --force.
#   5. Verify the module was built for the running kernel.
#
# Safe to run repeatedly; invoked by the dnf5 actions plugin (after any
# kernel install) and by a daily systemd timer as a safety net.
# Set FORCE_REBUILD=1 when an existing module must be replaced, for example
# during the first installation of this patched kmod setup.
set -u

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG="/var/log/nvidia-kmod-trigger.log"

log()  { echo "[nvidia-kmod-trigger] $*" | tee -a "$LOG" 2>/dev/null || echo "[nvidia-kmod-trigger] $*"; }
warn() { log "WARNING: $*"; }
die()  { log "ERROR: $*"; exit 1; }

# akmods may install compressed modules (for example nvidia.ko.xz), and
# modinfo may not see a freshly installed module until depmod has run.
has_nvidia_module() {
    local kernel="$1"
    depmod -a "$kernel" >/dev/null 2>&1 || true
    modinfo -k "$kernel" -F filename nvidia >/dev/null 2>&1 && return 0
    find "/lib/modules/$kernel" -type f \
        \( -name 'nvidia.ko' -o -name 'nvidia.ko.*' \) \
        -print -quit 2>/dev/null | grep -q .
}

# --- 1. fast path: does the RUNNING kernel need a build? ------------------
# akmods can only build for the running kernel, so that is the only one that
# must have the module now. Other kernels get theirs when you boot into them
# (the daily timer / next dnf trigger will pick them up).
KVER="$(uname -r)"
if has_nvidia_module "$KVER" && [ "${FORCE_REBUILD:-0}" != 1 ]; then
    shopt -s nullglob
    for K in /usr/src/kernels/*/; do
        KV="$(basename "$K")"
        [ "$KV" = "$KVER" ] && continue
        if ! has_nvidia_module "$KV"; then
            log "kernel $KV has no nvidia module yet (will be built when you boot into it)"
        fi
    done
    shopt -u nullglob
    log "running kernel $KVER already has the nvidia module, nothing to do"
    exit 0
fi
if [ "${FORCE_REBUILD:-0}" = 1 ]; then
    log "forced rebuild requested for running kernel $KVER; existing module will be replaced"
else
    log "running kernel $KVER is missing the nvidia module"
fi

# --- 2. make sure kernel-devel is available for every kernel -------------
for K in /usr/src/kernels/*/; do
    KVER="$(basename "$K")"
    if ! rpm -q "kernel-devel-$KVER" >/dev/null 2>&1; then
        log "installing kernel-devel-$KVER"
        dnf5 install -y "kernel-devel-$KVER" 2>>"$LOG" || warn "could not install kernel-devel-$KVER"
    fi
done

# --- 3. patch the kmodsrc tarball (idempotent) ----------------------------
python3 "$PROJ_DIR/patch_tarball.py" 2>>"$LOG" || die "failed to patch the kmodsrc tarball"

# --- 4. build with akmods --------------------------------------------------
log "running akmods --force"
akmods --force >>"$LOG" 2>&1 || die "akmods build failed (see $LOG)"

# --- 5. verify -------------------------------------------------------------
KVER="$(uname -r)"
depmod -a "$KVER" >/dev/null 2>&1 || true
if has_nvidia_module "$KVER"; then
    log "success: nvidia.ko is available for $KVER"
else
    die "nvidia.ko still missing for $KVER (see $LOG)"
fi
