#!/usr/bin/env python3
"""Add per-kernel compile probes to the 580xx sources used by akmods."""
import argparse
import io
import lzma
import os
from pathlib import Path
import shutil
import sys
import tarfile
import tempfile

COMPAT = Path(__file__).resolve().parent / "compat"

OLD_PLANE = """/**
 * nv_drm_plane_atomic_reset - plane state reset hook
 * @plane: DRM plane
 *
 * Allocate an empty DRM plane state.
 */
static void nv_drm_plane_atomic_reset(struct drm_plane *plane)
{
    struct nv_drm_plane_state *nv_plane_state =
        nv_drm_calloc(1, sizeof(*nv_plane_state));

    if (!nv_plane_state) {
        return;
    }

    drm_atomic_helper_plane_reset(plane);

    /*
     * The drm atomic helper function allocates a state object that is the wrong
     * size. Copy its contents into the one we allocated above and replace the
     * pointer.
     */
    if (plane->state) {
        nv_plane_state->base = *plane->state;
        kfree(plane->state);
        plane->state = &nv_plane_state->base;
    } else {
        kfree(nv_plane_state);
    }
}"""

NEW_PLANE = """/**
 * nv_drm_plane_atomic_create_state - plane state create hook
 * @plane: DRM plane
 *
 * Allocate an empty DRM plane state.
 */
static struct drm_plane_state *
nv_drm_plane_atomic_create_state(struct drm_plane *plane)
{
    struct nv_drm_plane_state *nv_plane_state =
        nv_drm_calloc(1, sizeof(*nv_plane_state));

    if (!nv_plane_state) {
        return ERR_PTR(-ENOMEM);
    }

    /*
     * The public create helper allocates a plain drm_plane_state, which is too
     * small for this subclass. Initialize the embedded base in place instead.
     */
    __drm_atomic_helper_plane_state_init(&nv_plane_state->base, plane);

    return &nv_plane_state->base;
}"""

OLD_CRTC = """/**
 * nv_drm_atomic_crtc_reset - crtc state reset hook
 * @crtc: DRM crtc
 *
 * Allocate an empty DRM crtc state.
 */
static void nv_drm_atomic_crtc_reset(struct drm_crtc *crtc)
{
    struct nv_drm_crtc_state *nv_state = nv_drm_crtc_state_alloc();

    if (!nv_state) {
        return;
    }

    drm_atomic_helper_crtc_reset(crtc);

    /*
     * The drm atomic helper function allocates a state object that is the wrong
     * size. Copy its contents into the one we allocated above and replace the
     * pointer.
     */
    if (crtc->state) {
        nv_state->base = *crtc->state;
        kfree(crtc->state);
        crtc->state = &nv_state->base;
    } else {
        kfree(nv_state);
    }
}"""

NEW_CRTC = """/**
 * nv_drm_atomic_crtc_create_state - crtc state create hook
 * @crtc: DRM crtc
 *
 * Allocate an empty DRM crtc state.
 */
static struct drm_crtc_state *
nv_drm_atomic_crtc_create_state(struct drm_crtc *crtc)
{
    struct nv_drm_crtc_state *nv_state = nv_drm_crtc_state_alloc();

    if (!nv_state) {
        return ERR_PTR(-ENOMEM);
    }

    /*
     * The public create helper allocates a plain drm_crtc_state, which is too
     * small for this subclass. Initialize the embedded base in place instead.
     */
    __drm_atomic_helper_crtc_state_init(&nv_state->base, crtc);

    return &nv_state->base;
}"""

CONFTEST_FB_HELPER_OLD = """            #include <drm/drm_fb_helper.h>"""
CONFTEST_FB_HELPER_NEW = """#if __has_include(<drm/drm_fb_helper.h>)
#include <drm/drm_fb_helper.h>
#else
#include <drm/clients/drm_fbdev_helper.h>
#endif"""

DRV_FB_HELPER_OLD = """#if defined(NV_DRM_FBDEV_AVAILABLE)
#include <drm/drm_fb_helper.h>
#endif"""
DRV_FB_HELPER_NEW = """#if defined(NV_DRM_FBDEV_AVAILABLE)
#if __has_include(<drm/drm_fb_helper.h>)
#include <drm/drm_fb_helper.h>
#else
#include <drm/clients/drm_fbdev_helper.h>
#endif
#endif"""


def replace(text, old, new, count=1):
    """Fail on unexpected input instead of publishing a partial port."""
    if text.count(old) != count:
        raise ValueError(f"expected {count} occurrence(s) of {old[:70]!r}")
    return text.replace(old, new)


