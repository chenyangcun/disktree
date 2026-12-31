#include "macos_scan.h"

#ifdef __APPLE__
#include <malloc/malloc.h>

#include <errno.h>
#include <fcntl.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <removefile.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000u
#endif

static inline uint32_t read_u32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint64_t read_u64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline int64_t read_i64(const uint8_t *p) {
    int64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline void write_u32(uint8_t *p, uint32_t v) {
    memcpy(p, &v, sizeof(v));
}

static inline void write_u64(uint8_t *p, uint64_t v) {
    memcpy(p, &v, sizeof(v));
}

static inline int32_t is_valid_utf8_fast(const uint8_t *s, uint32_t len) {
    uint32_t i = 0;
    // Ultra-fast ASCII path (covers >99% of macOS filenames)
    while (i + 8 <= len) {
        uint64_t w;
        memcpy(&w, s + i, 8);
        if (w & 0x8080808080808080ULL) goto slow;
        i += 8;
    }
    while (i < len) {
        if (s[i] & 0x80u) goto slow;
        i++;
    }
    return 1;
slow:
    while (i < len) {
        uint8_t c = s[i];
        if (c < 0x80u) {
            i++;
        } else if ((c & 0xE0u) == 0xC0u) {
            if (i + 1 >= len) return 0;
            uint8_t c1 = s[i + 1];
            if ((c1 & 0xC0u) != 0x80u || c < 0xC2u) return 0;
            i += 2;
        } else if ((c & 0xF0u) == 0xE0u) {
            if (i + 2 >= len) return 0;
            uint8_t c1 = s[i + 1], c2 = s[i + 2];
            if ((c1 & 0xC0u) != 0x80u || (c2 & 0xC0u) != 0x80u) return 0;
            uint32_t cp = ((uint32_t)(c & 0x0Fu) << 12) | ((uint32_t)(c1 & 0x3Fu) << 6) | (uint32_t)(c2 & 0x3Fu);
            if (cp < 0x800u || (cp >= 0xD800u && cp <= 0xDFFFu)) return 0;
            i += 3;
        } else if ((c & 0xF8u) == 0xF0u) {
            if (i + 3 >= len) return 0;
            uint8_t c1 = s[i + 1], c2 = s[i + 2], c3 = s[i + 3];
            if ((c1 & 0xC0u) != 0x80u || (c2 & 0xC0u) != 0x80u || (c3 & 0xC0u) != 0x80u) return 0;
            uint32_t cp = ((uint32_t)(c & 0x07u) << 18) | ((uint32_t)(c1 & 0x3Fu) << 12) | ((uint32_t)(c2 & 0x3Fu) << 6) | (uint32_t)(c3 & 0x3Fu);
            if (cp < 0x10000u || cp > 0x10FFFFu) return 0;
            i += 4;
        } else {
            return 0;
        }
    }
    return 1;
}

int32_t dt_mac_cpu_count(void) {
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n < 1) return 4;
    if (n > 16) return 16;
    return (int32_t)n;
}

int32_t dt_mac_set_qos_user_initiated(void) {
    return (int32_t)pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
}

