# nvidia-kmod-auto

**English** · [Українська](README.uk.md)

Automatically rebuild NVIDIA 580xx akmods after a new Fedora kernel is installed. It is intended for Fedora systems running vanilla kernels whose newer DRM API is not yet supported by the NVIDIA 580.196.07 kmod sources.

## What it does

- patches the NVIDIA 580xx kmod source tarball for the kernel 7.4 DRM API;
- builds the module with `akmods`;
- runs after kernel transactions through the DNF5 actions plugin;
- runs a daily systemd timer as a safety net;
- verifies compressed modules such as `nvidia.ko.xz` correctly.

The original source tarball is preserved as `.orig`. Patching is idempotent.

## Requirements

- Fedora with DNF5 and systemd;
- the matching `nvidia-580xx-kmodsrc` package from an enabled NVIDIA repository;
- an installed `akmods` package;
- kernel development files for the running kernel.

The installer installs the generic `akmods` and `libdnf5-plugin-actions` dependencies when needed. It does not guess or replace the NVIDIA repository or driver branch.

## Installation

```bash
sudo ./install.sh
```

The installer checks prerequisites, installs missing generic dependencies, installs the trigger and timer, patches the source tarball, and builds missing modules for installed kernels before reboot. The first build can take several minutes.

During the first run, the installer forces a rebuild for the running kernel, so an existing NVIDIA module for that kernel is replaced by the new patched build. It does not remove NVIDIA userspace packages or other driver branches.

Then reboot:

```bash
sudo reboot
```

Verify the result:

```bash
nvidia-smi
lsmod | grep -E 'nvidia|nouveau'
```

The `nvidia` modules should be loaded and `nouveau` should not be loaded.

With Secure Boot enabled, the installer checks the akmods signing key and requests MOK enrollment when needed. Set a one-time password in the terminal. At the next boot choose **Enroll MOK → Continue → Yes**, enter that password and reboot again.

## Manual commands and logs

```bash
sudo systemctl start nvidia-kmod-trigger.service
sudo systemctl status nvidia-kmod-trigger.service
```

- trigger log: `/var/log/nvidia-kmod-trigger.log`;
- failed akmods builds: `/var/cache/akmods/nvidia-580xx/*.failed.log`.

The service is `Type=oneshot`, so `inactive (dead)` after a successful run is normal.

## Files

| File | Purpose |
|---|---|
| `install.sh` | installs dependencies, the trigger, and the timer |
| `nvidia-kmod-trigger.sh` | patches and builds the module |
| `patch_tarball.py` | applies the kernel compatibility patch |