def patch_drm(text):
    # Both the stock archive and the earlier unconditional 7.4 patch
    # are valid starting points. Keep the old hooks for older kernels.
    for old, new in (
        (OLD_PLANE, NEW_PLANE),
        (OLD_CRTC, NEW_CRTC),
        ("    .reset                  = nv_drm_plane_atomic_reset,",
         "    .atomic_create_state    = nv_drm_plane_atomic_create_state,"),
        ("    .reset                  = nv_drm_atomic_crtc_reset,",
         "    .atomic_create_state    = nv_drm_atomic_crtc_create_state,"),
    ):
        pair = f"#if defined(NV_KMOD_DRM_CREATE)\n{new}\n#else\n{old}\n#endif"
        if pair in text:
            continue
        # Older releases of this tool copied and freed a plain DRM state.
        # Upgrade just those two known functions, including their comments.
        if old not in text and new not in text and new.startswith("/**"):
            signature = new.partition("\n{")[0] + "\n{"
            start = text.index(signature)
            end = text.index("\n}", start) + 2
            previous = text[start:end]
            if "kfree(state);" in previous and "drm_atomic_helper_" in previous:
                text = replace(text, previous, new)
        text = replace(text, old if old in text else new, pair)
    return text


def patch_conftest(text):
    if text.count(CONFTEST_FB_HELPER_NEW) != 3:
        text = replace(text, CONFTEST_FB_HELPER_OLD, CONFTEST_FB_HELPER_NEW, 3)
    probes = (COMPAT / "conftest.inc").read_text() + "\n"
    anchor = "        proc_ops)\n"
    if probes not in text:
        text = replace(text, anchor, probes + anchor)
    return text


def patch_proc_header(text):
    compat = (COMPAT / "procfs.h").read_text()
    if compat in text:
        return text
    start = "#define NV_DEFINE_SINGLE_PROCFS_FILE_HELPER"
    end = "#endif  /* CONFIG_PROC_FS */"
    text = replace(text, start, compat + "\n" + start)
    return replace(text, end, "#endif /* NV_KMOD_PROC_SHOW */\n\n" + end)


def patch_proc_handlers(text, caps=False):
    # Associate each existing single_open with its show callback. The
    # new API needs that callback in the static proc_ops at registration.
    if caps:
        handlers = {"g_nv_cap_procfs_fops": "nv_cap_procfs_read"}
    else:
        handlers = {
            f"nv_procfs_{name}_fops": f"nv_procfs_{op}_{name}"
            for name, op in (
                ("registry", "read"), ("suspend_depth", "show"), ("suspend", "show"),
                ("exercise_error_forwarding", "show"), ("unbind_lock", "read"),
                ("numa_status", "read"), ("offline_pages", "read"),
            )
        }
    if "NV_KMOD_SHOW(" in text:
        if not all(f"NV_KMOD_SHOW({show})" in text for show in handlers.values()):
            raise ValueError("partial procfs conversion")
        return text

    if caps:
        text = replace(text, "    file->private_data = NULL;",
                       "#ifndef NV_KMOD_PROC_SHOW\n    file->private_data = NULL;\n#endif")
    else:
        release = "    .NV_PROC_OPS_RELEASE = single_release"
        text = replace(text, release, f"#ifndef NV_KMOD_PROC_SHOW\n{release}\n#endif", 2)
        write = "    .NV_PROC_OPS_WRITE   = nv_procfs_write_file,"
        text = replace(text, write, write + "\n    NV_KMOD_WRITE_LIMIT(NV_PROC_WRITE_BUFFER_SIZE - 1)", 4)

    for fops, show in handlers.items():
        anchor = f"nv_proc_ops_t {fops} = {{\n"
        if f"single_open(file, {show}," not in text:
            raise ValueError(f"missing single_open for {show}")
        entry = f"    NV_KMOD_SHOW({show})\n"
        if show == "nv_procfs_show_exercise_error_forwarding":
            # Write-only on old kernels. With proc_show we still need the
            # seq_file to store the driver's per-open state.
            entry = "#ifdef NV_KMOD_PROC_SHOW\n" + entry + "#endif\n"
        text = replace(text, anchor, anchor + entry)
    for field in ("    .NV_PROC_OPS_READ    = seq_read,\n",
                  "    .NV_PROC_OPS_LSEEK   = seq_lseek,\n"):
        text = replace(text, field, "", 1 if caps else 6)
    text = replace(text, "single_open(file,", "nv_kmod_single_open(file,", len(handlers))
    text = replace(text, "single_release(inode, file);", "NV_KMOD_SINGLE_RELEASE(inode, file);",
                   1 if caps else 10)
    text = replace(text, "const char __user *buf", "NV_KMOD_WRITE_ARG buf", 1 if caps else 3)
    text = replace(text, "    *pos = ", "    if (pos)\n        *pos = ")
    return replace(text, "copy_from_user(", "nv_kmod_copy_input(", 1 if caps else 3)


def insert_after(text, anchor, snippet):
    if snippet in text:
        return text
    return replace(text, anchor, anchor + "\n" + snippet)


def patch_msr(text, count):
    if text.count("NV_KMOD_RDMSR(") == count and (count != 1 or "NV_KMOD_WRMSR(" in text):
        return text
    text = replace(text, "rdmsr(", "NV_KMOD_RDMSR(", count)
    if count == 1:
        text = replace(text, "wrmsr(", "NV_KMOD_WRMSR(")
    return text