int32_t dt_mac_set_qos_user_interactive(void) {
    return (int32_t)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

int32_t dt_mac_open_dir(const char *path) {
    if (!path) return -1;
    return (int32_t)open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}

int32_t dt_mac_open_dir_bytes(const uint8_t *path, size_t len) {
    if (!path || len == 0) return -1;
    char stack_buf[4096];
    if (len < sizeof(stack_buf)) {
        memcpy(stack_buf, path, len);
        stack_buf[len] = '\0';
        return (int32_t)open(stack_buf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    }
    char *heap_buf = (char *)malloc(len + 1);
    if (!heap_buf) return -1;
    memcpy(heap_buf, path, len);
    heap_buf[len] = '\0';
    int32_t fd = (int32_t)open(heap_buf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    free(heap_buf);
    return fd;
}

int32_t dt_mac_close_fd(int32_t fd) {
    if (fd < 0) return 0;
    return (int32_t)close(fd);
}

int32_t dt_mac_read_bulk_entries_split(
    int32_t dirfd,
    uint8_t *raw_buf,
    size_t raw_cap,
    uint8_t *out_meta,
    size_t meta_cap,
    uint8_t *out_names,
    size_t names_cap,
    uint64_t *out_names_used,
    uint32_t *out_entry_errors,
    uint32_t *out_more
) {
    if (out_names_used) *out_names_used = 0;
    if (out_entry_errors) *out_entry_errors = 0;
    if (out_more) *out_more = 0;
    if (dirfd < 0 || !raw_buf || !out_meta || !out_names || raw_cap == 0 || meta_cap < DT_SPLIT_META_BYTES) {
        errno = EINVAL;
        return -1;
    }

    static const struct attrlist k_bulk_attrs = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .reserved = 0,
        .commonattr = ATTR_CMN_RETURNED_ATTRS
                    | ATTR_CMN_ERROR
                    | ATTR_CMN_NAME
                    | ATTR_CMN_DEVID
                    | ATTR_CMN_OBJTYPE
                    | ATTR_CMN_FLAGS
                    | ATTR_CMN_FILEID,
        .volattr = 0,
        .dirattr = ATTR_DIR_MOUNTSTATUS,
        .fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE,
        .forkattr = 0,
    };

    struct attrlist al = k_bulk_attrs;
    size_t moff = 0;
    size_t noff = 0;
    int32_t emitted = 0;
    uint32_t errs = 0;

    for (;;) {
        int n = getattrlistbulk(dirfd, &al, raw_buf, raw_cap, 0);
        if (n <= 0) {
            if (n < 0) {
                if (emitted == 0 && errs == 0) {
                    return -1;
                }
                errs++;
            }
            break;
        }

        size_t roff = 0;
        uint32_t buf_full = 0;
        for (int i = 0; i < n; i++) {
            if (roff + 4 > raw_cap) { errs++; break; }
            uint32_t rec_len = read_u32(raw_buf + roff);
            if (rec_len < 24 || roff + rec_len > raw_cap) { errs++; break; }
            const uint8_t *e = raw_buf + roff;
            roff += rec_len;

            size_t off = 4;
            uint32_t ret_common = read_u32(e + off);
            uint32_t ret_dir = read_u32(e + off + 8);
            uint32_t ret_file = read_u32(e + off + 12);
            off += 20;

            if (ret_common & ATTR_CMN_ERROR) {
                if (off + 4 > rec_len) { errs++; continue; }
                uint32_t err = read_u32(e + off);
                off += 4;
                if (err != 0) { errs++; continue; }
            }

            const uint8_t *name = NULL;
            uint32_t name_len = 0;
            if (ret_common & ATTR_CMN_NAME) {
                if (off + 8 > rec_len) { errs++; continue; }
                int32_t data_off = (int32_t)read_u32(e + off);
                uint32_t data_len = read_u32(e + off + 4);
                int64_t start = (int64_t)off + (int64_t)data_off;
                if (start >= 0 && (size_t)start + data_len <= rec_len) {
                    name = e + start;
                    name_len = data_len > 0 ? data_len - 1 : 0;
                    while (name_len > 0 && name[name_len - 1] == 0) name_len--;
                }
                off += 8;
            }

            uint32_t dev = 0;
            if (ret_common & ATTR_CMN_DEVID) {
                if (off + 4 <= rec_len) dev = read_u32(e + off);
                off += 4;
            }

            uint32_t is_dir = 0;
            if (ret_common & ATTR_CMN_OBJTYPE) {
                if (off + 4 <= rec_len) is_dir = (read_u32(e + off) == VDIR) ? 1u : 0u;
                off += 4;
            }

            uint32_t bsd_flags = 0;
            if (ret_common & ATTR_CMN_FLAGS) {
                if (off + 4 <= rec_len) bsd_flags = read_u32(e + off);
                off += 4;
            }

            uint64_t file_id = 0;
            if (ret_common & ATTR_CMN_FILEID) {
                if (off + 8 <= rec_len) file_id = read_u64(e + off);
                off += 8;
            }

            uint32_t mount_point = 0;
            if (ret_dir & ATTR_DIR_MOUNTSTATUS) {
                if (off + 4 <= rec_len) mount_point = (read_u32(e + off) & DIR_MNTSTATUS_MNTPOINT) ? 1u : 0u;
                off += 4;
            }

            uint32_t links = 1;
            if (ret_file & ATTR_FILE_LINKCOUNT) {
                if (off + 4 <= rec_len) links = read_u32(e + off);
                off += 4;
            }

            uint64_t logical = 0;
            if (ret_file & ATTR_FILE_TOTALSIZE) {
                if (off + 8 <= rec_len) {
                    int64_t v = read_i64(e + off);
                    logical = v > 0 ? (uint64_t)v : 0;
                }
                off += 8;
            }

            uint64_t alloc = 0;
            if (ret_file & ATTR_FILE_ALLOCSIZE) {
                if (off + 8 <= rec_len) {
                    int64_t v = read_i64(e + off);
                    alloc = v > 0 ? (uint64_t)v : 0;
                }
                off += 8;
            }

            if (!name || name_len == 0) {
                errs++;
                continue;
            }
            if (moff + DT_SPLIT_META_BYTES > meta_cap || noff + name_len > names_cap) {
                // Only possible on gigantic directories (> ~12k entries in one batch).
                buf_full = 1;
                errs++;
                continue;
            }

            uint32_t flags = 0;
            if (is_dir) flags |= DT_ENT_IS_DIR;
            if (bsd_flags & SF_DATALESS) flags |= DT_ENT_DATALESS;
            if (mount_point) flags |= DT_ENT_MOUNTPOINT;
            if (!is_dir && links > 1) flags |= DT_ENT_HARDLINK;
            if (!is_valid_utf8_fast(name, name_len)) flags |= DT_ENT_INVALID;

            memcpy(out_names + noff, name, name_len);
            noff += name_len;

            uint8_t *dst = out_meta + moff;
            write_u32(dst + 0, dev);
            write_u32(dst + 4, flags);
            write_u64(dst + 8, file_id);
            write_u64(dst + 16, logical);
            write_u64(dst + 24, alloc);
            write_u32(dst + 32, (uint32_t)noff);
            write_u32(dst + 36, 0u);
            moff += DT_SPLIT_META_BYTES;
            emitted++;
        }

        if (buf_full) {
            if (out_more) *out_more = 1u;
            break;
        }
    }

    if (out_names_used) *out_names_used = (uint64_t)noff;
    if (out_entry_errors) *out_entry_errors = errs;
    return emitted;
}

int32_t dt_mac_read_bulk_entries(
    int32_t dirfd,
    uint8_t *raw_buf,
    size_t raw_cap,
    uint8_t *out_buf,
    size_t out_cap,
    uint64_t *out_bytes_used,
    uint32_t *out_entry_errors
) {
    if (out_bytes_used) *out_bytes_used = 0;
    if (out_entry_errors) *out_entry_errors = 0;
    if (dirfd < 0 || !raw_buf || !out_buf || raw_cap == 0 || out_cap < 40) {
        errno = EINVAL;
        return -1;
    }

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS
                  | ATTR_CMN_ERROR
                  | ATTR_CMN_NAME
                  | ATTR_CMN_DEVID
                  | ATTR_CMN_OBJTYPE
                  | ATTR_CMN_FLAGS
                  | ATTR_CMN_FILEID;
    al.dirattr = ATTR_DIR_MOUNTSTATUS;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE;

    int n = getattrlistbulk(dirfd, &al, raw_buf, raw_cap, 0);
    if (n <= 0) {
        return (int32_t)n;
    }

    size_t roff = 0;
    size_t ooff = 0;
    int32_t emitted = 0;
    uint32_t errs = 0;

    for (int i = 0; i < n; i++) {
        if (roff + 4 > raw_cap) { errs++; break; }
        uint32_t rec_len = read_u32(raw_buf + roff);
        if (rec_len < 24 || roff + rec_len > raw_cap) { errs++; break; }
        const uint8_t *e = raw_buf + roff;
        roff += rec_len;

        size_t off = 4;
        uint32_t ret_common = read_u32(e + off);
        uint32_t ret_dir = read_u32(e + off + 8);
        uint32_t ret_file = read_u32(e + off + 12);
        off += 20;

        if (ret_common & ATTR_CMN_ERROR) {
            if (off + 4 > rec_len) { errs++; continue; }
            uint32_t err = read_u32(e + off);
            off += 4;
            if (err != 0) {
                errs++;
                continue;
            }
        }

        const uint8_t *name = NULL;
        uint32_t name_len = 0;
        if (ret_common & ATTR_CMN_NAME) {
            if (off + 8 > rec_len) { errs++; continue; }
            int32_t data_off = (int32_t)read_u32(e + off);
            uint32_t data_len = read_u32(e + off + 4);
            int64_t start = (int64_t)off + (int64_t)data_off;
            if (start >= 0 && (size_t)start + data_len <= rec_len) {
                name = e + start;
                name_len = data_len > 0 ? data_len - 1 : 0;
                // Trim trailing NUL if present
                while (name_len > 0 && name[name_len - 1] == 0) name_len--;
            }
            off += 8;
        }

        uint32_t dev = 0;
        if (ret_common & ATTR_CMN_DEVID) {
            if (off + 4 <= rec_len) dev = read_u32(e + off);
            off += 4;
        }

        uint32_t is_dir = 0;
        if (ret_common & ATTR_CMN_OBJTYPE) {
            if (off + 4 <= rec_len) is_dir = (read_u32(e + off) == VDIR) ? 1u : 0u;
            off += 4;
        }

        uint32_t bsd_flags = 0;
        if (ret_common & ATTR_CMN_FLAGS) {
            if (off + 4 <= rec_len) bsd_flags = read_u32(e + off);
            off += 4;
        }

        uint64_t file_id = 0;
        if (ret_common & ATTR_CMN_FILEID) {
            if (off + 8 <= rec_len) file_id = read_u64(e + off);
            off += 8;
        }

        uint32_t mount_point = 0;
        if (ret_dir & ATTR_DIR_MOUNTSTATUS) {
            if (off + 4 <= rec_len) mount_point = (read_u32(e + off) & DIR_MNTSTATUS_MNTPOINT) ? 1u : 0u;
            off += 4;
        }

        uint32_t links = 1;
        if (ret_file & ATTR_FILE_LINKCOUNT) {
            if (off + 4 <= rec_len) links = read_u32(e + off);
            off += 4;
        }

        uint64_t logical = 0;
        if (ret_file & ATTR_FILE_TOTALSIZE) {
            if (off + 8 <= rec_len) {
                int64_t v = read_i64(e + off);
                logical = v > 0 ? (uint64_t)v : 0;
            }
            off += 8;
        }

        uint64_t alloc = 0;
        if (ret_file & ATTR_FILE_ALLOCSIZE) {
            if (off + 8 <= rec_len) {
                int64_t v = read_i64(e + off);
                alloc = v > 0 ? (uint64_t)v : 0;
            }
            off += 8;
        }

        if (!name || name_len == 0) {
            errs++;
            continue;
        }

        // Preserve raw bytes (including non-UTF-8 filenames!) so disk totals stay accurate.
        if (ooff + 40 + name_len > out_cap) {
            errs++;
            continue;
        }

        uint32_t flags = 0;
        if (is_dir) flags |= DT_ENT_IS_DIR;
        if (bsd_flags & SF_DATALESS) flags |= DT_ENT_DATALESS;
        if (mount_point) flags |= DT_ENT_MOUNTPOINT;
        if (!is_dir && links > 1) flags |= DT_ENT_HARDLINK;

        uint8_t *dst = out_buf + ooff;
        write_u32(dst + 0, dev);
        write_u32(dst + 4, flags);
        write_u64(dst + 8, file_id);
        write_u64(dst + 16, logical);
        write_u64(dst + 24, alloc);
        write_u32(dst + 32, name_len);
        write_u32(dst + 36, 0);
        memcpy(dst + 40, name, name_len);
        ooff += 40 + name_len;
        emitted++;
    }

    if (out_bytes_used) *out_bytes_used = (uint64_t)ooff;
    if (out_entry_errors) *out_entry_errors = errs;
    return emitted;
}

int32_t dt_mac_is_dataless_path(const char *path) {
    if (!path) return 0;
    struct stat st;
    if (lstat(path, &st) != 0) return 0;
    return (st.st_flags & SF_DATALESS) ? 1 : 0;
}

int32_t dt_mac_path_exists(const char *path) {
    if (!path) return 0;
    struct stat st;
    return lstat(path, &st) == 0 ? 1 : 0;
}

int32_t dt_mac_is_dir_path(const char *path) {
    if (!path) return 0;
    struct stat st;
    if (lstat(path, &st) != 0) return 0;
    return S_ISDIR(st.st_mode) ? 1 : 0;
}

int64_t dt_mac_file_mtime_sec(const char *path) {
    if (!path) return -1;
    struct stat st;
    if (lstat(path, &st) != 0) return -1;
    return (int64_t)st.st_mtimespec.tv_sec;
}

uint64_t dt_mac_volume_used_bytes(const char *path) {
    if (!path) return 0;
    struct statfs fs;
    if (statfs(path, &fs) != 0) return 0;
    uint64_t total = (uint64_t)fs.f_blocks * (uint64_t)fs.f_bsize;
    uint64_t avail = (uint64_t)fs.f_bavail * (uint64_t)fs.f_bsize;
    return total > avail ? (total - avail) : 0;
}

uint64_t dt_mac_volume_free_bytes(const char *path) {
    if (!path) return 0;
    struct statfs fs;
    if (statfs(path, &fs) != 0) return 0;
    return (uint64_t)fs.f_bavail * (uint64_t)fs.f_bsize;
}

int32_t dt_mac_remove_recursive(const char *path) {
    if (!path) return -1;
    return (int32_t)removefile(path, NULL, REMOVEFILE_RECURSIVE);
}

int32_t dt_mac_trash_item(const char *path) {
    (void)path;
    // Implemented in Blood via osascript / Finder or UI desktop layer.
    errno = ENOSYS;
    return -1;
}

int32_t dt_mac_zoom_key_window(void) {
    Class nsapp_cls = objc_getClass("NSApplication");
    if (!nsapp_cls) return -1;
    id app = ((id (*)(Class, SEL))objc_msgSend)(nsapp_cls, sel_registerName("sharedApplication"));
    if (!app) return -1;
    id win = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow"));
    if (!win) {
        win = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("mainWindow"));
    }
    if (!win) return -1;
    ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("performZoom:"), (id)0);
    return 0;
}

