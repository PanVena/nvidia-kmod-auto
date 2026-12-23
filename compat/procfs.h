#if defined(NV_KMOD_PROC_SHOW)
/*
 * procfs sets up and releases the seq_file. Only the driver's per-open
 * state belongs to us. In particular, do not free or clear private_data
 * while procfs may still be copying a read to userspace.
 */
#undef NV_PROC_OPS_WRITE
#define NV_PROC_OPS_WRITE proc_write_buf
#define NV_KMOD_WRITE_ARG char *
#define NV_KMOD_WRITE_LIMIT(size) .proc_write_size = (size),
#define NV_KMOD_SHOW(fn) .proc_show = fn,
#define NV_KMOD_SINGLE_RELEASE(inode, file) ((void)0)

static inline int nv_kmod_single_open(struct file *file,
                                     int (*show)(struct seq_file *, void *),
                                     void *data)
{
    struct seq_file *seq = file->private_data;
    seq->private = data;
    return 0;
}

/* proc_write_buf receives a kernel buffer, already copied by procfs. */
static inline int nv_kmod_copy_input(void *dst, const char *src, size_t count)
{
    memcpy(dst, src, count);
    return 0;
}

#define NV_DEFINE_SINGLE_PROCFS_FILE_READ_ONLY(name, lock)              \
    static int nv_kmod_show_##name(struct seq_file *s, void *v)         \
    {                                                                   \
        int ret = nv_down_read_interruptible(&lock);                    \
        if (ret < 0)                                                    \
            return ret;                                                 \
        ret = nv_procfs_read_##name(s, v);                              \
        up_read(&lock);                                                 \
        return ret;                                                     \
    }                                                                   \
    static const nv_proc_ops_t nv_procfs_##name##_fops = {              \
        .proc_show = nv_kmod_show_##name,                               \
    };

#define NV_DEFINE_SINGLE_PROCFS_FILE_READ_ONLY_WITHOUT_LOCK(name)       \
    static const nv_proc_ops_t nv_procfs_##name##_fops = {              \
        .proc_show = nv_procfs_read_##name,                             \
    };

#else
#define NV_KMOD_WRITE_ARG const char __user *
#define NV_KMOD_WRITE_LIMIT(size)
#define NV_KMOD_SHOW(fn) .NV_PROC_OPS_READ = seq_read, .NV_PROC_OPS_LSEEK = seq_lseek,
#define NV_KMOD_SINGLE_RELEASE single_release
#define nv_kmod_single_open single_open
#define nv_kmod_copy_input copy_from_user
