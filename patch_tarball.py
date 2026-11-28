#!/usr/bin/env python3
"""
Patch the nvidia kmod source tarball so it builds against kernel >= 7.4.

Kernel 7.4 removed the .reset hook from drm_crtc_funcs / drm_plane_funcs
and replaced it with atomic_create_state(), which allocates a pristine
state and returns it (no side effects). This script rewrites
nv_drm_plane_atomic_reset and nv_drm_atomic_crtc_reset in the kmodsrc
tarball accordingly.

It also fixes the fbdev client migration: kernel 7.4 moved
include/drm/drm_fb_helper.h to include/drm/clients/drm_fbdev_helper.h
(and drm/drm_aperture.h to linux/aperture.h). The conftest.sh feature
checks include the old header unconditionally, so on 7.4 they fail to
compile and the driver wrongly concludes the legacy fbdev setup
functions exist, then dies on the missing header. The conftest snippets
and nvidia-drm-drv.c are patched to fall back to the new header via
__has_include, so the driver correctly selects the drm_client_setup()
path.

Idempotent: if the tarball is already patched, nothing is done.
A backup of the original tarball is kept as <tarball>.orig.
"""
import io
import os
import re
import shutil
import sys
import tarfile

TARBALL_GLOB_PREFIX = "/usr/share/nvidia-580xx-kmod-"

MARKER = "__drm_atomic_helper_crtc_state_init(&nv_state->base, crtc);"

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

# member-name suffix -> (idempotency marker, list of (old, new) patches)
FILE_PATCHES = {
    "nvidia-drm-crtc.c": (
        MARKER,
        [
            (OLD_PLANE, NEW_PLANE),
            (OLD_CRTC, NEW_CRTC),
            ("    .reset                  = nv_drm_plane_atomic_reset,",
             "    .atomic_create_state    = nv_drm_plane_atomic_create_state,"),
            ("    .reset                  = nv_drm_atomic_crtc_reset,",
             "    .atomic_create_state    = nv_drm_atomic_crtc_create_state,"),
        ],
    ),
    "conftest.sh": (
        "drm/clients/drm_fbdev_helper.h",
        [(CONFTEST_FB_HELPER_OLD, CONFTEST_FB_HELPER_NEW)],
    ),
    "nvidia-drm-drv.c": (
        "drm/clients/drm_fbdev_helper.h",
        [(DRV_FB_HELPER_OLD, DRV_FB_HELPER_NEW)],
    ),
}


def find_tarball():
    import glob
    cands = glob.glob(TARBALL_GLOB_PREFIX + "*/nvidia-580xx-kmod-*-x86_64.tar.xz")
    return cands[0] if cands else None


def patch_text(text, patches):
    n = 0
    for old, new in patches:
        if old in text:
            text = text.replace(old, new)
            n += 1
    return text, n


def patch_atomic_state_create_hooks(text):
    """Replace old and previously generated state hooks with the safe form."""
    if OLD_PLANE in text or OLD_CRTC in text:
        patches = FILE_PATCHES["nvidia-drm-crtc.c"][1]
        if not all(old in text for old, _ in patches):
            return text, 0
        return patch_text(text, patches)
    replacements = 0
    for pattern, replacement in (
        (r"static struct drm_plane_state \*\s*\n"
         r"nv_drm_plane_atomic_create_state\(struct drm_plane \*plane\)\n"
         r"\{.*?\n\}", NEW_PLANE),
        (r"static struct drm_crtc_state \*\s*\n"
         r"nv_drm_atomic_crtc_create_state\(struct drm_crtc \*crtc\)\n"
         r"\{.*?\n\}", NEW_CRTC),
    ):
        text, count = re.subn(pattern, replacement, text, count=1, flags=re.S)
        replacements += count
    return text, replacements


def main():
    tarball = find_tarball()
    if not tarball:
        print("ERROR: kmodsrc tarball not found under /usr/share")
        return 1

    # check whether patching is needed
    with tarfile.open(tarball, "r:xz") as tin:
        pending = []
        for m in tin:
            for suffix, (marker, patches) in FILE_PATCHES.items():
                if m.name.endswith(suffix):
                    data = tin.extractfile(m).read().decode("utf-8")
                    if marker in data:
                        print(f"already patched: {m.name}")
                    else:
                        pending.append(m.name)
                    break
        if not pending:
            print("tarball already patched, nothing to do")
            return 0

    backup = tarball + ".orig"
    if not os.path.exists(backup):
        shutil.copy2(tarball, backup)
        print(f"backup created: {backup}")

    tmp = tarball + ".tmp"
    with tarfile.open(tarball, "r:xz") as tin, tarfile.open(tmp, "w:xz", preset=1) as tout:
        for m in tin:
            f = tin.extractfile(m)
            data = f.read() if f is not None else b""
            for suffix, (marker, patches) in FILE_PATCHES.items():
                if m.name.endswith(suffix):
                    text = data.decode("utf-8")
                    if marker not in text:
                        if suffix == "nvidia-drm-crtc.c":
                            new_text, n = patch_atomic_state_create_hooks(text)
                        else:
                            new_text, n = patch_text(text, patches)
                        if n == 0:
                            print(f"WARNING: source layout changed, could not patch {m.name}")
                            return 2
                        data = new_text.encode("utf-8")
                        print(f"patched: {m.name} ({n} replacements)")
                    break
            m2 = tarfile.TarInfo(m.name)
            m2.size = len(data)
            m2.mode = m.mode
            m2.mtime = m.mtime
            m2.uid = m.uid
            m2.gid = m.gid
            m2.uname = m.uname
            m2.gname = m.gname
            m2.type = m.type
            m2.linkname = m.linkname
            tout.addfile(m2, io.BytesIO(data))

    # Verify the completed archive before replacing the installed source.
    with tarfile.open(tmp, "r:xz") as tin:
        for m in tin:
            for suffix, (marker, patches) in FILE_PATCHES.items():
                if m.name.endswith(suffix):
                    data = tin.extractfile(m).read().decode("utf-8")
                    assert marker in data, f"verification failed for {m.name}"
                    break
    os.replace(tmp, tarball)
    print("tarball patched and verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
