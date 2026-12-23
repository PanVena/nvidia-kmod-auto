/* nv.c and nv-pat.c both include nv-pat.h. Read the register only once. */
#if defined(NV_KMOD_MSR64)
#define NV_KMOD_RDMSR(reg, low, high) do {              \
    u64 value = rdmsrq(reg);                             \
    (low) = (u32)value;                                 \
    (high) = (u32)(value >> 32);                         \
} while (0)
#define NV_KMOD_WRMSR(reg, low, high) \
    wrmsrq((reg), (u32)(low) | ((u64)(u32)(high) << 32))
#else
#define NV_KMOD_RDMSR rdmsr
#define NV_KMOD_WRMSR wrmsr
#endif
