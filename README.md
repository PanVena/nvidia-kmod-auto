# nvidia-kmod-auto

**English** · [Українська](README.uk.md)

Automatically build and repair NVIDIA 580xx modules for installed Fedora x86_64 kernels. Requires DNF5, systemd, `akmod-nvidia-580xx` and the matching `xorg-x11-drv-nvidia-580xx-kmodsrc`. Each kernel needs its exact `kernel-devel` package available locally or from the configured repositories.

## Install or upgrade

Run from the project directory.

```bash
sudo ./install.sh
```

The installer updates the services and triggers, prepares the sources and immediately checks every installed kernel. It leaves healthy modules in place. The first build can take several minutes. If it fails, check the log before rebooting and keep a working kernel available in the boot menu.

After a successful build, reboot if `nouveau` or an older NVIDIA driver is active. The script does not unload the active driver or switch kernels. After reboot, verify the running driver.

```bash
uname -r
nvidia-smi
lsmod | grep -E 'nvidia|nouveau'
```

With Secure Boot enabled, the installer checks the akmods key and requests enrollment if necessary. Set a one-time password, reboot, select **Enroll MOK → Continue → Yes**, enter the password and reboot again.

## Automatic checks

| Event | Action |
|---|---|
| DNF5 installs or updates a kernel, kernel-devel, akmod or kmodsrc | Check all installed kernels in the background |
| Boot, including after an interrupted offline update | Before graphics start, `nvidia-kmod-boot.service` checks the running kernel and builds from local files if needed |
| Two minutes after boot and 30 minutes after each completed background check | Recheck all kernels, including failed builds and kernels installed outside DNF5 |

For each kernel the trigger checks `nvidia`, `nvidia_modeset`, `nvidia_drm`, `nvidia_uvm` and, when packaged, `nvidia_peermem`. It uses `modinfo` to verify the file, module name, driver version, kernel release in `vermagic` and the signing key when Secure Boot is enabled. Compressed modules are supported.

The trigger tries `depmod` first for a stale index. When a build is needed, it installs or reinstalls the exact `kernel-devel` if necessary, runs `akmods` for one kernel and verifies the result. A kernel-specific failure does not stop the rest of the scan. The trigger does not remove older kernels, change driver branches or configure repositories.

## Compatibility

`patch_tarball.py` adds checks to both source variants so the build selects interfaces from the target kernel headers. Compatibility changes cover DRM state creation, fbdev headers, MSR access, procfs callbacks and memory mapping checks in the open UVM module. NVIDIA 580.196.07 was build-tested with Fedora 45 vanilla kernels 7.4-rc7 and 7.5-rc0.

The archive under `/usr/share` is replaced only after verifying a temporary copy. An existing `.orig` backup is preserved. If the source layout changes, the trigger can try the stock sources when RPM verifies their integrity. Further kernel API changes may need another patch or an updated driver. A successful build alone cannot guarantee GPU operation after boot.

## Diagnostics

```bash
sudo systemctl start nvidia-kmod-trigger.service
systemctl list-timers nvidia-kmod-trigger.timer
journalctl -b -u nvidia-kmod-boot.service -u nvidia-kmod-trigger.service
sudo tail -100 /var/log/nvidia-kmod-trigger.log
```

Compiler failures are logged in `/var/cache/akmods/nvidia-580xx/*.failed.log`. An idle oneshot service normally shows `inactive (dead)`. To force a rebuild for the running kernel and check all others, run

```bash
sudo env FORCE_REBUILD=1 /usr/local/lib/nvidia-kmod-auto/nvidia-kmod-trigger.sh
```

## Tests without root

```bash
python3 -m unittest discover -s tests
bash tests/test_trigger.sh
```
