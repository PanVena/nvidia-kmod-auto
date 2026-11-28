#!/usr/bin/env bash
#
# nvidia-kmod-trigger.sh
#
# Automatically rebuilds the nvidia akmod driver when a new kernel is installed.
#
set -u

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG="/var/log/nvidia-kmod-trigger.log"

log()  { echo "[nvidia-kmod-trigger] $*" | tee -a "$LOG" 2>/dev/null || echo "[nvidia-kmod-trigger] $*"; }
warn() { log "WARNING: $*"; }
die()  { log "ERROR: $*"; exit 1; }

# akmods may install compressed modules (for example nvidia.ko.xz), and
# modinfo may not see a freshly installed module until depmod has run.
nvidia_module_path() {
    local kernel="$1" path
    depmod -a "$kernel" >>"$LOG" 2>&1 || return 1
    path=$(modinfo -k "$kernel" -F filename nvidia 2>>"$LOG") || return 1
    [[ -f $path ]] || return 1
    printf '%s\n' "$path"
}

# Serialize timer, DNF and installer runs before touching the source archive.
exec 9>/run/nvidia-kmod-trigger.lock || exit 1
flock 9 || exit 1

cert=
if [[ -d /sys/firmware/efi ]]; then
    state=$(LC_ALL=C mokutil --sb-state) || die "cannot read Secure Boot state with mokutil"
    case "$state" in
        *"SecureBoot enabled"*)
            cert=$(rpm --eval '%{__kmodtool_signmodules_pubkey}')
            priv=$(rpm --eval '%{__kmodtool_signmodules_privkey}')
            if [[ ! -e $cert && ! -e $priv && $cert == /etc/pki/akmods/certs/public_key.der && $priv == /etc/pki/akmods/private/private_key.priv ]]; then
                kmodgenca -a || die "could not generate the akmods signing key"
            fi
            [[ -r $cert && -r $priv ]] || die "akmods signing key pair is incomplete: $cert, $priv"
            serial=$(openssl x509 -inform DER -in "$cert" -noout -serial) || die "cannot read $cert"
            serial=${serial#serial=}
            [[ $serial =~ ^[[:xdigit:]]+$ ]] || die "invalid certificate serial in $cert"
            ;;
        *"SecureBoot disabled"*) ;;
        *) die "unknown Secure Boot state: $state" ;;
    esac
fi

signed_modules() {
    [[ -n $cert ]] || return 0
    local module key
    for module in nvidia nvidia_modeset nvidia_drm nvidia_uvm; do
        key=$(modinfo -k "$1" -F sig_key "$module") || return 1
        key=${key//:/}
        [[ ${key^^} == "${serial^^}" ]] || return 1
    done
}

running=$(uname -r)
targets=()
for tree in /lib/modules/*; do
    kernel=${tree##*/}
    [[ $kernel == "$running" || -f $tree/vmlinuz ]] || continue
    if [[ $kernel == "$running" && ${FORCE_REBUILD:-0} == 1 ]] || ! nvidia_module_path "$kernel" >/dev/null || ! signed_modules "$kernel"; then
        targets+=("$kernel")
    fi
done
if (( ${#targets[@]} )); then
    python3 "$PROJ_DIR/patch_tarball.py" >>"$LOG" 2>&1 || die "failed to patch the kmodsrc tarball (see $LOG)"
fi
status=0
for kernel in "${targets[@]}"; do
    if [[ ! -f /lib/modules/$kernel/build/Makefile ]]; then
        dnf5 install -y "kernel-devel-$kernel" >>"$LOG" 2>&1 || {
            warn "could not install kernel-devel-$kernel"
            status=1
            continue
        }
    fi
    args=(--force --kernels "$kernel" --akmod nvidia-580xx)
    # akmods --rebuild invokes DNF reinstall, which skips absent packages.
    if rpm -q "kmod-nvidia-580xx-$kernel" >/dev/null 2>&1; then
        args+=(--rebuild)
    fi
    log "building NVIDIA 580xx for $kernel"
    if ! akmods "${args[@]}" >>"$LOG" 2>&1; then
        warn "akmods failed for $kernel (see $LOG)"
    elif ! module_path=$(nvidia_module_path "$kernel"); then
        warn "akmods finished but could not verify the installed nvidia module for $kernel (see /var/cache/akmods/nvidia-580xx/*$kernel.log)"
    elif ! signed_modules "$kernel"; then
        warn "NVIDIA module signing key mismatch for $kernel"
    else
        log "verified NVIDIA module for $kernel: $module_path"
        continue
    fi
    status=1
done
(( status == 0 )) || exit "$status"
if [[ -n $cert ]] && ! mokutil --test-key "$cert" >/dev/null; then
    if [[ ${REQUEST_MOK_ENROLLMENT:-0} == 1 && -t 0 ]]; then
        log "Set a one-time password for enrollment of $cert"
        mokutil --import "$cert" || die "MOK enrollment request failed"
        log "Reboot, select Enroll MOK > Continue > Yes, enter the one-time password, then reboot again."
    else
        die "MOK enrollment required. Run sudo mokutil --import '$cert' in a terminal, then reboot and select Enroll MOK."
    fi
fi