static int32_t snap_write_all(int32_t fd, const void *ptr, size_t bytes) {
    if (fd < 0) return -1;
    const uint8_t *p = (const uint8_t *)ptr;
    size_t left = bytes;
    while (left > 0) {
        ssize_t n = write(fd, p, left > (1u << 26) ? (1u << 26) : left);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += (size_t)n;
        left -= (size_t)n;
    }
    return 0;
}

static int32_t snap_read_all(int32_t fd, void *ptr, size_t bytes) {
    if (fd < 0) return -1;
    uint8_t *p = (uint8_t *)ptr;
    size_t left = bytes;
    while (left > 0) {
        ssize_t n = read(fd, p, left > (1u << 26) ? (1u << 26) : left);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        p += (size_t)n;
        left -= (size_t)n;
    }
    return 0;
}

int32_t dt_mac_snap_open_write(const char *path) {
    if (!path) return -1;
    return (int32_t)open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
}

int32_t dt_mac_snap_open_read(const char *path) {
    if (!path) return -1;
    return (int32_t)open(path, O_RDONLY | O_CLOEXEC);
}

int32_t dt_mac_snap_write_u8(int32_t fd, const uint8_t *buf, size_t len) {
    return snap_write_all(fd, buf, len);
}

int32_t dt_mac_snap_write_u32(int32_t fd, const uint32_t *buf, size_t count) {
    return snap_write_all(fd, buf, count * sizeof(uint32_t));
}

