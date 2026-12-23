#!/usr/bin/env bash
# Install or upgrade the Fedora 580xx automatic build and repair services.
set -euo pipefail

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST=/usr/local/lib/nvidia-kmod-auto
UNITS=/etc/systemd/system
ACTIONS=/etc/dnf/libdnf5-plugins/actions.d

die() { echo "ERROR: $*" >&2; exit 1; }

[[ $(id -u) == 0 ]] || die "run as root"
[[ $(uname -m) == x86_64 ]] || die "this installer supports Fedora x86_64"
for cmd in dnf5 systemctl python3 rpm; do
    command -v "$cmd" >/dev/null || die "$cmd is required"
done

# Never change the driver branch or repository automatically.
version=$(rpm -q --qf '%{VERSION}' akmod-nvidia-580xx) ||
    die "install akmod-nvidia-580xx and its matching xorg-x11-drv-nvidia-580xx-kmodsrc first"
name=nvidia-580xx-kmod-$version
[[ -r /usr/src/akmods/nvidia-580xx-kmod.latest && -r /usr/share/$name/$name-x86_64.tar.xz ]] ||
    die "missing akmod or matching kmodsrc for 580xx $version"

missing=()
for pkg in akmods libdnf5-plugin-actions; do
    rpm -q "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
done
if [[ -d /sys/firmware/efi ]]; then
    for cmd in mokutil openssl; do
        command -v "$cmd" >/dev/null || missing+=("$cmd")
    done
fi
if ((${#missing[@]})); then
    dnf5 install -y "${missing[@]}"
fi

install -d "$DEST/compat" "$ACTIONS" "$UNITS"
install -m 0644 "$PROJ_DIR"/compat/{conftest.inc,msr.h,procfs.h} "$DEST/compat/"
install -m 0644 "$PROJ_DIR/patch_tarball.py" "$DEST/"
install -m 0755 "$PROJ_DIR/nvidia-kmod-trigger.sh" "$DEST/"

# DNF still holds the transaction lock in this callback. Never wait here.
cat > "$ACTIONS/nvidia-kmod.actions" <<'ACTIONS'
post_transaction:kernel-*.x86_64:in:enabled=host-only:/usr/bin/systemctl --no-block start nvidia-kmod-trigger.service
post_transaction:akmod-nvidia-580xx:in:enabled=host-only:/usr/bin/systemctl --no-block start nvidia-kmod-trigger.service
post_transaction:xorg-x11-drv-nvidia-580xx-kmodsrc:in:enabled=host-only:/usr/bin/systemctl --no-block start nvidia-kmod-trigger.service
ACTIONS

# Offline updates can reboot immediately after the RPM transaction.
# Prepare only the running kernel before Fedora tries its fallback driver.
cat > "$UNITS/nvidia-kmod-boot.service" <<'UNIT'
[Unit]
Description=Repair NVIDIA 580xx for the running kernel before graphics start
Wants=akmods-keygen.target
After=akmods-keygen.target
Before=akmods.service nvidia-fallback.service display-manager.service
ConditionPathExists=/usr/src/akmods/nvidia-580xx-kmod.latest

[Service]
Type=oneshot
ExecStart=/usr/local/lib/nvidia-kmod-auto/nvidia-kmod-trigger.sh --boot
TimeoutStartSec=15min

[Install]
WantedBy=multi-user.target
UNIT

cat > "$UNITS/nvidia-kmod-trigger.service" <<'UNIT'
[Unit]
Description=Verify and repair NVIDIA 580xx for all installed kernels
After=network.target nvidia-kmod-boot.service akmods.service
ConditionPathExists=/usr/src/akmods/nvidia-580xx-kmod.latest

[Service]
Type=oneshot
ExecStart=/usr/local/lib/nvidia-kmod-auto/nvidia-kmod-trigger.sh --all
TimeoutStartSec=1h
UNIT

cat > "$UNITS/nvidia-kmod-trigger.timer" <<'UNIT'
[Unit]
Description=Retry incomplete NVIDIA kernel builds and check installed modules

[Timer]
OnBootSec=2min
OnUnitInactiveSec=30min
AccuracySec=30s

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable nvidia-kmod-boot.service nvidia-kmod-trigger.timer
systemctl restart nvidia-kmod-trigger.timer

echo "Checking all installed kernels. The first build can take several minutes."
if ! PREPARE_SOURCE=1 REQUEST_MOK_ENROLLMENT=1 "$DEST/nvidia-kmod-trigger.sh" --all; then
    die "Automatic retries enabled. Check /var/log/nvidia-kmod-trigger.log and /var/cache/akmods/nvidia-580xx/*.failed.log"
fi
echo "NVIDIA modules verified. Reboot if the old driver or nouveau is active."
