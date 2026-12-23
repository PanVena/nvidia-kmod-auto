        nv_kmod_proc_show)
            CODE="
            #include <linux/proc_fs.h>
            struct proc_ops ops = {
                .proc_show = 0, .proc_write_buf = 0, .proc_write_size = 0
            };"
            compile_check_conftest "$CODE" "NV_KMOD_PROC_SHOW" "" "types"
        ;;

        nv_kmod_msr)
            CODE="
            #include <asm/msr.h>
            u64 test_read(u32 reg) { return rdmsrq(reg); }
            void test_write(u32 reg, u64 val) { wrmsrq(reg, val); }"
            compile_check_conftest "$CODE" "NV_KMOD_MSR64" "" "types"
        ;;

        nv_kmod_drm_create)
            CODE="
            #include <drm/drm_crtc.h>
            #include <drm/drm_plane.h>
            struct drm_crtc_funcs crtc = { .atomic_create_state = 0 };
            struct drm_plane_funcs plane = { .atomic_create_state = 0 };"
            compile_check_conftest "$CODE" "NV_KMOD_DRM_CREATE" "" "types"
        ;;