int32_t dt_mac_snap_write_u64(int32_t fd, const uint64_t *buf, size_t count) {
    return snap_write_all(fd, buf, count * sizeof(uint64_t));
}

int32_t dt_mac_snap_read_u8(int32_t fd, uint8_t *buf, size_t len) {
    return snap_read_all(fd, buf, len);
}

int32_t dt_mac_snap_read_u32(int32_t fd, uint32_t *buf, size_t count) {
    return snap_read_all(fd, buf, count * sizeof(uint32_t));
}

int32_t dt_mac_snap_read_u64(int32_t fd, uint64_t *buf, size_t count) {
    return snap_read_all(fd, buf, count * sizeof(uint64_t));
}

int32_t dt_mac_snap_commit(int32_t fd, const char *tmp_path, const char *final_path) {
    if (fd >= 0 && close(fd) != 0) {
        if (tmp_path) unlink(tmp_path);
        return -1;
    }
    if (!tmp_path || !final_path) return -1;
    if (rename(tmp_path, final_path) != 0) {
        unlink(tmp_path);
        return -1;
    }
    return 0;
}

int32_t dt_mac_snap_abort(int32_t fd, const char *tmp_path) {
    if (fd >= 0) close(fd);
    if (tmp_path) unlink(tmp_path);
    return 0;
}

