#ifndef DT_MACOS_SCAN_H
#define DT_MACOS_SCAN_H

#include <stddef.h>
#include <stdint.h>

// Entry flag bits emitted by dt_mac_read_bulk_entries.
#define DT_ENT_IS_DIR      (1u << 0)
#define DT_ENT_DATALESS    (1u << 1)
#define DT_ENT_MOUNTPOINT  (1u << 2)
#define DT_ENT_HARDLINK    (1u << 3)
#define DT_ENT_ERROR       (1u << 4)
#define DT_ENT_INVALID     (1u << 5)

// Packed record emitted sequentially into out_buf by dt_mac_read_bulk_entries:
//   uint32_t dev
//   uint32_t flags      (DT_ENT_*)
//   uint64_t file_id
//   uint64_t logical
//   uint64_t alloc
//   uint32_t name_len   (bytes following immediately, no NUL)
//   uint32_t reserved   (0)
//   uint8_t  name[name_len]
// (Total header = 40 bytes.)

// Compact 40-byte metadata record emitted by dt_mac_read_bulk_entries_split:
//   uint32_t dev
//   uint32_t flags      (DT_ENT_*)
//   uint64_t file_id
//   uint64_t logical
//   uint64_t alloc
//   uint32_t name_end   (cumulative end offset in out_names)
//   uint32_t reserved   (0)
// (Total = 40 bytes; names written contiguously to out_names with no headers.)
#define DT_SPLIT_META_BYTES 40u

int32_t dt_mac_cpu_count(void);
int32_t dt_mac_set_qos_user_initiated(void);
int32_t dt_mac_set_qos_user_interactive(void);
int32_t dt_mac_open_dir(const char *path);
int32_t dt_mac_open_dir_bytes(const uint8_t *path, size_t len);
int32_t dt_mac_close_fd(int32_t fd);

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
);

// Reads one batch of entries from dirfd using getattrlistbulk(2).
// raw_buf holds the kernel attribute buffer; out_buf receives packed records.
// Sets *out_bytes_used to total bytes written into out_buf.
// Returns entry count (>0), 0 on EOF, or -1 on error (errno preserved).
int32_t dt_mac_read_bulk_entries(
    int32_t dirfd,
    uint8_t *raw_buf,
    size_t raw_cap,
    uint8_t *out_buf,
    size_t out_cap,
    uint64_t *out_bytes_used,
    uint32_t *out_entry_errors
);

int32_t dt_mac_is_dataless_path(const char *path);
int32_t dt_mac_path_exists(const char *path);
int32_t dt_mac_is_dir_path(const char *path);
int64_t dt_mac_file_mtime_sec(const char *path);
uint64_t dt_mac_volume_used_bytes(const char *path);
uint64_t dt_mac_volume_free_bytes(const char *path);
int32_t dt_mac_remove_recursive(const char *path);

// Trash via macOS Finder/NSFileManager? Handled via osascript/ui.desktop or shell mv/trash in cleanup layer.
int32_t dt_mac_trash_item(const char *path);

// Toggle macOS native window zoom (maximize / restore) on the key window.
int32_t dt_mac_zoom_key_window(void);

// Streaming raw binary snapshot helpers (atomic temp -> rename).
int32_t dt_mac_snap_open_write(const char *path);
int32_t dt_mac_snap_open_read(const char *path);
int32_t dt_mac_snap_write_u8(int32_t fd, const uint8_t *buf, size_t len);
int32_t dt_mac_snap_write_u32(int32_t fd, const uint32_t *buf, size_t count);
int32_t dt_mac_snap_write_u64(int32_t fd, const uint64_t *buf, size_t count);
int32_t dt_mac_snap_read_u8(int32_t fd, uint8_t *buf, size_t len);
int32_t dt_mac_snap_read_u32(int32_t fd, uint32_t *buf, size_t count);
int32_t dt_mac_snap_read_u64(int32_t fd, uint64_t *buf, size_t count);
int32_t dt_mac_snap_commit(int32_t fd, const char *tmp_path, const char *final_path);
int32_t dt_mac_snap_abort(int32_t fd, const char *tmp_path);

// Menu bar resident monitor & dark trend popover (macOS AppKit NSStatusItem + NSPopover).
// Actions returned by dt_mac_tray_poll_action:
//   0 = none, 1 = open main window, 2 = scan now, 3 = quit, 4 = open path, 5 = range changed
int32_t dt_mac_tray_install(void);
void dt_mac_tray_remove(void);
void dt_mac_tray_set_status(const char *short_title, int32_t warn_level);
void dt_mac_tray_set_lang(int32_t is_zh);
void dt_mac_tray_set_header(
    const char *header_text,
    const char *delta_text,
    const char *pace_text,
    const char *since_title,
    int32_t warn_level,
    int32_t range_idx
);
void dt_mac_tray_set_chart(
    const int64_t *ts_secs,
    size_t ts_count,
    const double *free_gbs,
    size_t gb_count,
    double total_gb,
    int32_t range_idx
);
void dt_mac_tray_clear_changes(void);
void dt_mac_tray_add_change(
    const char *name,
    const char *subtitle,
    const char *delta_text,
    const char *full_path,
    int32_t is_growth
);
void dt_mac_tray_refresh_ui(void);
int32_t dt_mac_tray_poll_action(uint8_t *out_path, size_t out_cap, uint64_t *out_path_len, int32_t *out_range);
int32_t dt_mac_tray_has_action(void);
void dt_mac_hide_main_window(void);
void dt_mac_show_main_window(void);
int32_t dt_mac_local_hhmm(int64_t unix_s, uint8_t *out, size_t cap);

// FSEvents live directory watcher + ~/.Trash app-drop Sentinel + safe NSFileManager move.
int32_t dt_mac_watch_start(const char *home_path);
void dt_mac_watch_stop(void);
int32_t dt_mac_watch_poll_dir(uint8_t *out_path, size_t out_cap);
int32_t dt_mac_watch_poll_trashed_app(uint8_t *out_path, size_t out_cap);
int32_t dt_mac_watch_has_dir(void);
int32_t dt_mac_watch_has_trash(void);
int32_t dt_mac_move_item_safe(const char *src_path, const char *dst_path);
void dt_mac_release_memory(void);

#endif
