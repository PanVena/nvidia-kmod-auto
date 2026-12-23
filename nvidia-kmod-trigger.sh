#!/usr/bin/env bash
# Reconcile installed 580xx modules. The early boot pass must not need a network.
set -uo pipefail

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG=/var/log/nvidia-kmod-trigger.log
MODULES=/lib/modules
SOURCES=/usr/share
running=$(uname -r)
mode=${1:---all}

log()  { printf '%(%F %T)T [nvidia-kmod] %s\n' -1 "$*" | tee -a "$LOG"; }
warn() { log "WARNING: $*"; }
die()  { log "ERROR: $*"; exit 1; }

[[ $mode == --boot || $mode == --all ]] || die "usage: $0 [--boot|--all]"
# Serialize the installer, DNF actions, boot and timer. akmods has its own lock.
exec 9>/run/nvidia-kmod-trigger.lock || exit 1
flock 9 || exit 1

akmod=$(rpm -q --qf '%{VERSION}-%{RELEASE}' akmod-nvidia-580xx) ||
    die "install akmod-nvidia-580xx and its matching kmodsrc first"
version=${akmod%-*}
[[ $version =~ ^580[.][0-9.]+$ ]] || die "unexpected akmod version: $akmod"
source_name="nvidia-580xx-kmod-$version"
archive="$SOURCES/$source_name/$source_name-x86_64.tar.xz"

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

# A successful akmods exit does not mean a module was installed. Read all
# metadata in one modinfo invocation per module (including compressed .ko).
verify_modules() {
    local kernel=$1 module info field value rest path name ver release key
    local modules=(nvidia nvidia_modeset nvidia_drm nvidia_uvm)
    if rpm -ql "kmod-nvidia-580xx-$kernel" 2>/dev/null | grep -E '/nvidia-peermem\.ko(\.|$)' >/dev/null; then
        modules+=(nvidia_peermem)
    fi
    for module in "${modules[@]}"; do
        problem="$module missing or unreadable"
        info=$(LC_ALL=C modinfo -k "$kernel" "$module" 2>>"$LOG") || return 1
        path= name= ver= release= key=
        while read -r field value rest; do
            case "$field" in
                filename:) path=$value ;;
                name:)     name=$value ;;
                version:)  ver=$value ;;
                vermagic:) release=$value ;;
                sig_key:)  key=${value//:/} ;;
            esac
        done <<< "$info"
        [[ -s $path && $name == "$module" ]] || return 1
        problem="$module vermagic '$release' or driver '$ver' does not match $kernel / $version"
        [[ $release == "$kernel" && $ver == "$version" ]] || return 1
        problem="$module signing key mismatch"
        [[ -z $cert || ${key^^} == "${serial^^}" ]] || return 1
    done
    problem=
}

headers_ready() {
    local kernel=$1 dir
    for dir in "$MODULES/$kernel/build" "/usr/src/kernels/$kernel"; do
        [[ -f $dir/Makefile && -s $dir/Module.symvers && -r $dir/include/config/kernel.release ]] &&
            [[ $(<"$dir/include/config/kernel.release") == "$kernel" ]] && return 0
    done
    return 1
}

ensure_headers() {
    local kernel=$1 action=install
    headers_ready "$kernel" && return 0
    if [[ $mode == --boot ]]; then
        warn "$kernel: headers missing, deferring package installation to the background check"
        return 1
    fi
    if rpm -q "kernel-devel-$kernel" >/dev/null 2>&1; then
        action=reinstall
    fi
    log "$kernel: dnf5 $action kernel-devel-$kernel"
    if ! dnf5 "$action" -y "kernel-devel-$kernel" >>"$LOG" 2>&1 || ! headers_ready "$kernel"; then
        warn "$kernel: matching kernel-devel unavailable or incomplete"
        return 1
    fi
}

