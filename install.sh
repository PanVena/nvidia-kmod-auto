#!/usr/bin/env bash
#
# install.sh — installs the automatic nvidia-kmod trigger.
#
#   * copies the trigger scripts to /usr/local/lib/nvidia-kmod-auto/
#   * registers a dnf5 actions plugin: after any transaction that installs
#     or upgrades a kernel-*.x86_64 package, the trigger runs automatically
#   * installs a daily systemd timer as a safety net (catches kernels
#     installed via rpm -i, or failed previous builds)
#
# Run as root.
set -eu

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="/usr/local/lib/nvidia-kmod-auto"

[ "$(id -u)" -eq 0 ] || { echo "run as root"; exit 1; }

die() { echo "ERROR: $*" >&2; exit 1; }

command -v dnf5 >/dev/null 2>&1 || die "dnf5 is required (this installer supports Fedora/dnf5)."
command -v systemctl >/dev/null 2>&1 || die "systemd is required."
command -v python3 >/dev/null 2>&1 || die "python3 is required."

# Install only the generic build/runtime dependencies. The NVIDIA kmodsrc
# package is intentionally not guessed: its exact package name depends on the
# enabled NVIDIA repository and driver branch.
missing_pkgs=()
rpm -q akmods >/dev/null 2>&1 || missing_pkgs+=(akmods)
rpm -q libdnf5-plugin-actions >/dev/null 2>&1 || missing_pkgs+=(libdnf5-plugin-actions)
if [[ -d /sys/firmware/efi ]] && ! command -v mokutil >/dev/null; then
    missing_pkgs+=(mokutil)
fi
if ((${#missing_pkgs[@]})); then
    echo "Installing required packages: ${missing_pkgs[*]}"
    dnf5 install -y "${missing_pkgs[@]}" || die "could not install required packages"
fi

running_kernel="$(uname -r)"
if ! rpm -q "kernel-devel-${running_kernel}" >/dev/null 2>&1; then
    echo "Installing kernel development files for ${running_kernel}"
    dnf5 install -y "kernel-devel-${running_kernel}" || die "could not install kernel-devel-${running_kernel}"
fi

shopt -s nullglob
kmodsrc=(/usr/share/nvidia-580xx-kmod-*/nvidia-580xx-kmod-*-x86_64.tar.xz)
shopt -u nullglob
((${#kmodsrc[@]})) || die "NVIDIA 580xx kmodsrc tarball not found. Install the matching nvidia-580xx-kmodsrc package first."

if ! compgen -G "/usr/src/kernels/*" >/dev/null; then
    die "no kernel-devel tree found under /usr/src/kernels"
fi

mkdir -p "$DEST"
install -m 0755 "$PROJ_DIR/nvidia-kmod-trigger.sh" "$DEST/nvidia-kmod-trigger.sh"
install -m 0644 "$PROJ_DIR/patch_tarball.py" "$DEST/patch_tarball.py"

# --- dnf5 actions plugin ---------------------------------------------------
mkdir -p /etc/dnf/libdnf5-plugins/actions.d
cat > /etc/dnf/libdnf5-plugins/actions.d/nvidia-kmod.actions <<'EOF'
post_transaction:kernel-*.x86_64:in::/usr/bin/systemctl --no-block start nvidia-kmod-trigger.service
EOF
echo "dnf5 actions plugin installed: /etc/dnf/libdnf5-plugins/actions.d/nvidia-kmod.actions"

# --- systemd safety net ------------------------------------------------------
cat > /etc/systemd/system/nvidia-kmod-trigger.service <<'EOF'
[Unit]
Description=Rebuild nvidia akmod driver for new kernels
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/nvidia-kmod-auto/nvidia-kmod-trigger.sh
EOF

cat > /etc/systemd/system/nvidia-kmod-trigger.timer <<'EOF'
[Unit]
Description=Daily check for new kernels needing the nvidia driver

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now nvidia-kmod-trigger.timer
echo "systemd timer installed: nvidia-kmod-trigger.timer"

echo
echo "Installation complete."
echo "  - dnf: any 'dnf install kernel-...' now triggers a driver rebuild automatically"
echo "  - manual run: systemctl start nvidia-kmod-trigger.service"
echo "  - safety net: the timer runs the check daily"

# --- first build -------------------------------------------------------------
echo
echo "Running the trigger for the first build (this can take 5-10 minutes)..."
# The installer must replace an already-installed module with the patched
# build. Normal timer/DNF-triggered runs remain incremental.
REQUEST_MOK_ENROLLMENT=1 FORCE_REBUILD=1 "$DEST/nvidia-kmod-trigger.sh" || {
  echo "WARNING: first build did not finish successfully."
  echo "Check: /var/cache/akmods/nvidia-580xx/*.failed.log"
  echo "Re-run later: systemctl start nvidia-kmod-trigger.service"
  exit 1
}
