// MagnetBridge 实现（1.2.4 片B）：libtorrent 2.0.11 C++ API
// 参照 XITRIX/iTorrent（MIT，libtorrent 2.0.11）形态：
// session + ut_metadata/ut_pex/smart_ban 扩展、DHT 开、
// 顺序播放靠 set_piece_deadline 不开 sequential_download。
// 未在 CI 实编（沙箱无 macOS 工具链），首次 CI 编译为准。
#include "MagnetBridge.h"

#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/extensions/ut_metadata.hpp>
#include <libtorrent/extensions/ut_pex.hpp>
#include <libtorrent/extensions/smart_ban.hpp>
#include <libtorrent/error_code.hpp>

#include <cstdio>
#include <cstring>
#include <map>
#include <memory>
#include <algorithm>
#include <mutex>
#include <string>
#include <thread>
#include <chrono>

namespace lt = libtorrent;

namespace {
struct Entry {
    lt::torrent_handle handle;
    std::string save_dir;
};
struct Bridge {
    std::unique_ptr<lt::session> session;
    std::map<int, Entry> torrents;
    int next_id = 1;
    std::string last_error;
    std::mutex mutex;
};
Bridge *as_bridge(void *p) { return static_cast<Bridge *>(p); }
Entry *entry_of(Bridge *b, int id) {
    auto it = b->torrents.find(id);
    return it == b->torrents.end() ? nullptr : &it->second;
}
lt::download_priority_t prio(int p) {
    if (p < 0) p = 0;
    if (p > 7) p = 7;
    return lt::download_priority_t(static_cast<std::uint8_t>(p));
}
} // namespace