prepare_source() {
    [[ $source_ready == 1 ]] && return 0
    [[ -f $archive ]] || die "missing $archive (xorg-x11-drv-nvidia-580xx-kmodsrc)"
    log "preparing NVIDIA $version sources"
    if ! python3 "$PROJ_DIR/patch_tarball.py" "$archive" >>"$LOG" 2>&1; then
        # A later driver may already support the kernel. Only fall back to
        # pristine sources verified against the installed package.
        if [[ $(rpm -qf --qf '%{NAME}' "$archive") == xorg-x11-drv-nvidia-580xx-kmodsrc ]] &&
           rpm -V --noscripts xorg-x11-drv-nvidia-580xx-kmodsrc >>"$LOG" 2>&1; then
            warn "patch unavailable, trying unmodified RPM sources (see $LOG)"
        else
            die "could not prepare or verify $archive (see $LOG)"
        fi
    fi
    source_ready=1
}

repair_kernel() {
    local kernel=$1 installed problem
    local args=(--force --kernels "$kernel" --akmod nvidia-580xx)
    installed=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "kmod-nvidia-580xx-$kernel" 2>/dev/null) || installed=
    if [[ $kernel == "$running" && ${FORCE_REBUILD:-0} == 1 ]]; then
        problem="forced rebuild"
    elif [[ -n $installed && $installed != "$akmod" ]]; then
        problem="kmod $installed differs from akmod $akmod"
    elif verify_modules "$kernel"; then
        return 0
    elif [[ -d $MODULES/$kernel/extra/nvidia-580xx ]] &&
         depmod -a "$kernel" >>"$LOG" 2>&1 && verify_modules "$kernel"; then
        log "$kernel: repaired module index"
        return 0
    fi

    log "$kernel: $problem"
    ensure_headers "$kernel" || return 1
    prepare_source
    # --rebuild uses dnf reinstall. A new kernel or a new driver version
    # needs dnf install instead, even if an older kmod RPM is present.
    if [[ $installed == "$akmod" ]]; then
        args+=(--rebuild)
    fi
    log "$kernel: building NVIDIA $akmod"
    if ! akmods "${args[@]}" >>"$LOG" 2>&1; then
        warn "$kernel: akmods failed (see /var/cache/akmods/nvidia-580xx/*$kernel.failed.log)"
        return 1
    fi
    if ! depmod -a "$kernel" >>"$LOG" 2>&1; then
        warn "$kernel: depmod failed"
        return 1
    fi
    if ! verify_modules "$kernel"; then
        warn "$kernel: verification failed after akmods: $problem"
        return 1
    fi
    if [[ $(rpm -q --qf '%{VERSION}-%{RELEASE}' "kmod-nvidia-580xx-$kernel") != "$akmod" ]]; then
        warn "$kernel: expected kmod RPM $akmod was not installed"
        return 1
    fi
    log "$kernel: verified NVIDIA $version"
    if [[ $kernel == "$running" && -d /sys/module/nouveau ]]; then
        log "nouveau is in use, reboot to activate NVIDIA"
    fi
}

source_ready=0
status=0
# Prepare on installation even if all installed kernels are already healthy.
if [[ ${PREPARE_SOURCE:-0} == 1 ]]; then
    prepare_source
fi
kernels=("$running")
if [[ $mode == --all ]]; then
    for tree in "$MODULES"/*; do
        kernel=${tree##*/}
        [[ $kernel != "$running" && -d $tree ]] || continue
        [[ -f $tree/vmlinuz || -f /boot/vmlinuz-$kernel ]] || continue
        kernels+=("$kernel")
    done
fi
for kernel in "${kernels[@]}"; do
    repair_kernel "$kernel" || status=1
done

if [[ -n $cert ]] && ! mokutil --test-key "$cert" >/dev/null; then
    if [[ ${REQUEST_MOK_ENROLLMENT:-0} == 1 && -t 0 ]]; then
        log "Set a one-time password for enrollment of $cert"
        mokutil --import "$cert" || die "MOK enrollment request failed"
        log "Reboot, select Enroll MOK > Continue > Yes, enter the one-time password, then reboot again."
    else
        die "MOK enrollment required. Run sudo mokutil --import '$cert' in a terminal, then reboot and select Enroll MOK."
    fi
fi
exit "$status"