def patch_hmm(text):
    # Only kernel-open implements HMM. Follow the eligibility checks in
    # migrate_vma_setup(), keeping hugetlb mappings in system memory.
    if "uvm_hmm_must_use_sysmem(" not in text or "vma_is_mm_backed(vma)" in text:
        return text
    return replace(text, """           (vma->vm_flags & VM_SPECIAL) ||
           vma_is_dax(vma) ||
           is_vm_hugetlb_page(vma);""", """           vma_is_dax(vma) ||
#ifdef VM_SPECIAL
           (vma->vm_flags & (VM_SPECIAL | VM_HUGETLB));
#else
           !vma_is_mm_backed(vma) || vma_is_hugetlb(vma);
#endif""")


PATCHES = {
    "Kbuild": lambda s: insert_after(s, "NV_CONFTEST_TYPE_COMPILE_TESTS ?=",
        "NV_CONFTEST_TYPE_COMPILE_TESTS += nv_kmod_proc_show nv_kmod_msr nv_kmod_drm_create"),
    "conftest.sh": patch_conftest,
    "nvidia-drm/nvidia-drm-crtc.c": patch_drm,
    "nvidia-drm/nvidia-drm-drv.c": lambda s: s if DRV_FB_HELPER_NEW in s else
        replace(s, DRV_FB_HELPER_OLD, DRV_FB_HELPER_NEW),
    "nvidia/nv-pat.h": lambda s: insert_after(s, '#include "nv-linux.h"', (COMPAT / "msr.h").read_text()),
    "nvidia/nv-pat.c": lambda s: patch_msr(s, 1),
    "nvidia/nv.c": lambda s: patch_msr(s, 2),
    "common/inc/nv-procfs-utils.h": patch_proc_header,
    "nvidia/nv-procfs.c": patch_proc_handlers,
    "nvidia/nv-caps.c": lambda s: patch_proc_handlers(s, caps=True),
    "nvidia-uvm/uvm_hmm.c": patch_hmm,
}


def read_sources(path):
    """Read only known regular members. Never extract paths from a root-owned archive."""
    sources = {}
    with tarfile.open(path, "r:xz") as tar:
        for member in tar:
            tree, _, name = member.name.removeprefix("./").partition("/")
            if tree not in ("kernel", "kernel-open") or name not in PATCHES:
                continue
            if not member.isfile() or (tree, name) in sources:
                raise ValueError(f"invalid or duplicate member: {member.name}")
            sources[tree, name] = tar.extractfile(member).read()
    if not sources:
        raise ValueError("no NVIDIA kernel sources in archive")
    for tree in {tree for tree, _ in sources}:
        for name in PATCHES:
            if (tree, name) not in sources:
                raise ValueError(f"missing member: {tree}/{name}")
    return sources


def patch_archive(path):
    before = path.stat()
    original = read_sources(path)
    patched = {}
    for (tree, name), data in original.items():
        try:
            patched[tree, name] = PATCHES[name](data.decode()).encode()
        except ValueError as exc:
            raise ValueError(f"{tree}/{name}: {exc}") from exc
    if original == patched:
        print(f"Compatibility probes already installed in {path}")
        return

    # Keep the original in place until the entire new archive is readable.
    with tempfile.TemporaryDirectory(dir=path.parent, prefix=".nvidia-kmod-") as work:
        tmp = Path(work) / path.name
        with tarfile.open(path, "r:xz") as src, tarfile.open(tmp, "w:xz", preset=1) as dst:
            for member in src:
                tree, _, name = member.name.removeprefix("./").partition("/")
                if (tree, name) in patched:
                    data = patched[tree, name]
                    member.size = len(data)
                    member.pax_headers.pop("size", None)
                    dst.addfile(member, io.BytesIO(data))
                else:
                    dst.addfile(member, src.extractfile(member) if member.isfile() else None)
        if read_sources(tmp) != patched:
            raise ValueError("source archive verification failed")
        shutil.copymode(path, tmp)
        current = path.stat()
        if not os.path.samestat(before, current) or current.st_mtime_ns != before.st_mtime_ns:
            raise OSError("package changed during patching, retry after the transaction")
        backup = path.with_name(path.name + ".orig")
        if not backup.exists():
            os.link(path, backup)
        os.replace(tmp, path)
        print(f"Installed compatibility probes in {path} (backup: {backup})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, nargs="?")
    path = parser.parse_args().archive
    if not path:
        candidates = list(Path("/usr/share").glob("nvidia-580xx-kmod-*/nvidia-580xx-kmod-*-x86_64.tar.xz"))
        if len(candidates) != 1:
            parser.error("specify the exact 580xx kmodsrc archive")
        path = candidates[0]
    try:
        patch_archive(path)
    except (OSError, ValueError, tarfile.TarError, lzma.LZMAError, EOFError) as exc:
        print(f"{path}: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