void dt_mac_release_memory(void) {
    malloc_zone_pressure_relief(NULL, 0);
}

#else

int32_t dt_mac_cpu_count(void) { return 4; }
int32_t dt_mac_set_qos_user_initiated(void) { return 0; }
int32_t dt_mac_set_qos_user_interactive(void) { return 0; }
int32_t dt_mac_open_dir(const char *path) { (void)path; return -1; }
int32_t dt_mac_open_dir_bytes(const uint8_t *path, size_t len) { (void)path; (void)len; return -1; }
int32_t dt_mac_close_fd(int32_t fd) { (void)fd; return 0; }
int32_t dt_mac_read_bulk_entries_split(
    int32_t dirfd, uint8_t *raw_buf, size_t raw_cap,
    uint8_t *out_meta, size_t meta_cap, uint8_t *out_names, size_t names_cap,
    uint64_t *out_names_used, uint32_t *out_entry_errors, uint32_t *out_more
) {
    (void)dirfd; (void)raw_buf; (void)raw_cap; (void)out_meta; (void)meta_cap;
    (void)out_names; (void)names_cap;
    if (out_names_used) *out_names_used = 0;
    if (out_entry_errors) *out_entry_errors = 0;
    if (out_more) *out_more = 0;
    return -1;
}
int32_t dt_mac_read_bulk_entries(
    int32_t dirfd, uint8_t *raw_buf, size_t raw_cap,
    uint8_t *out_buf, size_t out_cap, uint64_t *out_bytes_used, uint32_t *out_entry_errors
) {
    (void)dirfd; (void)raw_buf; (void)raw_cap; (void)out_buf; (void)out_cap;
    if (out_bytes_used) *out_bytes_used = 0;
    if (out_entry_errors) *out_entry_errors = 0;
    return -1;
}
int32_t dt_mac_is_dataless_path(const char *path) { (void)path; return 0; }
int32_t dt_mac_path_exists(const char *path) { (void)path; return 0; }
int32_t dt_mac_is_dir_path(const char *path) { (void)path; return 0; }
int64_t dt_mac_file_mtime_sec(const char *path) { (void)path; return -1; }
uint64_t dt_mac_volume_used_bytes(const char *path) { (void)path; return 0; }
uint64_t dt_mac_volume_free_bytes(const char *path) { (void)path; return 0; }
int32_t dt_mac_remove_recursive(const char *path) { (void)path; return -1; }
int32_t dt_mac_trash_item(const char *path) { (void)path; return -1; }
int32_t dt_mac_zoom_key_window(void) { return 0; }
int32_t dt_mac_snap_open_write(const char *path) { (void)path; return -1; }
int32_t dt_mac_snap_open_read(const char *path) { (void)path; return -1; }
int32_t dt_mac_snap_write_u8(int32_t fd, const uint8_t *buf, size_t len) { (void)fd; (void)buf; (void)len; return -1; }
int32_t dt_mac_snap_write_u32(int32_t fd, const uint32_t *buf, size_t count) { (void)fd; (void)buf; (void)count; return -1; }
int32_t dt_mac_snap_write_u64(int32_t fd, const uint64_t *buf, size_t count) { (void)fd; (void)buf; (void)count; return -1; }
int32_t dt_mac_snap_read_u8(int32_t fd, uint8_t *buf, size_t len) { (void)fd; (void)buf; (void)len; return -1; }
int32_t dt_mac_snap_read_u32(int32_t fd, uint32_t *buf, size_t count) { (void)fd; (void)buf; (void)count; return -1; }
int32_t dt_mac_snap_read_u64(int32_t fd, uint64_t *buf, size_t count) { (void)fd; (void)buf; (void)count; return -1; }
int32_t dt_mac_snap_commit(int32_t fd, const char *tmp_path, const char *final_path) { (void)fd; (void)tmp_path; (void)final_path; return -1; }
int32_t dt_mac_snap_abort(int32_t fd, const char *tmp_path) { (void)fd; (void)tmp_path; return 0; }
void dt_mac_release_memory(void) {}

#endif
