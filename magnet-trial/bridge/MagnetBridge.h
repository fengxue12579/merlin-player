// MagnetBridge C ABI（1.2.4 片B）
// Swift 侧 Sources/MagnetEngine.swift dlopen 本桥逐项对位，
// 改一处须同步另一处。实现 MagnetBridge.mm（libtorrent 2.0.x）。
#ifndef MAGNET_BRIDGE_H
#define MAGNET_BRIDGE_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// session 生命周期；download_root 为缓存根目录
void *mb_session_create(const char *download_root);
void mb_session_destroy(void *session);

// add magnet（uri 原样含 tracker），save_dir 为本种目录；
// 返回 torrent id >=0，失败 -1（mb_last_error 取因）
int mb_add_magnet(void *session, const char *uri, const char *save_dir);
// 等元数据：1 已到，0 超时未到，-1 错误
int mb_wait_metadata(void *session, int torrent_id, int timeout_ms);
int mb_file_count(void *session, int torrent_id);
// 文件信息：path 写 buf（截断保护），size/offset 字节；1 成功
int mb_file_info(void *session, int torrent_id, int file_index,
                 char *path_buf, int path_cap,
                 int64_t *size, int64_t *offset);
int64_t mb_piece_length(void *session, int torrent_id);
// 文件优先级 0 不下 / 1 低 / 4 默认 / 7 最高
void mb_set_file_priority(void *session, int torrent_id,
                          int file_index, int priority);
// 片 deadline 顺序调度：deadline_ms 相对毫秒，priority 0-7
void mb_set_piece_deadline(void *session, int torrent_id,
                           int piece, int deadline_ms, int priority);
void mb_clear_piece_deadlines(void *session, int torrent_id);
// 读文件区间：全区间片已下载才读盘返回 length，缺片返回 -1
int64_t mb_read_file_range(void *session, int torrent_id,
                           int file_index, int64_t offset,
                           int64_t length, void *out);
void mb_progress(void *session, int torrent_id, double *fraction,
                 int64_t *download_rate, int *peers,
                 int64_t *downloaded);
void mb_remove(void *session, int torrent_id, int delete_files);
const char *mb_last_error(void *session);

#ifdef __cplusplus
}
#endif
#endif
