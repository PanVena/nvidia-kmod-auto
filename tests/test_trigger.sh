#!/usr/bin/env bash
# Run the real trigger against a private module tree and fake package commands.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
export root
trap 'rm -rf "$root"' EXIT
trap 'echo "Failed at line $LINENO"; cat "$root/calls" "$root/log" >&2' ERR

sed -e "s|^MODULES=.*|MODULES=$root/modules|" -e "s|^SOURCES=.*|SOURCES=$root/share|" \
    -e "s|^LOG=.*|LOG=$root/log|" -e "s|/run/nvidia-kmod-trigger.lock|$root/lock|" \
    -e "s|/sys/firmware/efi|$root/efi|" -e "s|/usr/src/kernels|$root/headers|" \
    -e "s|/boot/vmlinuz-|$root/boot/vmlinuz-|" nvidia-kmod-trigger.sh > "$root/trigger"
cd "$root"
mkdir -p efi modules/{7.4,7.5,stale} share/nvidia-580xx-kmod-580.196.07
touch modules/{7.4,7.5}/vmlinuz cert priv share/nvidia-580xx-kmod-580.196.07/nvidia-580xx-kmod-580.196.07-x86_64.tar.xz
echo 'print("prepared")' > patch_tarball.py

uname() { echo 7.5; }
mokutil() { echo "SecureBoot enabled"; }
openssl() { echo serial=AABB; }
rpm() {
    local pkg=${!#}
    case "$pkg" in
        *pubkey*) echo "$root/cert" ;;
        *privkey*) echo "$root/priv" ;;
        akmod-nvidia-580xx) echo 580.196.07-1.fc45 ;;
        kmod-nvidia-580xx-*)
            local dir="$root/modules/${pkg#kmod-nvidia-580xx-}"
            [[ -f $dir/rpm ]] || return 1
            if [[ $1 == -ql ]]; then echo /extra/nvidia-580xx/nvidia-peermem.ko.xz; else cat "$dir/rpm"; fi ;;
        kernel-devel-*) [[ -e $root/modules/${pkg#kernel-devel-}/build ]] ;;
        *) return 1 ;;
    esac
}
headers() {
    local dir="$root/modules/$1/build"
    mkdir -p "$dir/include/config"
    echo "$1" > "$dir/include/config/kernel.release"
    touch "$dir/Makefile"
    echo sym > "$dir/Module.symvers"
}
dnf5() {
    echo "dnf5 $*" >> "$root/calls"
    [[ ! -e $root/offline ]] || return 1
    headers "${3#kernel-devel-}"
}
depmod() {
    echo "depmod $*" >> "$root/calls"
    rm -f "$root/modules/$2/stale-index"
}
modinfo() {
    local dir="$root/modules/$2" module=$3
    [[ -s $dir/$module.ko.xz && ! -e $dir/stale-index ]] || return 1
    echo "filename: $dir/$module.ko.xz"
    echo "name: $module"
    cat "$dir/$module.ko.xz"
}
populate() {
    local dir="$root/modules/$1" module
    mkdir -p "$dir/extra/nvidia-580xx"
    echo 580.196.07-1.fc45 > "$dir/rpm"
    for module in nvidia nvidia_modeset nvidia_drm nvidia_uvm nvidia_peermem; do
        printf 'version: 580.196.07\nvermagic: %s SMP\nsig_key: AA:BB\n' "$1" > "$dir/$module.ko.xz"
    done
}
akmods() {
    echo "akmods $*" >> "$root/calls"
    [[ ! -e $root/modules/$3/fail ]] || return 1
    [[ ! -e $root/modules/$3/noop ]] || return 0
    populate "$3"
}
export -f uname mokutil openssl rpm headers dnf5 depmod modinfo populate akmods
run_trigger() {
    : > calls
    bash trigger "$@" > output
}
expect_failure() {
    if run_trigger "$@"; then echo "Unexpected success"; return 1; fi
    grep -q WARNING output
}

# A cold boot does not run DNF or touch a different installed kernel.
expect_failure --boot
[[ ! -s calls ]]
headers 7.4
touch offline
expect_failure
grep -qx 'dnf5 install -y kernel-devel-7.5' calls
grep -qx 'akmods --force --kernels 7.4 --akmod nvidia-580xx' calls
[[ $(wc -l < calls) == 3 ]]
rm offline
run_trigger
grep -qx 'akmods --force --kernels 7.5 --akmod nvidia-580xx' calls
[[ $(wc -l < calls) == 3 ]]
run_trigger
[[ ! -s calls ]]

# A stale index should not cost a build.
touch modules/7.4/stale-index
run_trigger
[[ $(cat calls) == 'depmod -a 7.4' ]]

# Reinstall the same RPM for partial, stale or incorrectly signed sets.
for damage in missing version vermagic sig_key; do
    case $damage in
        missing) rm modules/7.5/nvidia_drm.ko.xz ;;
        *) sed -i "s/^$damage:.*/$damage: wrong/" modules/7.5/nvidia_uvm.ko.xz ;;
    esac
    run_trigger
    grep -qx 'akmods --force --kernels 7.5 --akmod nvidia-580xx --rebuild' calls
done
echo 580.196.07-0.fc45 > modules/7.4/rpm
run_trigger
grep -qx 'akmods --force --kernels 7.4 --akmod nvidia-580xx' calls

# A failure, including a false success, must survive until the next scan.
rm modules/{7.4,7.5}/nvidia_peermem.ko.xz
touch modules/7.5/fail modules/7.4/noop
expect_failure
grep -q '7.5: akmods failed' output
grep -q '7.4: verification failed' output
rm modules/7.5/fail modules/7.4/noop
run_trigger --boot
[[ -f modules/7.5/nvidia_peermem.ko.xz && ! -f modules/7.4/nvidia_peermem.ko.xz ]]
echo wrong > modules/7.4/build/include/config/kernel.release
run_trigger
grep -qx 'dnf5 reinstall -y kernel-devel-7.4' calls
run_trigger
[[ ! -s calls ]]
echo 'Trigger checks passed'