extern "C" {

void *mb_session_create(const char *download_root) {
    (void)download_root;
    auto bridge = std::make_unique<Bridge>();
    lt::settings_pack pack;
    pack.set_bool(lt::settings_pack::enable_dht, true);
    pack.set_bool(lt::settings_pack::enable_lsd, true);
    pack.set_bool(lt::settings_pack::enable_upnp, false);
    pack.set_bool(lt::settings_pack::enable_natpmp, false);
    pack.set_str(lt::settings_pack::listen_interfaces,
                 "0.0.0.0:6881,[::]:6881");
    pack.set_str(lt::settings_pack::user_agent, "MerlinPlayer/1.2.4");
    pack.set_int(lt::settings_pack::active_downloads, 1);
    pack.set_int(lt::settings_pack::active_seeds, 1);
    pack.set_int(lt::settings_pack::connections_limit, 400);
    // 找 peer 提速（真机报没速度）：DHT 引导节点补全、
    // uTP 开、连接尝试加密优先不拒明文、peer 连接超时缩短
    pack.set_str(lt::settings_pack::dht_bootstrap_nodes,
                 "router.bittorrent.com:6881,router.utorrent.com:6881,"
                 "dht.transmissionbt.com:6881,dht.libtorrent.org:25401");
    pack.set_bool(lt::settings_pack::enable_outgoing_utp, true);
    pack.set_bool(lt::settings_pack::enable_incoming_utp, true);
    pack.set_bool(lt::settings_pack::enable_outgoing_tcp, true);
    pack.set_bool(lt::settings_pack::enable_incoming_tcp, true);
    pack.set_int(lt::settings_pack::peer_connect_timeout, 8);
    pack.set_int(lt::settings_pack::connection_speed, 50);
    pack.set_int(lt::settings_pack::max_peerlist_size, 4000);
    // 移动端上传限速保下行（0=不限，留小口保 peer 互惠）
    pack.set_int(lt::settings_pack::upload_rate_limit, 512 * 1024);
    pack.set_int(lt::settings_pack::alert_mask,
                 lt::alert_category::error
                     | lt::alert_category::status);
    bridge->session = std::make_unique<lt::session>(pack);
    bridge->session->add_extension(&lt::create_ut_metadata_plugin);
    bridge->session->add_extension(&lt::create_ut_pex_plugin);
    bridge->session->add_extension(&lt::create_smart_ban_plugin);
    return bridge.release();
}

void mb_session_destroy(void *session) {
    delete as_bridge(session);
}

int mb_add_magnet(void *session, const char *uri,
                  const char *save_dir) {
    Bridge *b = as_bridge(session);
    if (!b || !uri || !save_dir) return -1;
    std::lock_guard<std::mutex> lock(b->mutex);
    lt::error_code ec;
    lt::add_torrent_params params = lt::parse_magnet_uri(uri, ec);
    if (ec) {
        b->last_error = "parse_magnet_uri: " + ec.message();
        return -1;
    }
    params.save_path = save_dir;
    // 注入公共 tracker：很多磁力不带 tr，只靠 DHT 在国内
    // 出口找 peer 极慢（真机报没速度）
    static const char *kTrackers[] = {
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://tracker.bittor.pw:1337/announce",
        "udp://public.popcorn-tracker.org:6969/announce",
        "udp://tracker.dler.org:6969/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://open.demonii.com:1337/announce",
        "https://tracker.tamersunion.org:443/announce",
        "http://tracker.openbittorrent.com:80/announce",
    };
    for (auto *t : kTrackers) {
        if (std::find(params.trackers.begin(), params.trackers.end(),
                      t) == params.trackers.end()) {
            params.trackers.emplace_back(t);
            params.tracker_tiers.push_back(0);
        }
    }
    // 不开 sequential_download：顺序播放靠 set_piece_deadline
    lt::torrent_handle handle = b->session->add_torrent(params, ec);
    if (ec || !handle.is_valid()) {
        b->last_error = "add_torrent: " + ec.message();
        return -1;
    }
    int id = b->next_id++;
    b->torrents[id] = Entry{handle, save_dir};
    return id;
}

int mb_wait_metadata(void *session, int torrent_id, int timeout_ms) {
    Bridge *b = as_bridge(session);
    if (!b) return -1;
    lt::torrent_handle handle;
    {
        std::lock_guard<std::mutex> lock(b->mutex);
        Entry *e = entry_of(b, torrent_id);
        if (!e) { b->last_error = "torrent id 不存在"; return -1; }
        handle = e->handle;
    }
    auto deadline = std::chrono::steady_clock::now()
        + std::chrono::milliseconds(timeout_ms);
    while (std::chrono::steady_clock::now() < deadline) {
        if (handle.status().has_metadata) return 1;
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    return handle.status().has_metadata ? 1 : 0;
}

int mb_file_count(void *session, int torrent_id) {
    Bridge *b = as_bridge(session);
    if (!b) return 0;
    std::lock_guard<std::mutex> lock(b->mutex);
    Entry *e = entry_of(b, torrent_id);
    if (!e) return 0;
    auto ti = e->handle.torrent_file();
    if (!ti) return 0;
    return ti->num_files();
}

int mb_file_info(void *session, int torrent_id, int file_index,
                 char *path_buf, int path_cap,
                 int64_t *size, int64_t *offset) {
    Bridge *b = as_bridge(session);
    if (!b || !path_buf || path_cap <= 0) return 0;
    std::lock_guard<std::mutex> lock(b->mutex);
    Entry *e = entry_of(b, torrent_id);
    if (!e) return 0;
    auto ti = e->handle.torrent_file();
    if (!ti || file_index < 0 || file_index >= ti->num_files())
        return 0;
    lt::file_index_t idx(file_index);
    std::string path = ti->files().file_path(idx);
    std::snprintf(path_buf, static_cast<size_t>(path_cap),
                  "%s", path.c_str());
    if (size) *size = ti->files().file_size(idx);
    if (offset) *offset = ti->files().file_offset(idx);
    return 1;
}

int64_t mb_piece_length(void *session, int torrent_id) {
    Bridge *b = as_bridge(session);
    if (!b) return 0;
    std::lock_guard<std::mutex> lock(b->mutex);
    Entry *e = entry_of(b, torrent_id);
    if (!e) return 0;
    auto ti = e->handle.torrent_file();
    return ti ? ti->piece_length() : 0;
}

void mb_set_file_priority(void *session, int torrent_id,
                          int file_index, int priority) {
    Bridge *b = as_bridge(session);
    if (!b) return;
    std::lock_guard<std::mutex> lock(b->mutex);
    Entry *e = entry_of(b, torrent_id);
    if (!e) return;
    e->handle.file_priority(lt::file_index_t(file_index),
                            prio(priority));
}

void mb_set_piece_deadline(void *session, int torrent_id,
                           int piece, int deadline_ms, int priority) {
    Bridge *b = as_bridge(session);
    if (!b) return;
    std::lock_guard<std::mutex> lock(b->mutex);
    Entry *e = entry_of(b, torrent_id);
    if (!e) return;
    e->handle.piece_priority(lt::piece_index_t(piece), prio(priority));
    e->handle.set_piece_deadline(lt::piece_index_t(piece),
                                 deadline_ms);
}

void mb_clear_piece_deadlines(void *session, int torrent_id) {
    Bridge *b = as_bridge(session);
    if (!b) return;
    std::lock_guard<std::mutex> lock(b->mutex);
    Entry *e = entry_of(b, torrent_id);
    if (!e) return;
    e->handle.clear_piece_deadlines();
}

int64_t mb_read_file_range(void *session, int torrent_id,
                           int file_index, int64_t offset,
                           int64_t length, void *out) {
    Bridge *b = as_bridge(session);
    if (!b || !out || length <= 0) return -1;
    lt::torrent_handle handle;
    std::string save_dir, rel_path;
    int64_t file_offset = 0, piece_length = 0;
    {
        std::lock_guard<std::mutex> lock(b->mutex);
        Entry *e = entry_of(b, torrent_id);
        if (!e) return -1;
        auto ti = e->handle.torrent_file();
        if (!ti || file_index < 0
            || file_index >= ti->num_files()) return -1;
        lt::file_index_t idx(file_index);
        handle = e->handle;
        save_dir = e->save_dir;
        rel_path = ti->files().file_path(idx);
        file_offset = ti->files().file_offset(idx);
        piece_length = ti->piece_length();
    }
    if (piece_length <= 0) return -1;
    // 全区间片齐才读：稀疏文件未下区读出零字节会毒播放器
    int64_t first = (file_offset + offset) / piece_length;
    int64_t last = (file_offset + offset + length - 1) / piece_length;
    for (int64_t p = first; p <= last; ++p) {
        if (!handle.have_piece(lt::piece_index_t(
                static_cast<int>(p))))
            return -1;
    }
    std::string full = save_dir + "/" + rel_path;
    FILE *fp = std::fopen(full.c_str(), "rb");
    if (!fp) return -1;
    int64_t got = -1;
    if (std::fseek(fp, static_cast<long>(offset), SEEK_SET) == 0) {
        size_t n = std::fread(out, 1, static_cast<size_t>(length), fp);
        if (n == static_cast<size_t>(length)) got = length;
    }
    std::fclose(fp);
    return got;
}

void mb_progress(void *session, int torrent_id, double *fraction,
                 int64_t *download_rate, int *peers,
                 int64_t *downloaded) {
    Bridge *b = as_bridge(session);
    if (fraction) *fraction = 0;
    if (download_rate) *download_rate = 0;
    if (peers) *peers = 0;
    if (downloaded) *downloaded = 0;
    if (!b) return;
    lt::torrent_handle handle;
    {
        std::lock_guard<std::mutex> lock(b->mutex);
        Entry *e = entry_of(b, torrent_id);
        if (!e) return;
        handle = e->handle;
    }
    lt::torrent_status st = handle.status();
    if (fraction) *fraction = st.progress;
    if (download_rate) *download_rate = st.download_payload_rate;
    if (peers) *peers = st.num_peers;
    if (downloaded) *downloaded = st.total_done;
}

void mb_remove(void *session, int torrent_id, int delete_files) {
    Bridge *b = as_bridge(session);
    if (!b) return;
    std::lock_guard<std::mutex> lock(b->mutex);
    Entry *e = entry_of(b, torrent_id);
    if (!e) return;
    b->session->remove_torrent(
        e->handle,
        delete_files ? lt::session::delete_files
                     : lt::remove_flags_t{});
    b->torrents.erase(torrent_id);
}

const char *mb_last_error(void *session) {
    Bridge *b = as_bridge(session);
    if (!b) return "bridge 不存在";
    return b->last_error.c_str();
}

} // extern "C"
