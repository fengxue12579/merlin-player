import SwiftUI
import Foundation
import Network
import UIKit
import CommonCrypto
import RemuxKit

// MARK: - 流形态预探（自动路由）
//
// 播放前先探 codec/封装。2026-12-19 用户真机：好多 Aether 能播的被自动跳到
// 重封装又播得很卡。口径收窄：auto 默认先 Aether，只有实锤 Aether 播不了的
// 才预探直达重封装（拆流换 fMP4 喂系统硬解），不猜、不降画质：
//   - HEVC 装在 TS 里（看剧AI 海外4K 黑屏有声的实锤形态，HLS/裸 TS 同口径）
//   - HLS 分片伪装成图片等后缀但魔数是 FLV/MKV 等怪容器（按魔数不看后缀；
//     分片不是合法 HLS 段，Aether 的 HLS 解析救不了，维持直达）
//   - 分离音轨合流（宿主层强制重封装，Aether/原生无 split 接口，不在本预探）
// FLV/AVI/WMV/MPEG-PS/裸 TS(H.264 等)/MKV 直链一律先 Aether（其 FFmpeg 拆流
// 本就认这些容器），看门狗失败再降 remux（回退链已接线）。TS 内非 HEVC 的
// 非 H.264 codec（MPEG-2 等）同理先 Aether，不再凭 codec 直达。
// 探不到/超时/失败一律回规矩流原路，不因预探挡播放。

struct StreamProbeResult {
    var useRemux = false
    var reason = ""
    var isHLS = false
    // HLS 已解析到的媒体清单（master 已选最高码率档），重封装供字节直接用，免二次解析
    var mediaPlaylistURL: URL? = nil
    // master 独立音频 rendition 清单（EXT-X-MEDIA TYPE=AUDIO），重封装双路供字节合流
    var audioPlaylistURL: URL? = nil
    // master RESOLUTION 探到的画面尺寸（自动旋转用；无 master/未声明为 nil）
    var videoSize: CGSize? = nil
    // 流内 HDR 标记：master VIDEO-RANGE=PQ 且非杜比 codec = HDR10，
    // 路由 FS 正规转 SDR；杜比视界（dvh1/dvhe）保留 Aether 不进 FS
    var isHDR10 = false
    var isDolbyVision = false
    // HDR 判据依据与是否实锤：只有 master VIDEO-RANGE 明确声明
    // （PQ/HLG/SDR）或杜比 codec 才 conclusive，可纠回名称临时路由；
    // VIDEO-RANGE 缺省只是未声明（不少 HDR 源不写该属性），判 unknown
    // 不纠回——否则未声明的真 HDR 会被误纠回 Aether 继续过亮。无 master
    // （单 media 清单）同理 inconclusive，名称临时起始不纠回不乱转。
    var hdrBasis = "unknown"
    var hdrConclusive = false
    // 身份单调合并（单一真源）：杜比 > HDR10 > SDR 实锤 > 未知，
    // 后到证据只升级不降级。旧版各路直接赋值覆盖：master HDR 覆盖
    // 分片杜比盒、深探 SDR 覆盖头 HDR、尾部杜比盒被头 HDR 挡住，
    // 杜比被当 HDR10 送进 FS（监工 FAIL）
    mutating func mergeHDRIdentity(dolby: Bool, hdr: Bool,
                                   conclusive: Bool, basis: String) {
        if dolby {
            isDolbyVision = true; isHDR10 = false
            hdrBasis = basis; hdrConclusive = true
        } else if hdr, !isDolbyVision {
            isHDR10 = true
            hdrBasis = basis; hdrConclusive = true
        } else if conclusive, !isDolbyVision, !isHDR10 {
            hdrBasis = basis; hdrConclusive = true
        }
    }
    // HLS 直播实探：media 清单无 ENDLIST 且非 PLAYLIST-TYPE:VOD = 直播/
    // EVENT 形态（true）；有 ENDLIST/VOD 标记 = 点播（false）；非 HLS/
    // 清单截断探不到 = nil 不定性。宿主据此翻 isLive，不靠标题/集数猜。
    var isLiveHLS: Bool? = nil
    var liveBasis = "unknown"
    // VOD 总时长（media 清单 EXTINF 求和，完整清单且 ENDLIST/VOD 才记）：
    // demuxer 对 HLS/TS 常报 duration=0，旧版进度分母只能拿已产出
    // 兜底、一段段往上涨（真机「进度条一小段一小段加」）。探针已
    // 整拉 media 清单，顺手求和零额外请求；直播/截断恒 0 不编造。
    var totalDuration: Double = 0
    // HLS master 真档位（清晰度面板用）：标签/地址等长、按画质降序，
    // currentVariantIndex 对齐 pickVariant 选定档；单档/非 master 为空，
    // 宿主无档不显按钮（旧版档位只在预探内部选最高档、面板恒灰）
    var variantLabels: [String] = []
    var variantURLs: [String] = []
    var currentVariantIndex = 0
    // 探不到/超时/取头失败：结论不可靠，不进缓存（下次进页重探，不钉死黑屏）
    var inconclusive = false
}

enum StreamProbe {
    private static var cache: [String: (Date, StreamProbeResult)] = [:]
    private static let cacheLock = NSLock()

    static func probe(url: URL, headers: [String: String], isLive: Bool) async -> StreamProbeResult {
        let headerSig = headers.keys.sorted().map { "\($0)=\(headers[$0] ?? "")" }.joined(separator: "&")
        let key = url.absoluteString + "|" + headerSig + "|" + (isLive ? "live" : "vod")
        cacheLock.lock()
        // 阳性缓存 10 分钟；阴性只缓存 60 秒节流（免每次进页重复探 8 秒，
        // 又不把瞬时失败的怪流长时间钉死在原内核）
        if let hit = cache[key],
           Date().timeIntervalSince(hit.0) < ((hit.1.useRemux || hit.1.hdrConclusive) ? 600 : 60) {
            cacheLock.unlock()
            return hit.1
        }
        cacheLock.unlock()
        // 总预算 3 秒封顶(f7黑屏等待:8秒探测整段黑屏干等):
        // 超时放行原内核起播,不让预探挡播放;inconclusive不缓存,
        // 下次进页重探。慢源HDR身份可能漏判留Aether(边界明说),
        // 名称/Emby身份已定者不进探测等待不受影响。
        // 不用 withTaskGroup：它等全部子任务结束，取头 continuation 不响应取消，
        // 慢源会把「切自动」卡在探测页远超预算。竞速先到先回，慢任务后台自生自灭。
        let result: StreamProbeResult = (try? await withCheckedThrowingContinuation { cont in
            let once = ResumeOnce<StreamProbeResult>(cont)
            Task {
                let r = await probeUncached(url: url, headers: headers, isLive: isLive)
                // 超时后慢探测仍在后台跑完：结果写回缓存，下次
                // 进页/切回同 URL 直接命中，不重复深探抢带宽
                // （监工FAIL:旧版超时结果被丢弃、每次进页重探）
                if !r.inconclusive {
                    cacheLock.lock()
                    if cache.count > 64 { cache.removeAll() }
                    cache[key] = (Date(), r)
                    cacheLock.unlock()
                }
                once.resume(returning: r)
            }
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                var r = StreamProbeResult(); r.inconclusive = true; once.resume(returning: r)
            }
        }) ?? StreamProbeResult()
        if !result.inconclusive {
            cacheLock.lock()
            if cache.count > 64 { cache.removeAll() }
            cache[key] = (Date(), result)
            cacheLock.unlock()
        }
        return result
    }

    private static func probeUncached(url: URL, headers: [String: String], isLive: Bool) async -> StreamProbeResult {
        var result = StreamProbeResult()
        let ext = url.pathExtension.lowercased()
        // DASH 不归重封装（供字节层不解析 mpd），维持原内核；但身份
        // 仍须判：mpd 文本带杜比 codec/SupplementalProperty 或 PQ
        // transfer 时记身份，防粘性/起始 FS 把杜比 DASH 送进 FS
        if ext == "mpd" {
            if let head = await fetchHead(url: url, headers: headers, limit: 262144),
               let text = String(data: head, encoding: .utf8)?.lowercased() {
                if ["dvh1", "dvhe", "dvc1", "dav1", "dvav", "dva1",
                    "dolbyvision", "dolby vision", "dovi"].contains(where: { text.contains($0) }) {
                    result.mergeHDRIdentity(dolby: true, hdr: false,
                                            conclusive: true, basis: "mpd-dolby")
                } else if text.contains("smpte2084") || text.contains("smpte-st-2084")
                            || text.contains("arib-std-b67")
                            || text.contains("transfercharacteristics=\"16\"")
                            || text.contains("transfercharacteristics='16'")
                            || text.contains("transfercharacteristics=\"18\"")
                            || text.contains("transfercharacteristics='18'") {
                    result.mergeHDRIdentity(dolby: false, hdr: true,
                                            conclusive: true, basis: "mpd-pq-transfer")
                }
            }
            return result
        }
        // 直链容器后缀明确是怪容器：仍取魔数核对，避免把改名 mp4 误路由
        let head = await fetchHead(url: url, headers: headers, limit: 65536)
        guard let head, !head.isEmpty else {
            // Range 取头失败（CDN 416/签名失效）但后缀是 m3u8：退回整清单文本探
            if ext == "m3u8" {
                result.isHLS = true
                return await probeHLS(url: url, headers: headers, firstText: nil)
            }
            result.inconclusive = true
            return result
        }
        if isPlaylist(head) || ext == "m3u8" {
            result.isHLS = true
            return await probeHLS(url: url, headers: headers, firstText: String(data: head, encoding: .utf8))
        }
        // HDR 直链（MP4/MKV 无 master）：头字节 colr/EBML Colour 实锤
        // PQ/HLG 路 FS 转 SDR，明确 SDR transfer 可纠回名称临时路由；
        // 探不到保持 unknown 不纠回（与 master 缺省同口径）。
        applyDirectHDR(head, to: &result)
        // 直链深探：64KB 头探不到不等于 SDR——MKV Colour 在 Tracks
        // 深处、MP4 moov/colr 常在文件尾（非 faststart），旧版只扫
        // 头 64KB 大批 HDR 漏判留 Aether 过亮。未实锤时扩到 1MB 头，
        // MP4/MOV 再探尾部 1MB（Range 门控拿到总长才探尾）。
        // 深探门控后缀∪魔数（自审P1）：无后缀直链(token路径/Emby
        // stream?static=true)旧版只扫64KB整批漏判
        let sniffed = sniffContainer(head)
        let deepOK = ["mp4", "mkv", "mov", "m4v", "webm"].contains(ext)
            || sniffed == .mkv || sniffed == .mp4
        // HDR 已实锤也深探：非 faststart 杜比 MP4 的 dvcC 在尾部 moov，
        // 头部 colr PQ 先判 HDR10 就停探会把杜比送进 FS。SDR 实锤不深探
        // （信任 SDR 定案，省带宽；多轨 SDR+杜比并存为已知边界）
        if !result.isDolbyVision, deepOK,
           !result.hdrConclusive || result.isHDR10 {
            if let deep = await fetchHead(url: url, headers: headers, limit: 1_048_576),
               deep.count > head.count {
                applyDirectHDR(deep, to: &result)
                if result.hdrConclusive { result.hdrBasis += "(deep-head)" }
            }
            if !result.isDolbyVision,
               ["mp4", "mov", "m4v"].contains(ext) || sniffed == .mp4 {
                let gate = await probeRangeGate(url: url, headers: headers)
                if gate.seekable, gate.totalLength > 1_048_576,
                   let tail = await fetchHead(
                       url: url, headers: headers, limit: 1_048_576,
                       byteRange: (gate.totalLength - 1_048_576, 1_048_576)) {
                    applyDirectHDR(tail, to: &result)
                    if result.hdrConclusive { result.hdrBasis += "(tail-moov)" }
                }
            }
        }
        switch sniffContainer(head) {
        case .ts:
            // 只有 HEVC-in-TS 是实锤黑屏有声形态，直达重封装；
            // 裸 TS 其余 codec（含 H.264/MPEG-2）先 Aether，失败看门狗降 remux。
            if tsVideoCodec(head) == "hevc" {
                result.useRemux = true; result.reason = "HEVC-in-TS"
            }
        case .flv, .mkv, .avi, .asf, .mpegPS, .mp4, .unknown:
            // FLV/AVI/WMV/MPEG-PS/MKV 直链先 Aether（FFmpeg 拆流认容器），
            // 不再预探直达重封装；直播 FLV 同口径走原内核低延迟。
            break
        }
        return result
    }

    // 直链/fMP4 头部 HDR 实锤：MP4 colr(nclx primaries/transfer) 与
    // MKV EBML Colour(TransferCharacteristics 0x55BA/Primaries 0x55BB)。
    // transfer 16=PQ、18=HLG 判 HDR；13/14/15(sRGB/BT709/BT2020-10 SDR
    // 常用) 且 primaries 非 9 时判 SDR 实锤。杜比 box(dvcC/dvvC/dvwC)
    // 优先保留 Aether。扫入参全量（头/深头/尾 moov，≤1MB），探不到 unknown 不纠回不乱转。
    static func applyDirectHDR(_ head: Data, to result: inout StreamProbeResult) {
        let b = [UInt8](head.prefix(1_048_576))
        func contains(_ pat: [UInt8]) -> Bool {
            guard b.count >= pat.count else { return false }
            for i in 0...(b.count - pat.count) where Array(b[i..<(i + pat.count)]) == pat {
                return true
            }
            return false
        }
        // 杜比配置盒不分容器扫（自审P0）：MKV的DOVI配置常内嵌
        // dvcC/dvvC盒或CodecPrivate带dvhe/dvh1标识，旧版只在MP4
        // 语境认，MKV杜比transfer=16被判HDR10送FS(P5绿紫屏)
        // 杜比 sample entry/配置盒全形态：dvcC/dvvC/dvwC 盒与
        // dvh1/dvhe/dvc1/dav1/dvav/dva1 entry、MKV DOVI 配置记录。
        // 旧版只认 dvcC 系+dvh1/dvhe，dvc1/dav1 杜比被 colr PQ 判
        // HDR10 送 FS
        let dolbyPatterns: [[UInt8]] = [
            [0x64, 0x76, 0x63, 0x43], [0x64, 0x76, 0x76, 0x43],
            [0x64, 0x76, 0x77, 0x43],  // dvcC/dvvC/dvwC
            [0x64, 0x76, 0x68, 0x31], [0x64, 0x76, 0x68, 0x65],  // dvh1/dvhe
            [0x64, 0x76, 0x63, 0x31], [0x64, 0x61, 0x76, 0x31],  // dvc1/dav1
            [0x64, 0x76, 0x61, 0x76], [0x64, 0x76, 0x61, 0x31],  // dvav/dva1
            [0x44, 0x4F, 0x56, 0x49],  // DOVI
        ]
        if dolbyPatterns.contains(where: { contains($0) }) {
            result.mergeHDRIdentity(dolby: true, hdr: false,
                                    conclusive: true, basis: "dolby-box/entry")
            return
        }
        // MP4 colr: size(4) 'colr' 'nclx' primaries(2) transfer(2) matrix(2)
        // 多轨多 colr：HDR 命中即定案；SDR 只记候选继续扫，后段 HDR
        // colr 不被前段 SDR 提前 return 吞掉（EBML 后命中覆盖同类）。
        var sdrBasis: String? = nil
        if b.count > 18 {
            for i in 0...(b.count - 18) where b[i] == 0x63 && b[i + 1] == 0x6F
                && b[i + 2] == 0x6C && b[i + 3] == 0x72
                && b[i + 4] == 0x6E && b[i + 5] == 0x63
                && b[i + 6] == 0x6C && (b[i + 7] == 0x78 || b[i + 7] == 0x63) {
                // nclx与QuickTime nclc同布局（自审P1）
                let prim = Int(b[i + 8]) << 8 | Int(b[i + 9])
                let transfer = Int(b[i + 10]) << 8 | Int(b[i + 11])
                if transfer == 16 || transfer == 18 {
                    result.mergeHDRIdentity(dolby: false, hdr: true,
                                            conclusive: true,
                                            basis: "mp4-colr-transfer=\(transfer)")
                    return
                } else if prim != 9 && (13...15).contains(transfer), sdrBasis == nil {
                    sdrBasis = "mp4-colr-sdr-transfer=\(transfer)"
                }
            }
        }
        if let sdrBasis {
            // 不 return：多轨文件前段 colr SDR 后段 EBML Colour
            // HDR 时旧版提前定案吞 HDR；单调合并下后段 HDR 可升级
            result.mergeHDRIdentity(dolby: false, hdr: false,
                                    conclusive: true, basis: sdrBasis)
        }
        // MKV EBML: 55 BA 81 <transfer> 与 55 BB 81 <primaries> 同 Colour 段。
        // 首个合法值定案、后命中不覆盖：旧版扫满 1MB 取最后一个，
        // 压缩帧随机字节撞 55 BA 81 xx 即可把真 Colour 覆盖成假值
        // （监工建议项）。transfer 合法域 0...18、primaries 0...22，
        // 域外值是随机撞字节不认。
        var transfer: Int? = nil, primaries: Int? = nil
        if b.count > 5 {
            for i in 0...(b.count - 5) where b[i] == 0x55 {
                // 1字节尺寸81 xx 与2字节尺寸82 00 xx 都认（自审P1：
                // 旧版只认81，2字节编码整段漏扫）
                let val: Int?
                if b[i + 2] == 0x81 { val = Int(b[i + 3]) }
                else if b[i + 2] == 0x82, b[i + 3] == 0 { val = Int(b[i + 4]) }
                else { val = nil }
                guard let val else { continue }
                if b[i + 1] == 0xBA, transfer == nil, val <= 18 { transfer = val }
                if b[i + 1] == 0xBB, primaries == nil, val <= 22 { primaries = val }
                if transfer != nil, primaries != nil { break }
            }
        }
        if let transfer, transfer == 16 || transfer == 18 {
            result.mergeHDRIdentity(dolby: false, hdr: true, conclusive: true,
                                    basis: "mkv-colour-transfer=\(transfer)")
        } else if let transfer, (13...15).contains(transfer),
                  let primaries, primaries != 9 {
            // primaries缺失不判SDR实锤（自审P1）：nil!=9旧版为真，
            // 无primaries元素即SDR conclusive可纠回真HDR路由
            result.mergeHDRIdentity(dolby: false, hdr: false, conclusive: true,
                                    basis: "mkv-colour-sdr-transfer=\(transfer)")
        }
        // HEVC SPS VUI 兜底（2026-12-21 HDR 转 SDR 无变化根查）：
        // 容器色标并不可靠——ffmpeg/mkvmerge 不少 MKV 根本不写
        // EBML Colour、MP4 colr 在尾 moov 且 Range 探尾失败即漏、
        // TS/HLS 分片无容器色标；旧版只认 colr/Colour+名称+Emby，
        // 无标记 HDR 身份 unknown 留 Aether 过亮、开关怎么切都
        // 无变化。SPS VUI colour_description 是码流自带真值
        // （primaries 9 + transfer 16 PQ/18 HLG），hvcC/CodecPrivate
        // 与 Annex B 分片头里都有。单调合并：HDR 升级压 SDR 候选，
        // SDR 只认 BT709(1/1) 实锤纠回名称，不拿未知冒充。
        if !result.isDolbyVision, !result.isHDR10,
           let sps = scanHEVCSPSColour(b) {
            if sps.primaries == 9, sps.transfer == 16 || sps.transfer == 18 {
                result.mergeHDRIdentity(dolby: false, hdr: true, conclusive: true,
                                        basis: "hevc-sps-vui-transfer=\(sps.transfer)")
            } else if sps.primaries == 1, sps.transfer == 1 {
                result.mergeHDRIdentity(dolby: false, hdr: false, conclusive: true,
                                        basis: "hevc-sps-vui-sdr")
            }
        }
    }

    // MARK: HEVC SPS VUI 色彩解析
    // 扫 0x42 0x01（SPS NAL 头：type 33<<1、layer 0、tid 1）候选，
    // 逐个 RBSP 去仿真预防后全量解析 SPS 到 VUI colour_description；
    // 结构校验（尺寸/chroma/位深/参考图集数域）挡随机撞字节误判。
    // Python 原型同逻辑已在 ffmpeg 生成的 PQ/HLG/SDR MKV·MP4·TS
    // 样本实测全对（primaries/transfer/尺寸），Swift 版同构移植。
    private struct SPSBitReader {
        let bytes: [UInt8]
        var pos = 0
        mutating func u(_ n: Int) -> Int? {
            var v = 0
            for _ in 0..<n {
                let byte = pos >> 3
                guard byte < bytes.count else { return nil }
                v = (v << 1) | Int((bytes[byte] >> (7 - (pos & 7))) & 1)
                pos += 1
            }
            return v
        }
        mutating func ue() -> Int? {
            var zeros = 0
            while true {
                guard let bit = u(1) else { return nil }
                if bit == 1 { break }
                zeros += 1
                if zeros > 31 { return nil }
            }
            guard let suffix = u(zeros) else { return nil }
            return (1 << zeros) - 1 + suffix
        }
    }

    private static func scanHEVCSPSColour(_ b: [UInt8])
        -> (primaries: Int, transfer: Int)? {
        guard b.count > 16 else { return nil }
        var attempts = 0
        for i in 0...(b.count - 2) where b[i] == 0x42 && b[i + 1] == 0x01 {
            attempts += 1
            if attempts > 128 { break }
            // RBSP 去仿真预防：00 00 03 -> 00 00
            var rbsp: [UInt8] = []
            rbsp.reserveCapacity(1024)
            var zeros = 0
            for x in b[i..<min(b.count, i + 1024)] {
                if zeros >= 2, x == 3 { zeros = 0; continue }
                rbsp.append(x)
                zeros = x == 0 ? zeros + 1 : 0
            }
            if let colour = parseHEVCSPSColour(rbsp) { return colour }
        }
        return nil
    }

    private static func parseHEVCSPSColour(_ nal: [UInt8])
        -> (primaries: Int, transfer: Int)? {
        var br = SPSBitReader(bytes: nal)
        guard br.u(1) == 0, br.u(6) == 33, br.u(6) != nil,
              let tid = br.u(3), tid != 0,
              br.u(4) != nil, let maxSub = br.u(3), maxSub <= 6,
              br.u(1) != nil else { return nil }
        // profile_tier_level(general, maxSub)
        func ptlProfile() -> Bool {
            br.u(2) != nil && br.u(1) != nil && br.u(5) != nil
                && br.u(32) != nil && br.u(4) != nil && br.u(44) != nil
        }
        guard ptlProfile(), br.u(8) != nil else { return nil }
        var profilePresent: [Bool] = []
        var levelPresent: [Bool] = []
        for _ in 0..<maxSub {
            guard let p = br.u(1), let l = br.u(1) else { return nil }
            profilePresent.append(p == 1)
            levelPresent.append(l == 1)
        }
        if maxSub > 0 {
            for _ in maxSub..<8 where br.u(2) == nil { return nil }
        }
        for i in 0..<maxSub {
            if profilePresent[i], !ptlProfile() { return nil }
            if levelPresent[i], br.u(8) == nil { return nil }
        }
        guard let spsID = br.ue(), spsID <= 15,
              let chroma = br.ue(), chroma <= 3 else { return nil }
        if chroma == 3, br.u(1) == nil { return nil }
        guard let width = br.ue(), let height = br.ue(),
              (16...16384).contains(width), (16...16384).contains(height)
        else { return nil }
        if br.u(1) == 1 {  // conformance window
            for _ in 0..<4 where br.ue() == nil { return nil }
        }
        guard let depthLuma = br.ue(), depthLuma <= 6,
              let depthChroma = br.ue(), depthChroma <= 6,
              let log2Poc = br.ue(), log2Poc <= 12 else { return nil }
        guard let orderingPresent = br.u(1) else { return nil }
        for _ in (orderingPresent == 1 ? 0 : maxSub)...maxSub {
            guard br.ue() != nil, br.ue() != nil, br.ue() != nil
            else { return nil }
        }
        for _ in 0..<6 where br.ue() == nil { return nil }
        if br.u(1) == 1, br.u(1) == 1 { return nil }  // scaling list data 不解析
        guard br.u(1) != nil, br.u(1) != nil else { return nil }  // amp/sao
        if br.u(1) == 1 {  // pcm
            guard br.u(4) != nil, br.u(4) != nil, br.ue() != nil,
                  br.ue() != nil, br.u(1) != nil else { return nil }
        }
        guard let numShortTerm = br.ue(), numShortTerm <= 64 else { return nil }
        var numDeltaPocs: [Int] = []
        for idx in 0..<numShortTerm {
            var inter = false
            if idx > 0 {
                guard let flag = br.u(1) else { return nil }
                inter = flag == 1
            }
            if inter {
                guard br.u(1) != nil, br.ue() != nil else { return nil }
                var count = 0
                for _ in 0...(numDeltaPocs[idx - 1]) {
                    guard let used = br.u(1) else { return nil }
                    var useDelta = 1
                    if used == 0 {
                        guard let d = br.u(1) else { return nil }
                        useDelta = d
                    }
                    if used == 1 || useDelta == 1 { count += 1 }
                }
                numDeltaPocs.append(count)
            } else {
                guard let neg = br.ue(), let pos = br.ue(),
                      neg <= 32, pos <= 32 else { return nil }
                for _ in 0..<(neg + pos) {
                    guard br.ue() != nil, br.u(1) != nil else { return nil }
                }
                numDeltaPocs.append(neg + pos)
            }
        }
        if br.u(1) == 1 {  // long-term refs
            guard let numLongTerm = br.ue(), numLongTerm <= 32 else { return nil }
            for _ in 0..<numLongTerm {
                guard br.u(log2Poc + 4) != nil, br.u(1) != nil else { return nil }
            }
        }
        guard br.u(1) != nil, br.u(1) != nil,  // temporal mvp/strong intra
              br.u(1) == 1 else { return nil }  // vui present
        if br.u(1) == 1 {  // aspect ratio
            guard let idc = br.u(8) else { return nil }
            if idc == 255, br.u(16) == nil || br.u(16) == nil { return nil }
        }
        if br.u(1) == 1, br.u(1) == nil { return nil }  // overscan
        guard br.u(1) == 1, br.u(3) != nil, br.u(1) != nil,
              br.u(1) == 1,  // video signal + colour description present
              let primaries = br.u(8), let transfer = br.u(8),
              br.u(8) != nil else { return nil }
        return (primaries, transfer)
    }

    // MARK: HLS 预探

    private static func probeHLS(url: URL, headers: [String: String], firstText: String?) async -> StreamProbeResult {
        var result = StreamProbeResult()
        result.isHLS = true
        var playlistURL = url
        var text = firstText
        if text == nil || !(text?.contains("#EXTM3U") ?? false) {
            text = await fetchText(url: url, headers: headers)
        }
        if text?.contains("#EXT-X-STREAM-INF") == true,
           let whole = await fetchText(url: url, headers: headers),
           whole.contains("#EXT-X-STREAM-INF") { text = whole }
        guard let text, text.contains("#EXTM3U") else { result.inconclusive = true; return result }
        var codecs = ""
        if text.contains("#EXT-X-STREAM-INF") {
            // master：画质优先选最高码率档（与选档口径一致），记它的 CODECS
            let variants = parseMaster(text, base: url)
            guard let best = pickVariant(variants) else { return result }
            // 真档位出预探：同 URL 去重、画质降序（码率>像素），
            // 标签认 RESOLUTION 高度，无高度认码率 Mbps，不编造档位名
            var seenVariantURLs = Set<String>()
            let orderedVariants = variants
                .filter { seenVariantURLs.insert($0.url.absoluteString).inserted }
                .sorted {
                    $0.bandwidth != $1.bandwidth ? $0.bandwidth > $1.bandwidth
                        : $0.width * $0.height > $1.width * $1.height
                }
            if orderedVariants.count > 1 {
                result.variantLabels = orderedVariants.map { v in
                    if v.height > 0 { return "\(v.height)P" }
                    if v.bandwidth > 0 {
                        return String(format: "%.1f Mbps", Double(v.bandwidth) / 1_000_000)
                    }
                    return "档位"
                }
                result.variantURLs = orderedVariants.map { $0.url.absoluteString }
                result.currentVariantIndex = orderedVariants
                    .firstIndex { $0.url == best.url } ?? 0
            }
            codecs = best.codecs.lowercased()
            playlistURL = best.url
            // HDR身份保守并集（自审P1）：只认最高码率档与内核ABR
            // 实际选档可脱钩。任一档杜比->杜比守卫；任一档PQ/HLG
            // 且无杜比->HDR；全档明确SDR才SDR实锤。
            let allCodecs = variants.map { $0.codecs.lowercased() }.joined(separator: ",")
            result.isDolbyVision = ["dvh1", "dvhe", "dvc1", "dav1",
                                    "dvav", "dva1", "dvh.", "dovi"]
                .contains { allCodecs.contains($0) }
            let anyPQ = variants.contains {
                ["PQ", "HLG", "HDR10", "HDR"].contains($0.videoRange)
            }
            let allSDR = variants.allSatisfy { $0.videoRange == "SDR" }
            result.isHDR10 = anyPQ && !result.isDolbyVision
            result.hdrConclusive = result.isDolbyVision || anyPQ || allSDR
            result.hdrBasis = result.isDolbyVision ? "codecs-dolby(union)"
                : (anyPQ ? "VIDEO-RANGE=PQ/HLG(union)"
                   : (allSDR ? "VIDEO-RANGE=SDR(all)"
                      : "master-no-video-range(unknown)"))
            result.audioPlaylistURL = parseAudioRendition(text, base: url, group: best.audioGroup)
            guard let media = await fetchText(url: playlistURL, headers: headers) else { result.inconclusive = true; return result }
            var probed = await probeMediaPlaylist(media, playlistURL: playlistURL, headers: headers, codecs: codecs, complete: true)
            probed.audioPlaylistURL = result.audioPlaylistURL
            probed.variantLabels = result.variantLabels
            probed.variantURLs = result.variantURLs
            probed.currentVariantIndex = result.currentVariantIndex
            // master 与分片 init 身份单调合并：旧版 master conclusive
            // 整段覆盖分片，master 报 PQ 而 init 带杜比盒时杜比被吞、
            // master 报 SDR 而 init colr PQ 时 HDR 被吞
            probed.mergeHDRIdentity(dolby: result.isDolbyVision,
                                    hdr: result.isHDR10,
                                    conclusive: result.hdrConclusive,
                                    basis: result.hdrBasis)
            if best.width > 0, best.height > 0 {
                probed.videoSize = CGSize(width: best.width, height: best.height)
            }
            return probed
        }
        // 直达 media 清单：firstText 是 64KB 取头可能截断（长 VOD 清单
        // ENDLIST 在尾部被截掉会误判直播）；接近上限时整拉再判。
        var mediaText = text
        var complete = text.utf8.count < 60_000
        if !complete, let whole = await fetchText(url: playlistURL, headers: headers),
           whole.contains("#EXTM3U") {
            mediaText = whole
            complete = true
        }
        return await probeMediaPlaylist(mediaText, playlistURL: playlistURL, headers: headers, codecs: codecs, complete: complete)
    }

    private static func probeMediaPlaylist(_ text: String, playlistURL: URL,
                                           headers: [String: String], codecs: String,
                                           complete: Bool) async -> StreamProbeResult {
        var result = StreamProbeResult()
        result.isHLS = true
        result.mediaPlaylistURL = playlistURL
        let parsed = HLSPlaylist.parse(text, base: playlistURL)
        // 直播实探（清单形态真字段）：完整清单无 ENDLIST 且非 VOD 标记
        // = 直播/EVENT；截断清单不定性（nil），不拿缺尾冒充直播。
        if complete, !parsed.segments.isEmpty {
            if parsed.isEndList || text.contains("#EXT-X-PLAYLIST-TYPE:VOD") {
                result.isLiveHLS = false
                result.liveBasis = "endlist/vod"
            } else {
                result.isLiveHLS = true
                result.liveBasis = text.contains("#EXT-X-PLAYLIST-TYPE:EVENT")
                    ? "playlist-type-event" : "no-endlist"
            }
        }
        if complete, parsed.isEndList
            || text.contains("#EXT-X-PLAYLIST-TYPE:VOD") {
            let sum = parsed.segments.reduce(0) { $0 + $1.duration }
            if sum > 0 { result.totalDuration = sum }
        }
        // SAMPLE-AES/DRM 解不了，重封装也救不了，维持原内核
        if let method = parsed.keyMethod, method != "NONE", method != "AES-128" {
            return result
        }
        // fMP4 HLS（EXT-X-MAP + ftyp 分片）是规矩流，HEVC 也能硬解，不路由
        let declaredHEVC = codecs.contains("hvc1") || codecs.contains("hev1") || codecs.contains("hevc")
        let sniffURL = parsed.mapURL ?? parsed.segments.first?.url
        // BYTERANGE 首片/MAP 嗅探按 offset 取头，整文件头是别的分片字节
        let sniffSeg = parsed.segments.first
        let sniffRange: (Int64, Int64)? = parsed.mapURL != nil
            ? sniffSeg.flatMap { seg in seg.mapByteLength.map { (seg.mapByteOffset ?? 0, $0) } }
            : sniffSeg.flatMap { seg in seg.byteLength.map { (seg.byteOffset ?? 0, $0) } }
        guard let sniffURL, var head = await fetchHead(url: sniffURL, headers: headers,
                                                       limit: 65536, byteRange: sniffRange) else {
            // 分片探不到：无 EXT-X-MAP（非 fMP4）且 master 明声明 HEVC codec，
            // 分片只能是 TS 装 HEVC（黑屏有声实锤形态），凭声明直达重封装；
            // 有 MAP 的 fMP4 HEVC 是规矩流，维持原路。探不到标 inconclusive 不缓存。
            if declaredHEVC && parsed.mapURL == nil {
                result.useRemux = true; result.reason = "HEVC-in-TS（CODECS 声明）"
            } else {
                result.inconclusive = true
            }
            return result
        }
        // AES-128 加密分片：密文嗅探恒 unknown（看剧AI 海外线漏判嫌疑），
        // 取 key 解密头部再嗅探。CBC 解截断头须无填充、长度取 16 倍数。
        if parsed.mapURL == nil, let seg = parsed.segments.first,
           seg.keyMethod == "AES-128", let keyURI = seg.keyURI,
           let keyURL = URL(string: keyURI, relativeTo: playlistURL)?.absoluteURL,
           let key = await fetchData(url: keyURL, headers: headers), key.count == 16,
           let plain = aes128DecryptHead(head, key: key, ivHex: seg.keyIV, sequence: seg.sequence) {
            head = plain
        }
        // 身份先扫分片头（杜比盒/colr/Colour）：怪容器直达 FS 前先认
        // 身份，杜比怪流不进 FS、HDR 怪流 FS 失败回 Aether 不降重封装
        applyDirectHDR(head, to: &result)
        switch sniffContainer(head) {
        case .ts:
            // 只有 HEVC-in-TS 直达（CODECS 声明或分片 PMT 实锤任一）；
            // TS 内其余 codec 先 Aether，失败看门狗降 remux。
            if declaredHEVC || tsVideoCodec(head) == "hevc" {
                result.useRemux = true; result.reason = "HEVC-in-TS"
            }
        case .flv, .mkv, .avi, .asf, .mpegPS:
            result.useRemux = true; result.reason = "HLS 分片实为 \(sniffContainer(head).label) 容器"
        case .mp4:
            break  // fMP4 init 身份已在上方扫过
        case .unknown:
            // 嗅探不出容器但 master 明声明 HEVC 且无 MAP：TS 装 HEVC 嫌疑最大
            // （加密/伪装头），直达重封装胜过 Aether 黑屏有声；无声明标不可靠重探。
            if declaredHEVC && parsed.mapURL == nil {
                result.useRemux = true; result.reason = "HEVC-in-TS（CODECS 声明）"
            } else if parsed.mapURL == nil {
                result.inconclusive = true
            }
        }
        return result
    }

    // AES-128-CBC 解密截断头部（无填充）：供加密分片嗅探
    static func aes128DecryptHead(_ data: Data, key: Data, ivHex: String?, sequence: Int) -> Data? {
        var iv = Data(count: 16)
        if let ivHex {
            let hex = ivHex.hasPrefix("0x") || ivHex.hasPrefix("0X") ? String(ivHex.dropFirst(2)) : ivHex
            var bytes: [UInt8] = []
            var idx = hex.startIndex
            while idx < hex.endIndex {
                let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
                bytes.append(UInt8(hex[idx..<next], radix: 16) ?? 0)
                idx = next
            }
            if bytes.count == 16 { iv = Data(bytes) }
        } else {
            var seq = UInt64(sequence)
            for i in (0..<8).reversed() {
                iv[8 + i] = UInt8(seq & 0xFF)
                seq >>= 8
            }
        }
        let usable = data.count - data.count % 16
        guard usable >= 188 else { return nil }
        let input = Data(data.prefix(usable))
        var out = Data(count: usable + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            input.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(0),
                                keyBuf.baseAddress, key.count,
                                ivBuf.baseAddress,
                                inBuf.baseAddress, input.count,
                                outBuf.baseAddress, outBuf.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess, moved > 0 else { return nil }
        out.count = moved
        return out
    }

    struct MasterVariant { var url: URL; var bandwidth: Int; var codecs: String; var width = 0; var height = 0; var videoRange = ""; var audioGroup = "" }
    static func parseMaster(_ text: String, base: URL) -> [MasterVariant] {
        var out: [MasterVariant] = []
        var pending: (Int, String, Int, Int, String, String)? = nil
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                let attrs = parseAttrs(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                let res = (attrs["RESOLUTION"] ?? "").lowercased().split(separator: "x")
                // SUPPLEMENTAL-CODECS 并入：杜比视界常只声明在补充
                // codec（主 CODECS=hvc1），旧版只读 CODECS 时 union
                // 漏杜比、VIDEO-RANGE=PQ 判 HDR10 送 FS（审计残留）
                pending = (Int(attrs["BANDWIDTH"] ?? "") ?? 0,
                           (attrs["CODECS"] ?? "") + "," + (attrs["SUPPLEMENTAL-CODECS"] ?? ""),
                           res.count == 2 ? Int(res[0]) ?? 0 : 0,
                           res.count == 2 ? Int(res[1]) ?? 0 : 0,
                           (attrs["VIDEO-RANGE"] ?? "").uppercased(), attrs["AUDIO"] ?? "")
            } else if !line.isEmpty, !line.hasPrefix("#"), let p = pending,
                      let u = URL(string: line, relativeTo: base)?.absoluteURL {
                out.append(MasterVariant(url: u, bandwidth: p.0, codecs: p.1, width: p.2, height: p.3, videoRange: p.4, audioGroup: p.5))
                pending = nil
            }
        }
        return out
    }

    // P2-8 码率上限选档：设置 settings.remuxMaxBitrate（Mbps，0=不限最高画质）；
    // 取不超上限的最高档，全超取最低档（省流档真生效，不恒选最高）
    static func pickVariant(_ variants: [MasterVariant]) -> MasterVariant? {
        guard !variants.isEmpty else { return nil }
        let capMbps = UserDefaults.standard.double(forKey: "settings.remuxMaxBitrate")
        // 平局比 RESOLUTION 像素数，BANDWIDTH 缺失/相等不靠运气
        func better(_ a: MasterVariant, _ b: MasterVariant) -> Bool {
            a.bandwidth != b.bandwidth ? a.bandwidth < b.bandwidth
                : a.width * a.height < b.width * b.height
        }
        guard capMbps > 0 else { return variants.max(by: better) }
        let cap = Int(capMbps * 1_000_000)
        let under = variants.filter { $0.bandwidth <= cap }
        return under.max(by: better) ?? variants.min(by: better)
    }

    // HLS 总时长（预加载触发用，App/直连两路共用一份）：先取头 8KB 验
    // #EXTM3U，非清单（网盘 MP4/MKV 直链）立即 nil 不整拉 16MB 抢带宽；
    // master 整拉解析、按选档序逐档试 media 清单（最高档失效试次档）；
    // ENDLIST 或 PLAYLIST-TYPE:VOD 接受 EXTINF 求和，直播清单不报时长。
    static func hlsDuration(url: URL, headers: [String: String]) async -> Double? {
        guard let head = await fetchHead(url: url, headers: headers, limit: 8192),
              let headText = String(data: head, encoding: .utf8),
              headText.contains("#EXTM3U") else { return nil }
        guard let text0 = await fetchText(url: url, headers: headers),
              text0.contains("#EXTM3U") else { return nil }
        func sum(_ text: String) -> Double? {
            guard text.contains("#EXT-X-ENDLIST")
                    || text.contains("#EXT-X-PLAYLIST-TYPE:VOD") else { return nil }
            var total: Double = 0
            for rawLine in text.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("#EXTINF:") else { continue }
                if let v = Double(line.dropFirst("#EXTINF:".count).prefix { $0 != "," }) {
                    total += v
                }
            }
            return total > 0 ? total : nil
        }
        if text0.contains("#EXT-X-STREAM-INF") {
            let variants = parseMaster(text0, base: url)
            var ordered = variants.sorted {
                $0.bandwidth != $1.bandwidth ? $0.bandwidth > $1.bandwidth
                    : $0.width * $0.height > $1.width * $1.height
            }
            if let best = pickVariant(variants),
               let i = ordered.firstIndex(where: { $0.url == best.url }) {
                ordered.insert(ordered.remove(at: i), at: 0)
            }
            for v in ordered {
                if let media = await fetchText(url: v.url, headers: headers),
                   let d = sum(media) { return d }
            }
            return nil
        }
        return sum(text0)
    }

    // P2-8 音轨优选：多条 AUDIO rendition 不再盲取第一条——
    // DEFAULT=YES 优先，其次 AUTOSELECT=YES，再退第一条。
    // 面板逐轨可选需宿主透传 rendition 列表，属下一刀（见报告边界）。
    static func parseAudioRendition(_ text: String, base: URL, group: String = "") -> URL? {
        var first: URL?
        var autoSelect: URL?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#EXT-X-MEDIA:") else { continue }
            let attrs = parseAttrs(String(line.dropFirst("#EXT-X-MEDIA:".count)))
            guard attrs["TYPE"] == "AUDIO", group.isEmpty || attrs["GROUP-ID"] == group,
                  let uri = attrs["URI"], !uri.isEmpty,
                  let u = URL(string: uri, relativeTo: base)?.absoluteURL else { continue }
            if attrs["DEFAULT"] == "YES" { return u }
            if first == nil { first = u }
            if autoSelect == nil, attrs["AUTOSELECT"] == "YES" { autoSelect = u }
        }
        return autoSelect ?? first
    }

    static func parseAttrs(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = ""
        var value = ""
        var inQuotes = false
        var readingKey = true
        func flush() {
            let k = key.trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = value.trimmingCharacters(in: .whitespaces) }
            key = ""; value = ""; readingKey = true
        }
        for ch in s {
            if ch == "\"" { inQuotes.toggle(); continue }
            if ch == "," && !inQuotes { flush(); continue }
            if ch == "=" && readingKey { readingKey = false; continue }
            if readingKey { key.append(ch) } else { value.append(ch) }
        }
        flush()
        return out
    }

    // MARK: 魔数 / TS PMT

    enum Container {
        case ts, flv, mkv, avi, asf, mpegPS, mp4, unknown
        var label: String {
            switch self {
            case .ts: return "TS"
            case .flv: return "FLV"
            case .mkv: return "MKV"
            case .avi: return "AVI"
            case .asf: return "ASF"
            case .mpegPS: return "MPEG-PS"
            case .mp4: return "MP4"
            case .unknown: return "未知"
            }
        }
    }

    static func sniffContainer(_ d: Data) -> Container {
        let b = [UInt8](d.prefix(16))
        guard b.count >= 4 else { return .unknown }
        if b.count >= 12, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return .mp4 } // ftyp
        if b[0] == 0x46, b[1] == 0x4C, b[2] == 0x56 { return .flv }                              // FLV
        if b[0] == 0x1A, b[1] == 0x45, b[2] == 0xDF, b[3] == 0xA3 { return .mkv }                  // EBML
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x41, b[9] == 0x56, b[10] == 0x49 { return .avi }                              // RIFF....AVI
        if b.count >= 16, b[0] == 0x30, b[1] == 0x26, b[2] == 0xB2, b[3] == 0x75 { return .asf }   // ASF GUID
        if b[0] == 0x00, b[1] == 0x00, b[2] == 0x01, b[3] == 0xBA { return .mpegPS }              // pack header
        if isTS(d) { return .ts }
        return .unknown
    }

    static func isTS(_ d: Data) -> Bool {
        // 同步字节 0x47 每 188 字节重复；容忍前面少量伪装头时不认（防误判图片）
        guard d.count >= 189, d[d.startIndex] == 0x47 else { return false }
        let second = d.index(d.startIndex, offsetBy: 188)
        return d[second] == 0x47
    }

    // 解析 PAT→PMT 拿视频 stream_type：0x24=HEVC 0x1B=H.264 0x02=MPEG-2 0x10=MPEG-4 0x42=AVS
    static func tsVideoCodec(_ d: Data) -> String? {
        let bytes = [UInt8](d)
        var pmtPID: Int? = nil
        var i = 0
        while i + 188 <= bytes.count {
            defer { i += 188 }
            guard bytes[i] == 0x47 else { continue }
            let pusi = bytes[i + 1] & 0x40 != 0
            let pid = (Int(bytes[i + 1] & 0x1F) << 8) | Int(bytes[i + 2])
            let adaptation = (bytes[i + 3] >> 4) & 0x3
            var off = i + 4
            if adaptation == 2 || adaptation == 3 {
                off += 1 + Int(bytes[off])
            }
            guard off < i + 188, pusi else { continue }
            off += 1 + Int(bytes[off]) // pointer_field
            guard off + 3 <= i + 188 else { continue }
            let tableID = bytes[off]
            let sectionLen = (Int(bytes[off + 1] & 0x0F) << 8) | Int(bytes[off + 2])
            let sectionEnd = min(off + 3 + sectionLen, i + 188)
            if pid == 0, tableID == 0x00 {
                // PAT：节目表每项 4 字节，program_number!=0 的是 PMT PID
                var p = off + 8
                while p + 4 <= sectionEnd - 4 {
                    let program = (Int(bytes[p]) << 8) | Int(bytes[p + 1])
                    let ppid = (Int(bytes[p + 2] & 0x1F) << 8) | Int(bytes[p + 3])
                    if program != 0 { pmtPID = ppid }
                    p += 4
                }
            } else if let pmt = pmtPID, pid == pmt, tableID == 0x02 {
                guard off + 12 <= sectionEnd else { continue }
                let programInfoLen = (Int(bytes[off + 10] & 0x0F) << 8) | Int(bytes[off + 11])
                var p = off + 12 + programInfoLen
                while p + 5 <= sectionEnd - 4 {
                    let streamType = bytes[p]
                    let esInfoLen = (Int(bytes[p + 3] & 0x0F) << 8) | Int(bytes[p + 4])
                    switch streamType {
                    case 0x24, 0x27: return "hevc"
                    case 0x06:
                        // 私有流带 registration descriptor（tag 0x05）声明 HEVC/HVC1
                        var q = p + 5
                        let descEnd = min(p + 5 + esInfoLen, sectionEnd - 4)
                        while q + 2 <= descEnd {
                            let tag = bytes[q]; let dlen = Int(bytes[q + 1])
                            if tag == 0x05, q + 2 + min(dlen, 4) <= descEnd {
                                let reg = String(bytes: bytes[(q + 2)..<(q + 2 + min(dlen, 4))], encoding: .ascii) ?? ""
                                if reg == "HEVC" || reg == "HVC1" { return "hevc" }
                            }
                            q += 2 + dlen
                        }
                    case 0x1B: return "h264"
                    case 0x02, 0x01: return "mpeg2"
                    case 0x10: return "mpeg4"
                    case 0x42: return "avs"
                    case 0xD1: return "avs2"
                    default: break
                    }
                    p += 5 + esInfoLen
                }
                return nil
            }
        }
        return nil
    }

    static func isPlaylist(_ d: Data) -> Bool {
        guard let s = String(data: d.prefix(64), encoding: .utf8) else { return false }
        return s.contains("#EXTM3U")
    }

    // MARK: 网络（带头、限量、短超时）

    static func makeRequest(url: URL, headers: [String: String], range: String? = nil) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 10)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        return req
    }

    // P1-播13：取流错误带 statusCode/网络错误描述落诊断，403 与超时可区分；
    // 旧版失败一律回 nil，重试只能盲重试同 URL、令牌过期无从触发重新 resolve。
    struct FetchResult {
        var data: Data? = nil
        var statusCode: Int = 0        // HTTP 状态码，0=没拿到响应（网络层失败）
        var errorText: String = ""     // 网络错误描述（超时/DNS/断连等）
        var isExpiredLink: Bool { statusCode == 403 || statusCode == 410 }
        // 确定性拒绝不盲重试同 URL（403/410 过期、404 不存在、401 未授权）
        var isDefinitiveHTTPError: Bool { [401, 403, 404, 410].contains(statusCode) }
        var diagnostic: String {
            if statusCode > 0 {
                return isExpiredLink
                    ? "HTTP \(statusCode)（链接可能已过期）"
                    : "HTTP \(statusCode)"
            }
            return errorText.isEmpty ? "网络请求失败" : errorText
        }
    }

    static func fetchHead(url: URL, headers: [String: String], limit: Int,
                          byteRange: (Int64, Int64)? = nil) async -> Data? {
        await fetchHeadResult(url: url, headers: headers, limit: limit, byteRange: byteRange).data
    }

    static func fetchHeadResult(url: URL, headers: [String: String], limit: Int,
                                byteRange: (Int64, Int64)? = nil) async -> FetchResult {
        if let byteRange {
            // BYTERANGE 头：Range 请求 + 本地切片兜底（200 忽略 Range 时
            // SegmentFetcher 按 offset 丢弃、length 截断），不回退无 Range
            let cap = Int(min(Int64(limit), byteRange.1))
            switch await SegmentFetcher.fetch(url: url, headers: headers, cap: cap,
                                              byteRange: (byteRange.0, Int64(cap))) {
            case .ok(let data): return FetchResult(data: data)
            case .oversize: return FetchResult(errorText: "分片头超限")
            case .http(let code): return FetchResult(statusCode: code)
            case .failed(let msg): return FetchResult(errorText: msg)
            }
        }
        let req = makeRequest(url: url, headers: headers, range: "bytes=0-\(limit - 1)")
        let first = await HeadFetcher.fetch(request: req, limit: limit)
        if first.data != nil { return first }
        // 部分 CDN 拒 Range（403/416）：无 Range 重试，HeadFetcher 够 limit 即取消；
        // 两次都失败回第二次结果（状态码以无 Range 的为准）
        return await HeadFetcher.fetch(request: makeRequest(url: url, headers: headers), limit: limit)
    }

    // P1-播7 清单全量限长拉取：旧版 fetchHead 1MB 截断，长 VOD 清单丢尾部
    // 分片与 ENDLIST 且无检测（播到截断处当直播等新片/提前结束）。现整拉
    // 上限 16MB（约数万分片），超限/超时/HTTP 错误一律回 nil 报错，
    // 不把截断清单当完整清单解析。
    static func fetchText(url: URL, headers: [String: String]) async -> String? {
        await fetchTextResult(url: url, headers: headers).text
    }

    struct TextResult {
        var text: String? = nil
        var fetch = FetchResult()
    }

    static func fetchTextResult(url: URL, headers: [String: String]) async -> TextResult {
        switch await SegmentFetcher.fetch(url: url, headers: headers,
                                          cap: 16 * 1024 * 1024, deadline: 15) {
        case .ok(let data):
            return TextResult(text: String(data: data, encoding: .utf8),
                              fetch: FetchResult(data: data))
        case .oversize:
            return TextResult(fetch: FetchResult(errorText: "清单超过 16MB 上限"))
        case .http(let code):
            return TextResult(fetch: FetchResult(statusCode: code))
        case .failed(let msg):
            return TextResult(fetch: FetchResult(errorText: msg))
        }
    }

    // 小对象（AES key 等）限长拉取：旧版 URLSession.data 无上限，伪装大
    // 响应整块进内存。超 cap 回 nil，调用方按取不到处理。
    static func fetchData(url: URL, headers: [String: String],
                          cap: Int = 1_048_576) async -> Data? {
        await fetchDataResult(url: url, headers: headers, cap: cap).data
    }

    static func fetchDataResult(url: URL, headers: [String: String],
                                cap: Int = 1_048_576) async -> FetchResult {
        switch await SegmentFetcher.fetch(url: url, headers: headers,
                                          cap: cap, deadline: 15) {
        case .ok(let data): return FetchResult(data: data)
        case .oversize: return FetchResult(errorText: "响应超过上限 \(cap) 字节")
        case .http(let code): return FetchResult(statusCode: code)
        case .failed(let msg): return FetchResult(errorText: msg)
        }
    }

    // seek 门控预探（片A P0）：Range bytes=0-0 实测，206 且 Content-Range 总长可解析
    // 才算可 seek。200（忽略 Range）/总长 * /探不到一律顺序模式，不注册 seek 回调——
    // 注册了 FFmpeg 就跳尾部索引，跳不动 open_input 直接失败。Accept-Ranges 头不算数。
    struct RangeGate { var seekable = false; var totalLength: Int64 = -1 }
    static func probeRangeGate(url: URL, headers: [String: String]) async -> RangeGate {
        var req = makeRequest(url: url, headers: headers, range: "bytes=0-0")
        req.timeoutInterval = 6
        return await RangeGateFetcher.fetch(request: req)
    }
    // 门控判定纯函数（小样本可验）：206 + Content-Range "bytes 0-0/<total>" total>0
    static func rangeGate(status: Int, contentRange: String?) -> RangeGate {
        guard status == 206, let cr = contentRange,
              let totalPart = cr.split(separator: "/").last,
              let total = Int64(totalPart.trimmingCharacters(in: .whitespaces)),
              total > 0 else { return RangeGate() }
        return RangeGate(seekable: true, totalLength: total)
    }
}

// Range 门控预探：只看响应头即取消，服务器忽略 Range 回 200 也不整文件下载
private final class RangeGateFetcher: NSObject, URLSessionDataDelegate {
    private var cont: CheckedContinuation<StreamProbe.RangeGate, Never>?
    private var session: URLSession?
    private let lock = NSLock()
    static func fetch(request: URLRequest) async -> StreamProbe.RangeGate {
        let fetcher = RangeGateFetcher()
        return await withCheckedContinuation { cont in
            fetcher.cont = cont
            let session = URLSession(configuration: .ephemeral, delegate: fetcher, delegateQueue: nil)
            fetcher.session = session
            session.dataTask(with: request).resume()
            DispatchQueue.global().asyncAfter(deadline: .now() + 7) {
                fetcher.finish(StreamProbe.RangeGate())
            }
        }
    }
    private func finish(_ gate: StreamProbe.RangeGate) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        session?.invalidateAndCancel(); session = nil
        c?.resume(returning: gate)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
        if let http = response as? HTTPURLResponse {
            finish(StreamProbe.rangeGate(status: http.statusCode,
                                         contentRange: http.value(forHTTPHeaderField: "Content-Range")))
        } else {
            finish(StreamProbe.RangeGate())
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(StreamProbe.RangeGate())
    }
}

// 分片限量下载：Content-Length 或实收字节超 cap 立即取消报 oversize，
// 调用方改串行直取；HTTP>=400 报 http(状态码)（P1-播13 诊断/过期判定），
// 网络错报 failed(描述) 走重试。
private final class SegmentFetcher: NSObject, URLSessionDataDelegate {
    enum Result { case ok(Data), oversize, http(Int), failed(String) }
    private var data = Data()
    private let cap: Int
    private var discardRemaining: Int64 = 0
    private var rangeLength: Int64? = nil
    private var cont: CheckedContinuation<Result, Never>?
    private var session: URLSession?
    private let lock = NSLock()
    private init(cap: Int) { self.cap = cap }
    static func fetch(url: URL, headers: [String: String], cap: Int,
                      deadline: TimeInterval? = nil,
                      byteRange: (Int64, Int64)? = nil) async -> Result {
        let fetcher = SegmentFetcher(cap: cap)
        fetcher.rangeLength = byteRange?.1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
            fetcher.cont = cont
            if Task.isCancelled { fetcher.finish(.failed("已取消")); return }
            let session = URLSession(configuration: .ephemeral, delegate: fetcher, delegateQueue: nil)
            fetcher.session = session
            var req = StreamProbe.makeRequest(
                url: url, headers: headers,
                range: byteRange.map { "bytes=\($0.0)-\($0.0 + $0.1 - 1)" })
            req.timeoutInterval = 30
            session.dataTask(with: req).resume()
            // 总时限（清单/key 用）：timeoutInterval 只是无数据间隔，
            // 慢滴响应能挂远超预期；分片拉取不传 deadline，慢大片不误杀。
            if let deadline {
                DispatchQueue.global().asyncAfter(deadline: .now() + deadline) {
                    fetcher.finish(.failed("请求超时（\(Int(deadline))s）"))
                }
            }
            }
        } onCancel: {
            fetcher.finish(.failed("已取消"))
        }
    }
    private func finish(_ result: Result) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        session?.invalidateAndCancel(); session = nil
        c?.resume(returning: result)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            completionHandler(.cancel); finish(.http(http.statusCode)); return
        }
        // BYTERANGE 且服务器忽略 Range 回 200：本地丢 offset 前缀再截 length；
        // 206 已是切片不丢。rangeLength 在 fetch 时记，offset 从请求头回读
        if let rangeLength, let http = response as? HTTPURLResponse, http.statusCode == 200,
           let range = dataTask.originalRequest?.value(forHTTPHeaderField: "Range"),
           let start = range.dropFirst("bytes=".count).split(separator: "-").first,
           let off = Int64(start) {
            if off > 67_108_864 {
                completionHandler(.cancel)
                finish(.failed("服务器忽略 Range 且偏移过大"))
                return
            }
            lock.lock(); discardRemaining = off; lock.unlock()
            _ = rangeLength
        }
        if response.expectedContentLength > Int64(cap)
            && discardRemaining == 0 && rangeLength == nil {
            completionHandler(.cancel); finish(.oversize); return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        var chunk = chunk
        lock.lock()
        if discardRemaining > 0 {
            if Int64(chunk.count) <= discardRemaining {
                discardRemaining -= Int64(chunk.count)
                lock.unlock(); return
            }
            chunk = chunk.dropFirst(Int(discardRemaining))
            discardRemaining = 0
        }
        if let rangeLength {
            let remain = rangeLength - Int64(data.count)
            if remain <= 0 { lock.unlock(); dataTask.cancel(); finish(.ok(data)); return }
            if Int64(chunk.count) > remain { chunk = chunk.prefix(Int(remain)) }
        }
        data.append(chunk); let over = data.count > cap
        let full = rangeLength.map { Int64(data.count) >= $0 } ?? false
        let snapshot = data
        lock.unlock()
        if over { dataTask.cancel(); finish(.oversize) }
        else if full { dataTask.cancel(); finish(.ok(snapshot)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let result = data; lock.unlock()
        if let error {
            finish(.failed("网络错误 \((error as NSError).code) \(error.localizedDescription)"))
        } else if result.isEmpty {
            finish(.failed("响应为空"))
        } else {
            finish(.ok(result))
        }
    }
}

// 限量取头：delegate 分块收，够 limit 立即取消（服务器忽略 Range 也不整文件下载）
private final class HeadFetcher: NSObject, URLSessionDataDelegate {
    private var data = Data()
    private let limit: Int
    private var cont: CheckedContinuation<StreamProbe.FetchResult, Never>?
    private var session: URLSession?
    private let lock = NSLock()
    private var statusCode = 0
    private var errorText = ""

    private init(limit: Int) { self.limit = limit }

    static func fetch(request: URLRequest, limit: Int) async -> StreamProbe.FetchResult {
        let fetcher = HeadFetcher(limit: limit)
        return await withCheckedContinuation { cont in
            fetcher.cont = cont
            let session = URLSession(configuration: .ephemeral, delegate: fetcher, delegateQueue: nil)
            fetcher.session = session
            session.dataTask(with: request).resume()
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) {
                fetcher.finish()
            }
        }
    }

    private func finish() {
        lock.lock()
        let c = cont
        cont = nil
        let result = StreamProbe.FetchResult(
            data: data.isEmpty ? nil : Data(data.prefix(limit)),
            statusCode: statusCode, errorText: errorText)
        lock.unlock()
        session?.invalidateAndCancel()
        session = nil
        c?.resume(returning: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            lock.lock(); statusCode = http.statusCode; lock.unlock()
            if http.statusCode >= 400 {
                completionHandler(.cancel)
                finish()
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        data.append(chunk)
        let enough = data.count >= limit
        lock.unlock()
        if enough { finish() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, (error as NSError).code != NSURLErrorCancelled {
            lock.lock()
            if errorText.isEmpty {
                errorText = "网络错误 \((error as NSError).code) \(error.localizedDescription)"
            }
            lock.unlock()
        }
        finish()
    }
}

// MARK: - HLS 清单解析（预探与供字节共用）

struct HLSPlaylist {
    struct Segment {
        var url: URL; var duration: Double; var sequence: Int
        var keyMethod: String? = nil; var keyURI: String? = nil; var keyIV: String? = nil
        var discontinuity = false
        // 本片生效的 EXT-X-MAP（P1-播12：MAP 中途变更时供字节侧发新 init，
        // 旧版只记清单首个 mapURL，变更后新 period 分片配旧 init 花屏）
        var mapURL: URL? = nil
        // EXT-X-BYTERANGE 落片：offset/length（nil=整文件分片）
        var byteOffset: Int64? = nil
        var byteLength: Int64? = nil
        // 本片 MAP 的 BYTERANGE（EXT-X-MAP BYTERANGE 属性）
        var mapByteOffset: Int64? = nil
        var mapByteLength: Int64? = nil
    }
    var segments: [Segment] = []
    var mapURL: URL? = nil
    var keyMethod: String? = nil
    var keyURI: String? = nil
    var keyIV: String? = nil
    var mediaSequence = 0
    var hasByteRange = false
    var isEndList = false
    var targetDuration = 6.0

    static func parse(_ text: String, base: URL) -> HLSPlaylist {
        var pl = HLSPlaylist()
        var pendingDuration = 0.0
        var sequence: Int? = nil
        var curKeyMethod: String? = nil
        var curKeyURI: String? = nil
        var curKeyIV: String? = nil
        var curMapURL: URL? = nil
        var curMapRange: (Int64, Int64)? = nil
        var pendingRange: (Int64, Int64)? = nil
        var lastRangeEnd: Int64 = 0
        var pendingDiscontinuity = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                pl.mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
                sequence = pl.mediaSequence
            } else if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                pl.targetDuration = Double(line.dropFirst("#EXT-X-TARGETDURATION:".count)) ?? 6
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = StreamProbe.parseAttrs(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = attrs["URI"] {
                    curMapURL = URL(string: uri, relativeTo: base)?.absoluteURL
                    if pl.mapURL == nil { pl.mapURL = curMapURL }
                }
                curMapRange = attrs["BYTERANGE"].flatMap { Self.parseByteRange($0, defaultOffset: 0) }
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = StreamProbe.parseAttrs(String(line.dropFirst("#EXT-X-KEY:".count)))
                pl.keyMethod = attrs["METHOD"]
                pl.keyURI = attrs["URI"]
                pl.keyIV = attrs["IV"]
                curKeyMethod = attrs["METHOD"]; curKeyURI = attrs["URI"]; curKeyIV = attrs["IV"]
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pl.hasByteRange = true
                // length[@offset]，offset 省略=上一 BYTERANGE 分片末端（规范）
                pendingRange = Self.parseByteRange(
                    String(line.dropFirst("#EXT-X-BYTERANGE:".count)),
                    defaultOffset: lastRangeEnd)
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") {
                pendingDiscontinuity = true
            } else if line.hasPrefix("#EXTINF:") {
                let rest = line.dropFirst("#EXTINF:".count)
                pendingDuration = Double(rest.split(separator: ",").first ?? "") ?? 0
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                pl.isEndList = true
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let u = URL(string: line, relativeTo: base)?.absoluteURL {
                    let seq = sequence ?? pl.mediaSequence + pl.segments.count
                    pl.segments.append(Segment(url: u, duration: pendingDuration, sequence: seq,
                                               keyMethod: curKeyMethod, keyURI: curKeyURI, keyIV: curKeyIV,
                                               discontinuity: pendingDiscontinuity,
                                               mapURL: curMapURL,
                                               byteOffset: pendingRange?.0,
                                               byteLength: pendingRange?.1,
                                               mapByteOffset: curMapRange?.0,
                                               mapByteLength: curMapRange?.1))
                    if let r = pendingRange { lastRangeEnd = r.0 + r.1 }
                    pendingRange = nil
                    pendingDiscontinuity = false
                    sequence = seq + 1
                }
                pendingDuration = 0
            }
        }
        return pl
    }

    // "length[@offset]" → (offset, length)；非法回 nil（按整片拉，旧行为）
    static func parseByteRange(_ s: String, defaultOffset: Int64) -> (Int64, Int64)? {
        let parts = s.trimmingCharacters(in: .whitespaces).split(separator: "@")
        guard let len = parts.first.flatMap({ Int64($0) }), len > 0 else { return nil }
        let off = parts.count > 1 ? (Int64(parts[1]) ?? defaultOffset) : defaultOffset
        return (max(0, off), len)
    }
}

// MARK: - 供字节层（Swift 拉流，C 桥阻塞读）
//
// read_fn 契约：分片等待 ≤500ms 并查取消标志（头文件约定）。
// 供字节侧带背压：缓冲超上限暂停下载，不整集囤内存。

final class RemuxByteSource {
    private let cond = NSCondition()
    private var queue: [UInt8] = []
    private var head = 0
    private var eof = false
    private var ended = false   // feeder 已收尾；缓冲内回跳不清此标志防 read 挂死
    private var failed = false
    private(set) var cancelled = false
    // 直链（Emby/猫源文件）可 seek：MKV 的 cues、MP4 的 moov 常在文件尾，
    // avformat_open_input/find_stream_info 必须跳过去读索引。旧版 seek 恒回 -1
    // 却注册了 seek 回调，FFmpeg 以为可 seek、跳索引被拒 -> open_input 失败
    // （rc=-22 EINVAL 一类）。现直链走 HTTP Range 真 seek；HLS 不注册 seek
    // 回调走顺序模式，demuxer 不会去跳 SeekHead。
    // 显式 seek 门控标志：仅 Range 预探 206+总长可用才置 true 并注册 seek 回调，
    // 其余（HLS/200 忽略 Range/总长未知）顺序模式不注册（片A P0）
    var rangeSeekEnabled = false
    // 供字节 HTTP 诊断：源站 401/403/404 时读回调只能回错误码（rc=-1 一类），
    // 状态不带出来真机截图定位不了（Emby 双内核播不了实锤缺口）
    private var httpStatus = 0
    private var feederError = ""
    private var bytesServed: Int64 = 0
    var gateDiag = ""
    func noteHTTPStatus(_ code: Int) {
        cond.lock()
        httpStatus = code
        if code == 403 || code == 410 { sawExpiredLink = true }
        cond.unlock()
    }
    func noteFeederError(_ msg: String) { cond.lock(); if feederError.isEmpty { feederError = msg }; cond.unlock() }
    // P1-播13：403/410 过期嫌疑单独记账，宿主据此重新 resolve 取新链
    private var sawExpiredLink = false
    var expiredLink: Bool { cond.lock(); defer { cond.unlock() }; return sawExpiredLink }
    // P1-播12：discontinuity/MAP 变更计数进诊断，真机音画错位可定位
    private var discontinuityCount = 0
    private var mapChangeCount = 0
    func noteDiscontinuity() { cond.lock(); discontinuityCount += 1; cond.unlock() }
    func noteMapChange() { cond.lock(); mapChangeCount += 1; cond.unlock() }
    var lastHTTPStatus: Int { cond.lock(); defer { cond.unlock() }; return httpStatus }
    var totalServed: Int64 { cond.lock(); defer { cond.unlock() }; return bytesServed }
    // 已入队字节的绝对末端（下一字节偏移）：直链断流 Range 续拉的起点。
    // queueStart 随压实推进、head 随消费推进，但 queueStart+queue.count
    // 恒为已下载末端，续拉不重不漏；seek 跳出缓冲清队列后等于 restartOffset。
    var appendedEnd: Int64 {
        cond.lock(); defer { cond.unlock() }
        return queueStart + Int64(queue.count)
    }
    var knownTotalLength: Int64 { cond.lock(); defer { cond.unlock() }; return totalLength }
    var httpDiag: String { diagnostic }
    // open 失败诊断：阶段由 C 侧 err 带，源站状态/已供字节/门控/供字节错误在这里拼，
    // 真机截图一图定位（rc=-1 EPERM 旧文案什么都看不出）
    var diagnostic: String {
        cond.lock(); defer { cond.unlock() }
        var parts: [String] = []
        if httpStatus > 0 {
            parts.append(sawExpiredLink
                ? "源站 HTTP \(httpStatus)（链接可能已过期）"
                : "源站 HTTP \(httpStatus)")
        }
        if discontinuityCount > 0 { parts.append("discontinuity \(discontinuityCount) 次") }
        if mapChangeCount > 0 { parts.append("MAP 变更 \(mapChangeCount) 次") }
        parts.append("已供 \(bytesServed) 字节")
        if !gateDiag.isEmpty { parts.append(gateDiag) }
        if !feederError.isEmpty { parts.append(feederError) }
        if cancelled { parts.append("已取消") }
        return "（" + parts.joined(separator: "，") + "）"
    }
    // 供字节队列硬上限（分离音视频各一份）：append 阻塞背压，不无限囤内存（片A P0）
    static let maxBufferedBytes = 48 * 1024 * 1024
    private var queueStart: Int64 = 0   // queue[0] 的绝对文件偏移
    private var generation = 0          // seek 重启下载的代次，旧代字节丢弃
    private var totalLength: Int64 = -1

    var bufferedBytes: Int {
        cond.lock(); defer { cond.unlock() }
        return queue.count - head
    }
    var isCancelled: Bool {
        cond.lock(); defer { cond.unlock() }
        return cancelled
    }
    var currentGeneration: Int {
        cond.lock(); defer { cond.unlock() }
        return generation
    }
    // 当前代次下载应从哪个绝对偏移起（seek 后 feeder 重启 Range 用）
    var restartOffset: Int64 {
        cond.lock(); defer { cond.unlock() }
        return queueStart
    }

    func append(_ data: Data) { append(data, generation: nil) }
    func append(_ data: Data, generation gen: Int?) {
        // 有界队列：缓冲达上限时阻塞供字节侧（delegate/feeder 线程），read 消费后
        // broadcast 唤醒；取消/seek 代次变化立即放弃。分片入队防单个大分片冲破上限。
        var offset = 0
        while offset < data.count {
            cond.lock()
            while !cancelled && (gen == nil || gen == generation)
                    && queue.count - head >= Self.maxBufferedBytes {
                _ = cond.wait(until: Date().addingTimeInterval(0.5))
            }
            if cancelled || (gen != nil && gen != generation) {
                cond.unlock()
                return
            }
            let room = Self.maxBufferedBytes - (queue.count - head)
            let n = min(room, data.count - offset, 1_048_576)
            queue.append(contentsOf: data.dropFirst(offset).prefix(n))
            cond.broadcast()
            cond.unlock()
            offset += n
        }
    }
    func setTotalLength(_ n: Int64) {
        guard n > 0 else { return }
        cond.lock(); totalLength = n; cond.unlock()
    }
    func finish(failed: Bool = false) { finish(failed: failed, generation: nil) }
    func finish(failed: Bool = false, generation gen: Int?) {
        cond.lock()
        if gen == nil || gen == generation {
            eof = true
            ended = true
            self.failed = failed
            cond.broadcast()
        }
        cond.unlock()
    }
    // C seek_fn 入口：whence 0/1/2=SET/CUR/END，0x10000=AVSEEK_SIZE。
    // 成功回新位置；不支持回 -78（ENOSYS），不许回 -1 冒充（FFmpeg 读成 EPERM）。
    func seek(offset: Int64, whence: Int32) -> Int64 {
        cond.lock(); defer { cond.unlock() }
        if cancelled { return -78 }
        if whence == 0x10000 { return totalLength > 0 ? totalLength : -78 }
        let position = queueStart + Int64(head)
        let target: Int64
        switch whence {
        case 0: target = offset
        case 1: target = position + offset
        case 2:
            guard totalLength > 0 else { return -78 }
            target = totalLength + offset
        default: return -78
        }
        guard target >= 0 else { return -22 }
        if totalLength > 0 && target > totalLength { return -22 }
        let bufferedEnd = queueStart + Int64(queue.count)
        if target >= queueStart && target <= bufferedEnd {
            head = Int(target - queueStart)
            if target < bufferedEnd { eof = false; failed = false }
            cond.broadcast()
            return target
        }
        guard rangeSeekEnabled else { return -78 }
        // 跳出缓冲：清队列、代次+1，feeder 见代次变化取消旧下载、
        // 以 Range: bytes=target- 重启；read 在新字节到前阻塞等待
        queue.removeAll(keepingCapacity: true)
        head = 0
        queueStart = target
        eof = false
        ended = false
        failed = false
        generation += 1
        cond.broadcast()
        return target
    }
    func cancel() {
        cond.lock()
        cancelled = true
        cond.broadcast()
        cond.unlock()
    }
    // 供字节侧背压等待：缓冲降到上限以下或取消才继续下载
    func waitForDrain(limit: Int) async {
        while bufferedBytes > limit && !isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
    // C read_fn 入口：返回字节数，0=EOF，负=AVERROR 规范码。
    // 旧版取消/供字节失败回 -1，FFmpeg 读成 AVERROR(EPERM)，
    // 真机只看到 open_input rc=-1（Operation not permitted），根因全被盖住。
    // 取消=AVERROR_EXIT(-1414092869)，供字节失败=AVERROR(EIO)=-5。
    func read(into buf: UnsafeMutablePointer<UInt8>, size: Int32) -> Int32 {
        cond.lock()
        while queue.count - head == 0 && !eof && !ended && !cancelled {
            _ = cond.wait(until: Date().addingTimeInterval(0.5))
        }
        if cancelled { cond.unlock(); return -1414092869 }
        let available = queue.count - head
        if available == 0 {
            let wasFailed = failed
            cond.unlock()
            return wasFailed ? -5 : 0
        }
        let n = min(available, Int(size))
        queue.withUnsafeBufferPointer { src in
            buf.update(from: src.baseAddress!.advanced(by: head), count: n)
        }
        head += n
        bytesServed += Int64(n)
        // 压实阈值 8MB：旧版 1MB 触发 removeFirst，队列 48MB 时每读 1MB
        // memmove 约 47MB，泵包线程大半耗在搬字节。8MB 触发摊销降到约 5 倍。
        if head >= 8_388_608 {
            queue.removeFirst(head)
            queueStart += Int64(head)
            head = 0
        }
        cond.broadcast()   // 唤醒达上限阻塞中的 append（背压）
        cond.unlock()
        return Int32(n)
    }
}

private func remuxReadFn(_ opaque: UnsafeMutableRawPointer?,
                         _ buf: UnsafeMutablePointer<UInt8>?,
                         _ size: Int32) -> Int32 {
    guard let opaque, let buf else { return -22 } // AVERROR(EINVAL)，不回 -1 冒充 EPERM
    let source = Unmanaged<RemuxByteSource>.fromOpaque(opaque).takeUnretainedValue()
    return source.read(into: buf, size: size)
}
private func remuxSeekFn(_ opaque: UnsafeMutableRawPointer?,
                         _ offset: Int64, _ whence: Int32) -> Int64 {
    guard let opaque else { return -78 }
    let source = Unmanaged<RemuxByteSource>.fromOpaque(opaque).takeUnretainedValue()
    return source.seek(offset: offset, whence: whence)
}
private func remuxWriteFn(_ opaque: UnsafeMutableRawPointer?,
                          _ buf: UnsafePointer<UInt8>?,
                          _ size: Int32, _ isInit: Int32) {
    guard let opaque, let buf, size > 0 else { return }
    let session = Unmanaged<RemuxSession>.fromOpaque(opaque).takeUnretainedValue()
    session.ingest(Data(bytes: buf, count: Int(size)), isInit: isInit != 0)
}

// HLS / 直链供字节任务
enum RemuxFeeder {
    static func feed(source: RemuxByteSource, url: URL, headers: [String: String],
                     probe: StreamProbeResult) async {
        if probe.isHLS {
            await feedHLS(source: source, playlistURL: probe.mediaPlaylistURL ?? url, headers: headers)
        } else {
            await feedDirect(source: source, url: url, headers: headers)
        }
    }

    private static func feedDirect(source: RemuxByteSource, url: URL, headers: [String: String]) async {
        // seek 重启循环：demuxer 跳出缓冲时 source 代次+1 并记 restartOffset，
        // 旧下载被 DirectStreamer 察觉代次变化后取消，这里以 Range 续拉
        var offset: Int64 = 0
        while !source.isCancelled {
            let gen = source.currentGeneration
            var resumeOffset = offset
            var ok = false
            // P1-播1：瞬时断流不整集判死。失败后按已入队字节末端 Range 续拉
            // 最多 3 次（退避 1/2/4s，覆盖飞行模式 5 秒量级瞬断）；零字节失败
            // 同路（resumeOffset=起点）。HTTP>=400 是确定性拒绝（令牌过期/不存在）
            // 不盲重试；续拉期间 read 仍阻塞等，不回错误码。服务器忽略 Range
            // 回 200 时 DirectStreamer 按 startOffset 丢弃前缀（既有逻辑）。
            for attempt in 0...3 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(1 << (attempt - 1)) * 1_000_000_000)
                    if source.isCancelled || source.currentGeneration != gen { break }
                    resumeOffset = max(offset, source.appendedEnd)
                }
                // 已收满总长却以网络错误收尾：字节齐了按完成算，不再续拉
                // （续拉 bytes=<total>- 只会吃 416 把好集判死）
                let total = source.knownTotalLength
                if total > 0 && resumeOffset >= total { ok = true; break }
                let req = StreamProbe.makeRequest(url: url, headers: headers,
                                                  range: resumeOffset > 0 ? "bytes=\(resumeOffset)-" : nil)
                // 清上一轮状态：重试判定只认本轮响应，不被旧 403 误杀
                source.noteHTTPStatus(0)
                ok = await DirectStreamer.stream(request: req, source: source,
                                                 generation: gen, startOffset: resumeOffset)
                if ok || source.isCancelled || source.currentGeneration != gen { break }
                if source.lastHTTPStatus >= 400 { break }
            }
            if source.currentGeneration != gen {
                offset = source.restartOffset
                continue
            }
            if source.isCancelled { return }
            source.finish(failed: !ok, generation: gen)
            return
        }
    }

    private static func feedHLS(source: RemuxByteSource, playlistURL: URL, headers: [String: String]) async {
        var sentSequences = Set<Int>()
        var minSequence: Int? = nil
        // P1-播12：已发 init 的 MAP 地址；分片 MAP 与之不同即变更，
        // 按序消费侧在该片前补发新 init（旧版 sentMap 一次性，变更被吞）
        var sentMapKey: String? = nil
        var keyCache: [String: Data] = [:]
        var firstLoad = true
        // P1-9 直播清单刷新退避：连续无新分片的轮次计数（空窗退避用）
        var emptyRounds = 0
        while !source.isCancelled {
            // P1-播1：清单一次瞬时失败不整集判死，退避 1/2/4s 重试
            // （直播刷新轮同样适用，网络恢复后下一轮自然续上已发序列之后）
            var fetchedText: String? = nil
            var lastFetch = StreamProbe.FetchResult()
            for attempt in 0...3 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(1 << (attempt - 1)) * 1_000_000_000)
                    if source.isCancelled { return }
                }
                let r = await StreamProbe.fetchTextResult(url: playlistURL, headers: headers)
                fetchedText = r.text
                lastFetch = r.fetch
                if fetchedText != nil { break }
                // P1-播13：403/410/404/401 确定性拒绝不盲重试同 URL，
                // 带状态码落诊断，宿主据 expiredLink 重新 resolve
                if lastFetch.isDefinitiveHTTPError { break }
            }
            guard let text = fetchedText else {
                if lastFetch.statusCode > 0 { source.noteHTTPStatus(lastFetch.statusCode) }
                source.noteFeederError("清单拉取失败：\(lastFetch.diagnostic)")
                source.finish(failed: true); return
            }
            // 供字节途中清单变 master（重定向档位）：解析最高档再拉
            if text.contains("#EXT-X-STREAM-INF") {
                let variants = StreamProbe.parseMaster(text, base: playlistURL)
                if let best = StreamProbe.pickVariant(variants) {
                    await feedHLS(source: source, playlistURL: best.url, headers: headers)
                    return
                }
                source.finish(failed: true); return
            }
            let pl = HLSPlaylist.parse(text, base: playlistURL)
            if let method = pl.keyMethod, method != "NONE", method != "AES-128" {
                source.noteFeederError("清单加密方式 \(method) 不支持")
                source.finish(failed: true); return
            }
            var segments = pl.segments
            if firstLoad && !pl.isEndList && segments.count > 3 {
                // 直播从近直播边缘起；记下限防旧片下一轮补发到新片后倒序
                segments = Array(segments.suffix(3))
                minSequence = segments.first?.sequence
            }
            firstLoad = false
            if let floor = minSequence {
                segments = segments.filter { $0.sequence >= floor }
            }
            // 并行预下载窗口（预缓冲改造）：旧版逐片串行 fetch，RTT 全串行，
            // 产出追不上播放贴边缘卡。现最多 4 路并发下载、严格按序 append
            // 供字节（demuxer 顺序不变）；解密仍在按序消费侧做（keyCache 单线程）。
            // 内存有界：窗口 4 片 + 字节队列 48MB 硬上限；队列超 24MB 不再
            // 新开下载（已在飞的最多 3 片额外持有），append 背压兜底。
            let pendingSegs = segments.filter { !sentSequences.contains($0.sequence) }
            var nextLaunch = 0
            var nextAppend = 0
            var inFlight: [Int: Task<SegmentFetch, Never>] = [:]
            while nextAppend < pendingSegs.count {
                if source.isCancelled {
                    inFlight.values.forEach { $0.cancel() }
                    return
                }
                let nextBytes = nextLaunch < pendingSegs.count
                    ? (pendingSegs[nextLaunch].byteLength ?? 0) : 0
                let maxInFlight = nextBytes > 16_777_216 ? 1 : (nextBytes > 8_388_608 ? 2 : 4)
                while inFlight.count < maxInFlight && nextLaunch < pendingSegs.count
                        && (inFlight.isEmpty || source.bufferedBytes < 25_165_824) {
                    let seg = pendingSegs[nextLaunch]
                    let idx = nextLaunch
                    inFlight[idx] = Task { await fetchWithRetry(url: seg.url, headers: headers, byteRange: seg.byteLength.map { (seg.byteOffset ?? 0, $0) }) }
                    nextLaunch += 1
                }
                guard let task = inFlight[nextAppend] else {
                    // 队列满且最早片未开下：等消费降下来再开，不空转
                    await source.waitForDrain(limit: 16_777_216)
                    continue
                }
                let seg = pendingSegs[nextAppend]
                let fetched = await task.value
                inFlight[nextAppend] = nil
                nextAppend += 1
                if case .failed(let f) = fetched {
                    inFlight.values.forEach { $0.cancel() }
                    if f.statusCode > 0 { source.noteHTTPStatus(f.statusCode) }
                    source.noteFeederError("分片拉取失败：\(f.diagnostic)")
                    source.finish(failed: true); return
                }
                // P1-播12 discontinuity：时间戳重置由 C 桥单调化平移接住
                // （MRDemuxer write_packet：回退整流平移、前跳大间隔压缩），
                // 供字节侧记账进诊断；首片前的 discontinuity 不算变更
                if seg.discontinuity && !sentSequences.isEmpty {
                    source.noteDiscontinuity()
                }
                // P1-播12 MAP 变更：在本片字节前补发新 init。边界：编码
                // 参数真变（分辨率/codec）时 mov demuxer 未必认中途新
                // moov，失败走泵包诊断/回退链，真机待验。
                let mapKey = seg.mapURL.map { "\($0.absoluteString)|\(seg.mapByteOffset ?? 0)|\(seg.mapByteLength ?? 0)" }
                if let mapURL = seg.mapURL, mapKey != sentMapKey {
                    let isChange = sentMapKey != nil
                    let mapRange: (Int64, Int64)? = seg.mapByteLength.map { (seg.mapByteOffset ?? 0, $0) }
                    switch await fetchWithRetry(url: mapURL, headers: headers, byteRange: mapRange) {
                    case .data(let data):
                        source.append(data)
                    case .oversize:
                        // P1-播7 init 段超限同样流式，不整块进内存
                        guard await streamOversize(url: mapURL, headers: headers,
                                                   source: source, key: nil,
                                                   ivHex: nil, sequence: 0,
                                                   byteRange: mapRange) else {
                            inFlight.values.forEach { $0.cancel() }
                            source.finish(failed: true); return
                        }
                    case .failed(let f):
                        inFlight.values.forEach { $0.cancel() }
                        if f.statusCode > 0 { source.noteHTTPStatus(f.statusCode) }
                        source.noteFeederError("init(MAP) 拉取失败：\(f.diagnostic)")
                        source.finish(failed: true); return
                    }
                    sentMapKey = mapKey
                    if isChange { source.noteMapChange() }
                }
                // AES key 先解析（整片/流式两路共用），取不到判失败不喂密文
                let (keyNeeded, segKey, keyFetch) = await segmentKey(seg, playlistURL: playlistURL,
                                                                     headers: headers,
                                                                     keyCache: &keyCache)
                if keyNeeded, segKey?.count != 16 {
                    inFlight.values.forEach { $0.cancel() }
                    if let keyFetch {
                        if keyFetch.statusCode > 0 { source.noteHTTPStatus(keyFetch.statusCode) }
                        source.noteFeederError("AES key 拉取失败：\(keyFetch.diagnostic)")
                    } else {
                        source.noteFeederError("AES key 无效（非 16 字节）")
                    }
                    source.finish(failed: true); return
                }
                switch fetched {
                case .failed(_):
                    break // 上面已判失败返回，此处不可达（穷尽 switch 占位）
                case .data(var data):
                    if keyNeeded, let segKey {
                        guard let plain = aes128Decrypt(data, key: segKey,
                                                        ivHex: seg.keyIV,
                                                        sequence: seg.sequence) else {
                            inFlight.values.forEach { $0.cancel() }
                            source.finish(failed: true); return
                        }
                        data = plain
                    }
                    source.append(data)
                case .oversize:
                    // P1-播7 按序消费侧串行流式供字节（在飞的后片仍并行
                    // 下载、各自 ≤64MB，内存有界；本片不整块持有）
                    guard await streamOversize(url: seg.url, headers: headers,
                                               source: source,
                                               key: keyNeeded ? segKey : nil,
                                               ivHex: seg.keyIV,
                                               sequence: seg.sequence,
                                               byteRange: seg.byteLength.map { (seg.byteOffset ?? 0, $0) }) else {
                        inFlight.values.forEach { $0.cancel() }
                        source.finish(failed: true); return
                    }
                }
                sentSequences.insert(seg.sequence)
            }
            if pl.isEndList {
                source.finish()
                return
            }
            // P1-9 直播刷新间隔按 targetDuration 定档（旧版恒 2 秒：
            // 10 秒分片白拉 4 次、1 秒分片又跟不上）：有新片睡
            // target/2 钳 1...4 秒；连续空窗逐轮翻倍退避，封顶
            // targetDuration 钳 2...8 秒，新片最迟一个分片周期内发现
            if pendingSegs.isEmpty { emptyRounds += 1 } else { emptyRounds = 0 }
            let base = min(max(pl.targetDuration / 2, 1), 4)
            let cap = min(max(pl.targetDuration, 2), 8)
            let interval = emptyRounds == 0 ? base
                : min(base * Double(1 << min(emptyRounds, 3)), cap)
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    // 单片字节上限：4 路并发整片入内存，单片无界则字节层面无界
    // （异常大分片/伪装整文件可冲爆内存）。
    static let maxSegmentBytes = 64 * 1024 * 1024

    // P1-播7 超限分片不再串行整片直取（旧路 fetchData 无上限整块进内存），
    // 只回 oversize 标记，由按序消费侧 streamOversize 分块流式供字节
    // （并行任务里直接流式会与前片 append 交错乱序，故必须消费侧串行流）。
    enum SegmentFetch {
        case data(Data)
        case oversize
        case failed(StreamProbe.FetchResult)   // P1-播13 带状态码/错误描述
    }

    private static func fetchWithRetry(url: URL, headers: [String: String],
                                       byteRange: (Int64, Int64)? = nil) async -> SegmentFetch {
        // P1-播1：旧版 3 次×0.5s 间隔，飞行模式 5 秒内就判死整集；
        // 改退避 1/2/4s 共 4 次尝试，瞬断恢复后分片续上下一片不跳集。
        // P1-播13：403/410/404/401 确定性拒绝不盲重试同 URL，立即带码回。
        var last = StreamProbe.FetchResult(errorText: "分片拉取失败")
        for attempt in 0...3 {
            if Task.isCancelled { return .failed(last) }
            switch await SegmentFetcher.fetch(url: url, headers: headers, cap: maxSegmentBytes, byteRange: byteRange) {
            case .ok(let data): return .data(data)
            case .oversize: return .oversize
            case .http(let code):
                last = StreamProbe.FetchResult(statusCode: code)
                if last.isDefinitiveHTTPError { return .failed(last) }
            case .failed(let msg):
                last = StreamProbe.FetchResult(errorText: msg)
            }
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000)
            }
        }
        return .failed(last)
    }

    // 超限分片流式供字节：delegate 分块 append（队列 48MB 背压同直链路），
    // AES-128 走 CCCryptor 流式解密不整片持有。已有字节进 demuxer 后失败
    // 不能重试（重复喂必坏），只零字节失败退避重试。
    private static func streamOversize(url: URL, headers: [String: String],
                                       source: RemuxByteSource,
                                       key: Data?, ivHex: String?,
                                       sequence: Int,
                                       byteRange: (Int64, Int64)? = nil) async -> Bool {
        for attempt in 0...3 {
            if source.isCancelled { return false }
            var decryptor: AESStreamDecryptor? = nil
            if let key {
                decryptor = AESStreamDecryptor(key: key,
                                               iv: aesIV(ivHex: ivHex, sequence: sequence))
                if decryptor == nil { return false }
            }
            let result = await SegmentStreamer.stream(url: url, headers: headers, byteRange: byteRange) { chunk in
                if source.isCancelled { return false }
                if let decryptor {
                    guard let plain = decryptor.update(chunk) else { return false }
                    if !plain.isEmpty { source.append(plain) }
                } else {
                    source.append(chunk)
                }
                return true
            }
            if result.ok {
                if let decryptor {
                    guard let tail = decryptor.finalize() else { return false }
                    if !tail.isEmpty { source.append(tail) }
                }
                return true
            }
            // P1-播13 超限流式失败同样带码落诊断；403/410/404/401 不盲重试
            if result.statusCode > 0 { source.noteHTTPStatus(result.statusCode) }
            if !result.errorText.isEmpty {
                source.noteFeederError("超限分片流式失败：\(result.errorText)")
            } else if result.statusCode >= 400 {
                source.noteFeederError("超限分片流式失败：HTTP \(result.statusCode)")
            }
            if result.delivered > 0 || source.isCancelled { return false }
            if [401, 403, 404, 410].contains(result.statusCode) { return false }
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000)
            }
        }
        return false
    }

    // 分片 AES key 解析（整片路与流式路共用）：needed=true 但 key=nil/非
    // 16 字节即取不到，调用方判失败不喂密文。
    private static func segmentKey(_ seg: HLSPlaylist.Segment, playlistURL: URL,
                                   headers: [String: String],
                                   keyCache: inout [String: Data])
        async -> (needed: Bool, key: Data?, fetch: StreamProbe.FetchResult?) {
        guard seg.keyMethod == "AES-128" else { return (false, nil, nil) }
        guard let keyURI = seg.keyURI,
              let keyURL = URL(string: keyURI, relativeTo: playlistURL)?.absoluteURL else {
            return (true, nil, StreamProbe.FetchResult(errorText: "key URI 无效"))
        }
        if let cached = keyCache[keyURI] { return (true, cached, nil) }
        // key 与分片同退避重试：瞬断时 key 一次失败同样不整集判死
        switch await fetchWithRetry(url: keyURL, headers: headers) {
        case .data(let key):
            keyCache[keyURI] = key
            return (true, key, nil)
        case .failed(let f):
            return (true, nil, f)
        case .oversize:
            return (true, nil, StreamProbe.FetchResult(errorText: "key 响应超限"))
        }
    }

    static func aesIV(ivHex: String?, sequence: Int) -> Data {
        var iv = Data(count: 16)
        if let ivHex {
            let hex = ivHex.hasPrefix("0x") || ivHex.hasPrefix("0X") ? String(ivHex.dropFirst(2)) : ivHex
            var bytes: [UInt8] = []
            var idx = hex.startIndex
            while idx < hex.endIndex {
                let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
                bytes.append(UInt8(hex[idx..<next], radix: 16) ?? 0)
                idx = next
            }
            if bytes.count == 16 { iv = Data(bytes) }
        } else {
            // 无 IV 属性：媒体序列号大端填 16 字节（HLS 规范）
            var seq = UInt64(sequence)
            for i in (0..<8).reversed() {
                iv[8 + i] = UInt8(seq & 0xFF)
                seq >>= 8
            }
        }
        return iv
    }

    private static func aes128Decrypt(_ data: Data, key: Data, ivHex: String?, sequence: Int) -> Data? {
        let iv = aesIV(ivHex: ivHex, sequence: sequence)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBuf.baseAddress, key.count,
                                ivBuf.baseAddress,
                                inBuf.baseAddress, data.count,
                                outBuf.baseAddress, outBuf.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = moved
        return out
    }
}

// P1-播7 超限分片流式下载：delegate 分块交给 handler（append 背压阻塞
// delegate 队列即 TCP 背压），不整片持有。handler 回 false 立即取消。
// delivered=已交 handler 字节数，调用方据此判能否重试（>0 已喂 demuxer）。
private final class SegmentStreamer: NSObject, URLSessionDataDelegate {
    private let handler: (Data) -> Bool
    private var cont: CheckedContinuation<(ok: Bool, delivered: Int, statusCode: Int, errorText: String), Never>?
    private var session: URLSession?
    private var delivered = 0
    private var statusCode = 0
    private var errorText = ""
    private var discardRemaining: Int64 = 0
    private var rangeLength: Int64? = nil
    private let lock = NSLock()

    private init(handler: @escaping (Data) -> Bool) { self.handler = handler }

    static func stream(url: URL, headers: [String: String],
                       byteRange: (Int64, Int64)? = nil,
                       handler: @escaping (Data) -> Bool)
        async -> (ok: Bool, delivered: Int, statusCode: Int, errorText: String) {
        let streamer = SegmentStreamer(handler: handler)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
            streamer.cont = cont
            if Task.isCancelled { streamer.finish(ok: false); return }
            let session = URLSession(configuration: .ephemeral, delegate: streamer, delegateQueue: nil)
            streamer.session = session
            var req = StreamProbe.makeRequest(
                url: url, headers: headers,
                range: byteRange.map { "bytes=\($0.0)-\($0.0 + $0.1 - 1)" })
            streamer.rangeLength = byteRange?.1
            req.timeoutInterval = 30 // 无数据间隔上限，总时长不限（大片慢拉合法）
            session.dataTask(with: req).resume()
            }
        } onCancel: {
            streamer.finish(ok: false)
        }
    }

    private func finish(ok: Bool) {
        lock.lock()
        let c = cont; cont = nil
        let d = delivered
        let code = statusCode
        let err = errorText
        lock.unlock()
        session?.invalidateAndCancel(); session = nil
        c?.resume(returning: (ok: ok, delivered: d, statusCode: code, errorText: err))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            lock.lock(); statusCode = http.statusCode; lock.unlock()
            if http.statusCode >= 400 {
                completionHandler(.cancel); finish(ok: false); return
            }
            if rangeLength != nil, http.statusCode == 200,
               let range = dataTask.originalRequest?.value(forHTTPHeaderField: "Range"),
               let start = range.dropFirst("bytes=".count).split(separator: "-").first,
               let off = Int64(start) {
                if off > 67_108_864 {
                    lock.lock(); errorText = "服务器忽略 Range 且偏移过大"; lock.unlock()
                    completionHandler(.cancel); finish(ok: false); return
                }
                lock.lock(); discardRemaining = off; lock.unlock()
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        var chunk = chunk
        lock.lock()
        if discardRemaining > 0 {
            if Int64(chunk.count) <= discardRemaining {
                discardRemaining -= Int64(chunk.count)
                lock.unlock(); return
            }
            chunk = chunk.dropFirst(Int(discardRemaining))
            discardRemaining = 0
        }
        if let rangeLength {
            let remain = rangeLength - Int64(delivered)
            if remain <= 0 { lock.unlock(); dataTask.cancel(); finish(ok: true); return }
            if Int64(chunk.count) > remain { chunk = chunk.prefix(Int(remain)) }
        }
        delivered += chunk.count
        let full = rangeLength.map { Int64(delivered) >= $0 } ?? false
        lock.unlock()
        if !handler(chunk) {
            dataTask.cancel()
            finish(ok: false)
        } else if full {
            dataTask.cancel()
            finish(ok: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, (error as NSError).code != NSURLErrorCancelled {
            lock.lock()
            if errorText.isEmpty {
                errorText = "网络错误 \((error as NSError).code) \(error.localizedDescription)"
            }
            lock.unlock()
        }
        lock.lock(); let d = delivered; lock.unlock()
        finish(ok: error == nil && d > 0)
    }
}

// P1-播7 AES-128-CBC 流式解密（PKCS7）：CCCryptor 分块 update，finalize
// 验填充。只在 SegmentStreamer delegate 队列串行调用，无并发。
private final class AESStreamDecryptor {
    private var cryptor: CCCryptorRef?

    init?(key: Data, iv: Data) {
        var c: CCCryptorRef?
        let status = key.withUnsafeBytes { k in
            iv.withUnsafeBytes { v in
                CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, v.baseAddress, &c)
            }
        }
        guard status == kCCSuccess, let c else { return nil }
        cryptor = c
    }

    deinit { if let cryptor { CCCryptorRelease(cryptor) } }

    func update(_ data: Data) -> Data? {
        guard let cryptor else { return nil }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in
                CCCryptorUpdate(cryptor, i.baseAddress, data.count,
                                o.baseAddress, o.count, &moved)
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = moved
        return out
    }

    func finalize() -> Data? {
        guard let cryptor else { return nil }
        var out = Data(count: kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            CCCryptorFinal(cryptor, o.baseAddress, o.count, &moved)
        }
        guard status == kCCSuccess else { return nil }
        out.count = moved
        return out
    }
}

// 直链流式供字节：delegate 分块 append，缓冲超限 suspend 任务背压，取消即停
private final class DirectStreamer: NSObject, URLSessionDataDelegate {
    private let source: RemuxByteSource
    private let generation: Int
    private let startOffset: Int64
    private var discardRemaining: Int64 = 0   // 服务器忽略 Range 回 200 时丢弃前缀
    private var cont: CheckedContinuation<Bool, Never>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var sawError = false
    private let lock = NSLock()

    private init(source: RemuxByteSource, generation: Int, startOffset: Int64) {
        self.source = source
        self.generation = generation
        self.startOffset = startOffset
    }

    static func stream(request: URLRequest, source: RemuxByteSource,
                       generation: Int, startOffset: Int64) async -> Bool {
        let streamer = DirectStreamer(source: source, generation: generation, startOffset: startOffset)
        return await withCheckedContinuation { cont in
            streamer.cont = cont
            let session = URLSession(configuration: .ephemeral, delegate: streamer, delegateQueue: nil)
            streamer.session = session
            let task = session.dataTask(with: request)
            streamer.task = task
            task.resume()
            streamer.watchCancel()
        }
    }

    private func watchCancel() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            if self.source.isCancelled || self.source.currentGeneration != self.generation {
                self.finish(ok: false)
            } else if self.cont != nil {
                self.watchCancel()
            }
        }
    }

    private func finish(ok: Bool) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        session = nil
        task = nil
        c?.resume(returning: ok && !sawError)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            source.noteHTTPStatus(http.statusCode)
            if http.statusCode >= 400 {
                sawError = true
                source.noteFeederError(http.statusCode == 403 || http.statusCode == 410
                    ? "直链 HTTP \(http.statusCode)（链接可能已过期）"
                    : "直链 HTTP \(http.statusCode)")
                completionHandler(.cancel)
                finish(ok: false)
                return
            }
            // 总长供 AVSEEK_SIZE/SEEK_END：Content-Range 尾数优先
            if let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let total = cr.split(separator: "/").last, let n = Int64(total) {
                source.setTotalLength(n)
            } else if http.expectedContentLength > 0 {
                source.setTotalLength(http.statusCode == 206
                    ? startOffset + http.expectedContentLength
                    : http.expectedContentLength)
            }
            if startOffset > 67_108_864 && http.statusCode == 200 {
                sawError = true
                source.noteFeederError("服务器忽略 Range 且 seek 偏移过大")
                completionHandler(.cancel); finish(ok: false); return
            }
            if startOffset > 0 && http.statusCode == 200 {
                discardRemaining = startOffset
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        var chunk = chunk
        if discardRemaining > 0 {
            if Int64(chunk.count) <= discardRemaining {
                discardRemaining -= Int64(chunk.count)
                return
            }
            chunk = chunk.dropFirst(Int(discardRemaining))
            discardRemaining = 0
        }
        source.append(chunk, generation: generation)
        if source.bufferedBytes > 41_943_040 {
            dataTask.suspend()
            DispatchQueue.global().async { [weak self] in
                while let self, self.source.bufferedBytes > 25_165_824, !self.source.isCancelled {
                    Thread.sleep(forTimeInterval: 0.25)
                }
                dataTask.resume()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, (error as NSError).code != NSURLErrorCancelled {
            sawError = true
            source.noteFeederError("供字节网络错误 \((error as NSError).code) \(error.localizedDescription)")
        }
        finish(ok: error == nil)
    }
}

// MARK: - 重封装会话（mr_open/mr_pump + 本地 HLS 服务）
//
// fMP4 分片落临时文件（整集不囤内存），本地 HTTP 服务出 EVENT 清单喂 AVPlayer：
// init.mp4（ftyp+moov）+ segN.m4s（moof+mdat），分片时长从 moof 的 trun 实算。

final class RemuxSession {
    enum SessionError: Error, LocalizedError {
        case openFailed(String)
        case pumpFailed(String)
        case unsupportedCodec(String)
        case timeout
        case serverFailed
        var errorDescription: String? {
            switch self {
            case .openFailed(let m): return "重封装打开失败：\(m)"
            case .pumpFailed(let m): return "重封装泵包失败：\(m)"
            case .unsupportedCodec(let c): return "重封装不支持的视频编码：\(c)"
            case .timeout: return "重封装首帧超时"
            case .serverFailed: return "本地播放服务启动失败"
            }
        }
    }

    private let url: URL
    private let headers: [String: String]
    private let audioURL: URL?
    private let audioHeaders: [String: String]
    private let probe: StreamProbeResult
    private let audioProbe: StreamProbeResult?
    private let isLive: Bool
    // 起播预缓冲门槛（秒产出）：旧版 init+首片就交播放器，贴产出边缘零缓冲，
    // 源一抖就卡。点播攒够再起播；直播不适用（边缘即实时，攒了只增延迟）。
    private let prerollSeconds: Double
    var onPrerollProgress: ((Double, Double) -> Void)? = nil

    private var videoSource: RemuxByteSource?
    private var audioSource: RemuxByteSource?
    private var feedTasks: [Task<Void, Never>] = []
    private var listener: NWListener?
    private(set) var playlistURL: URL?
    private(set) var infoText = ""
    private(set) var duration: Double = 0
    // 宿主已知总时长（Emby runtime/直链探得）：demuxer 与探针都
    // 探不到时固定进度分母用。视图每次渲染写入、stateProvider
    // 实时读（类引用），宿主晚到值不被 onAppear 捕获的旧闭包吞掉。
    private var _hostKnownTotalDuration: Double = 0
    var hostKnownTotalDuration: Double {
        get { lock.lock(); defer { lock.unlock() }; return _hostKnownTotalDuration }
        set { lock.lock(); _hostKnownTotalDuration = newValue; lock.unlock() }
    }
    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    private var writeFailed = false
    var pumpFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return writeFailed || (pumpDone && pumpResult < 0 && !stopped)
    }
    var producedDuration: Double {
        lock.lock(); defer { lock.unlock() }
        return segmentDurations.reduce(0, +)
    }

    private let lock = NSLock()
    private var mrSession: OpaquePointer?
    private var stopped = false
    private var pumpDone = false
    private var pumpResult: Int32 = 0
    private var pumpDiag = ""
    // 泵包/中途失败完整诊断：C 侧阶段/codec/pts/dts/包数/产出 + Swift 分片数/时长
    // + 源站供字节诊断，真机截图一图定位（旧版中途只显「重封装供流中断」）
    var pumpFailureText: String {
        lock.lock()
        let diag = pumpDiag
        let rc = pumpResult
        let segs = segmentDurations.count
        let produced = segmentDurations.reduce(0, +)
        let info = infoText
        lock.unlock()
        var parts = ["重封装供流中断"]
        if !diag.isEmpty { parts.append(diag) }
        else if rc != 0 { parts.append("rc=\(rc)") }
        if !info.isEmpty { parts.append(info) }
        parts.append("已产出分片 \(segs) 个/\(String(format: "%.1f", produced))s")
        if let videoSource { parts.append("视频源\(videoSource.diagnostic)") }
        if let audioSource { parts.append("音频源\(audioSource.diagnostic)") }
        return parts.joined(separator: "，")
    }

    // P1-播13：任一供字节源吃到 403/410 即链接过期嫌疑，宿主重新 resolve
    var expiredLink: Bool {
        (videoSource?.expiredLink ?? false) || (audioSource?.expiredLink ?? false)
    }

    // 分片存储
    private let tmpDir: URL
    private var initData: Data?
    private var segmentDurations: [Double] = []
    private var finished = false
    private var highestServed = -1
    private var timescale: Double = 90000
    // P1-播11：每轨 timescale（track_ID -> mdhd timescale）。音轨 timescale
    // 常 44100/48000 与视频 90000 不同，只用首轨 timescale 算音轨 traf
    // 时长必错；分片时长取各 traf 按自轨 timescale 换算后的最大值。
    private var trackTimescales: [UInt32: Double] = [:]
    // P1-播8 存储配额与滚动删：旧版整集分片只写不删，4K 长片占几 GB。
    // 落后已供窗口 keepBehindServed 片的已播分片滚动删；总量超配额时
    // 从最旧删到只留 served 后 10 片。未供出的 ahead 分片永不删（背压
    // 上限 40 片），故配额为软上限。清单仍列全部片（时长/时间轴不变），
    // 回拖到已删窗口外会 404——滚动删的固有取舍，窗口约 2-4 分钟。
    private var segmentSizes: [Int64] = []
    private var storedBytes: Int64 = 0
    private var prunedUpTo = 0 // [0..<prunedUpTo) 分片文件已删
    static let maxStoredBytes: Int64 = 512 * 1024 * 1024
    static let keepBehindServed = 60

    // P1-播8 孤儿清理：杀 App 后 merlin-remux-* 目录无人删。活跃会话
    // 目录登记在册，启动清理跳过在册的（防 .task 重跑误删正在播的）。
    private static let registryLock = NSLock()
    private static var activeDirs: Set<String> = []

    static func cleanupOrphans() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory, includingPropertiesForKeys: nil) else { return }
        registryLock.lock()
        let active = activeDirs
        registryLock.unlock()
        for item in items where item.lastPathComponent.hasPrefix("merlin-remux-") {
            if active.contains(item.path) { continue }
            try? fm.removeItem(at: item)
        }
    }

    // fMP4 box 切分状态（pendingHead 游标：切 box 只推进下标，
    // 不 removeFirst 整段搬移；压实阈值见 drainBoxes）
    private var pending = Data()
    private var pendingHead = 0
    private var currentSegment = Data()
    private var currentHasMoof = false

    init(url: URL, headers: [String: String], probe: StreamProbeResult,
         audioURL: URL? = nil, audioHeaders: [String: String] = [:],
         audioProbe: StreamProbeResult? = nil,
         isLive: Bool = false, prerollSeconds: Double = 12) {
        self.url = url
        self.headers = headers
        self.probe = probe
        self.audioURL = audioURL
        self.audioHeaders = audioHeaders
        self.audioProbe = audioProbe
        self.isLive = isLive
        self.prerollSeconds = prerollSeconds
        self.duration = probe.totalDuration
        self.tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("merlin-remux-" + UUID().uuidString, isDirectory: true)
        Self.registryLock.lock()
        Self.activeDirs.insert(tmpDir.path)
        Self.registryLock.unlock()
    }

    func start() async throws -> URL {
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        // seek 门控（片A P0）：直链先 Range 预探，206+总长可用才注册 seek；
        // HLS/探不过顺序模式。视频/分离音频并行探，不串行拖起播。
        let effectiveAudioURL = audioURL ?? probe.audioPlaylistURL
        var audioProbeResolved = audioProbe ?? StreamProbeResult()
        if probe.audioPlaylistURL != nil && effectiveAudioURL == probe.audioPlaylistURL {
            audioProbeResolved.isHLS = true
            audioProbeResolved.mediaPlaylistURL = probe.audioPlaylistURL
        }
        async let vGateTask: StreamProbe.RangeGate = probe.isHLS
            ? StreamProbe.RangeGate()
            : StreamProbe.probeRangeGate(url: url, headers: headers)
        async let aGateTask: StreamProbe.RangeGate = (effectiveAudioURL == nil || audioProbeResolved.isHLS)
            ? StreamProbe.RangeGate()
            : StreamProbe.probeRangeGate(url: effectiveAudioURL!, headers: audioHeaders)
        let vGate = await vGateTask
        let aGate = await aGateTask
        let vSource = RemuxByteSource()
        vSource.rangeSeekEnabled = vGate.seekable
        vSource.gateDiag = probe.isHLS ? "HLS 顺序供字节" : (vGate.seekable ? "Range 门控过 总长 \(vGate.totalLength)" : "Range 门控未过 顺序模式")
        if vGate.totalLength > 0 { vSource.setTotalLength(vGate.totalLength) }
        videoSource = vSource
        let feedURL = url
        let feedHeaders = headers
        let feedProbe = probe
        feedTasks.append(Task.detached(priority: .userInitiated) {
            await RemuxFeeder.feed(source: vSource, url: feedURL, headers: feedHeaders, probe: feedProbe)
        })
        var aSource: RemuxByteSource? = nil
        if let audioURL = effectiveAudioURL {
            let s = RemuxByteSource()
            aSource = s
            audioSource = s
            let ap = audioProbeResolved
            s.rangeSeekEnabled = aGate.seekable
            if aGate.totalLength > 0 { s.setTotalLength(aGate.totalLength) }
            let aHeaders = audioHeaders
            feedTasks.append(Task.detached(priority: .userInitiated) {
                await RemuxFeeder.feed(source: s, url: audioURL, headers: aHeaders, probe: ap)
            })
        }
        // mr_open 阻塞读（find_stream_info），放后台线程；带超时防慢源挂死
        let opened: (OpaquePointer, String, Double) = try await withCheckedThrowingContinuation { cont in
            let box = ResumeOnce(cont)
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var info = MRInfo()
                var err = [CChar](repeating: 0, count: 256)
                // seek 只在门控通过（Range 206+总长）时注册；其余顺序模式不注册，
                // FFmpeg 不会跳尾部索引被拒（片A P0）
                let session = mr_open(Unmanaged.passUnretained(vSource).toOpaque(),
                                      remuxReadFn, vSource.rangeSeekEnabled ? remuxSeekFn : nil,
                                      aSource.map { Unmanaged.passUnretained($0).toOpaque() },
                                      aSource == nil ? nil : remuxReadFn,
                                      (aSource?.rangeSeekEnabled ?? false) ? remuxSeekFn : nil,
                                      &info, &err, Int32(err.count))
                guard let session else {
                    box.resume(throwing: SessionError.openFailed(String(cString: err) + vSource.httpDiag))
                    return
                }
                let vCodec = info.video_codec.map { String(cString: $0) } ?? ""
                let aCodec = info.audio_codec.map { String(cString: $0) } ?? ""
                // codec 白名单门（片A P0）：空 codec 不放行（无视频流/探不到不泵到 -22 才死）；
                // C 侧 mr_open 同门选流，这里二次核对 info 口径
                if vCodec != "h264" && vCodec != "hevc" {
                    mr_close(session)
                    box.resume(throwing: SessionError.unsupportedCodec(vCodec))
                    return
                }
                // 音频只放行 AVPlayer fMP4 认的编码；分离音轨在场却无音频 codec 同样不过门
                if (!aCodec.isEmpty || aSource != nil)
                    && !["aac", "ac3", "eac3", "mp3", "alac"].contains(aCodec) {
                    mr_close(session)
                    box.resume(throwing: SessionError.unsupportedCodec(aCodec))
                    return
                }
                let text = "\(vCodec) \(info.width)x\(info.height) / \(aCodec)"
                if !box.resume(returning: (session, text, info.duration)) {
                    mr_close(session) // 已超时放弃，关掉免泄漏
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                box.resume(throwing: SessionError.timeout)
            }
        }
        lock.lock()
        mrSession = opened.0
        infoText = opened.1
        duration = max(opened.2, probe.totalDuration)
        let wasStopped = stopped
        lock.unlock()
        if wasStopped {
            mr_cancel(opened.0)
            mr_close(opened.0)
            throw SessionError.timeout
        }
        try await startServer()
        // 泵包后台跑；write 回调切分片落盘
        let sessionPtr = opened.0
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var err = [CChar](repeating: 0, count: 512)
            let rc = mr_pump(sessionPtr, Unmanaged.passUnretained(self).toOpaque(), remuxWriteFn,
                             &err, Int32(err.count))
            flushRemainder()
            lock.lock()
            // segment-write 落盘失败先到者赢：writeFailed 已置位时保留其
            // pumpDiag/pumpResult（rc=-10 根因），泵线程收尾的连锁 rc
            // （stop 触发的取消等）不覆盖诊断
            if !writeFailed {
                pumpResult = rc
                pumpDiag = String(cString: err)
            }
            pumpDone = true
            finished = true
            if mrSession == sessionPtr { mrSession = nil }
            lock.unlock()
            mr_close(sessionPtr)
        }
        // 起播门槛：init 齐 + 产出攒够 prerollSeconds 再交播放器（直播/短片
        // 泵完即走，慢源 25 秒软上限到了有首片也先起播，不无限等）。
        let deadline = Date().addingTimeInterval(25)
        while true {
            lock.lock()
            let hasInit = initData != nil
            let produced = segmentDurations.reduce(0, +)
            let done = pumpDone
            lock.unlock()
            let target = isLive ? 0 : prerollSeconds
            if hasInit && produced > 0 {
                onPrerollProgress?(min(produced, target), target)
                if produced >= target || done, let playlistURL { return playlistURL }
                if Date() >= deadline, let playlistURL { return playlistURL }
            }
            if done { throw SessionError.pumpFailed(pumpFailureText) }
            if isStopped { throw SessionError.timeout }
            if Date() >= deadline {
                // init 已到但首片未产出（produced==0）也必须有出口：
                // 旧版三出口全不命中 while 空转无限等待、watchPump 未启动
                // 无兜底。有 init 先交播放器等首片（清单已生成），无 init 报错。
                if hasInit, let playlistURL { return playlistURL }
                throw SessionError.timeout
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        if stopped { lock.unlock(); return }
        stopped = true
        let session = pumpDone ? nil : mrSession
        mrSession = nil
        lock.unlock()
        videoSource?.cancel()
        audioSource?.cancel()
        feedTasks.forEach { $0.cancel() }
        if let session { mr_cancel(session) }
        listener?.cancel()
        listener = nil
        // 临时分片延迟删：播放器可能还在读最后一片；删完才注销，
        // 期间启动清理不会抢删
        let dir = tmpDir
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            try? FileManager.default.removeItem(at: dir)
            Self.registryLock.lock()
            Self.activeDirs.remove(dir.path)
            Self.registryLock.unlock()
        }
    }

    // MARK: write 回调切分

    func ingest(_ data: Data, isInit: Bool) {
        lock.lock()
        pending.append(data)
        lock.unlock()
        drainBoxes()
    }

    private func drainBoxes() {
        while true {
            lock.lock()
            // P1-9 游标切分：旧版每 box removeFirst+Data(pending) 整段
            // 拷贝，pending 积多个分片时泵线程大半耗在搬字节。现只
            // 推进 pendingHead，死前缀达 1MB 或全部消费完才压实一次。
            let available = pending.count - pendingHead
            guard available >= 8 else { lock.unlock(); return }
            let head = pendingHead
            let size32 = pending.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: head, as: UInt32.self).bigEndian
            }
            let type = String(bytes: pending[(head + 4)..<(head + 8)], encoding: .ascii) ?? ""
            var headerLen = 8
            var boxSize = Int(size32)
            if size32 == 1 {
                guard available >= 16 else { lock.unlock(); return }
                let large = pending.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: head + 8, as: UInt64.self).bigEndian
                }
                boxSize = Int(large)
                headerLen = 16
            } else if size32 == 0 {
                // size=0 表示到文件尾，流式下等 pump 结束 flushRemainder 处理
                lock.unlock(); return
            }
            guard boxSize >= headerLen else { lock.unlock(); return }
            guard available >= boxSize else { lock.unlock(); return }
            let box = pending.subdata(in: head..<(head + boxSize))
            pendingHead += boxSize
            if pendingHead >= pending.count {
                pending.removeAll(keepingCapacity: true)
                pendingHead = 0
            } else if pendingHead >= 1_048_576 {
                pending = Data(pending.dropFirst(pendingHead))
                pendingHead = 0
            }
            lock.unlock()
            handleBox(type: type, data: box)
        }
    }

    private func handleBox(type: String, data: Data) {
        switch type {
        case "ftyp", "moov":
            lock.lock()
            var initD = initData ?? Data()
            initD.append(data)
            initData = initD
            if type == "moov" {
                if let ts = Self.parseTimescale(moov: data) { timescale = ts }
                let all = Self.parseTrackTimescales(moov: data)
                if !all.isEmpty { trackTimescales = all }
            }
            lock.unlock()
        case "styp", "moof":
            flushSegment()
            lock.lock()
            currentSegment.append(data)
            if type == "moof" { currentHasMoof = true }
            lock.unlock()
        case "mdat":
            lock.lock()
            currentSegment.append(data)
            lock.unlock()
            flushSegment()
        case "mfra", "free", "sidx":
            break // 索引/填充不进分片
        default:
            lock.lock()
            if currentHasMoof { currentSegment.append(data) }
            lock.unlock()
        }
    }

    private func flushSegment() {
        lock.lock()
        guard currentHasMoof, !currentSegment.isEmpty else {
            if !currentHasMoof { currentSegment.removeAll() }
            lock.unlock()
            return
        }
        let segment = currentSegment
        currentSegment.removeAll()
        currentHasMoof = false
        let index = segmentDurations.count
        let duration = Self.parseSegmentDuration(segment, timescale: timescale,
                                                 trackTimescales: trackTimescales)
        lock.unlock()
        // 先落盘再进清单，防播放器按清单请求到还没写完的分片 404
        let file = tmpDir.appendingPathComponent("seg\(index).m4s")
        do {
            try segment.write(to: file, options: .atomic)
        } catch {
            // 落盘失败不进清单（播放器 404 死循环）：停泵并上报
            lock.lock(); pumpResult = -10; writeFailed = true
            pumpDiag = "阶段=segment-write rc=-10 (分片落盘失败 \(error.localizedDescription))"
            lock.unlock()
            stop()
            return
        }
        lock.lock()
        segmentDurations.append(duration)
        segmentSizes.append(Int64(segment.count))
        storedBytes += Int64(segment.count)
        lock.unlock()
        pruneSegments()
        // 背压：产出领先播放器请求太多就停泵，防整集先下完占磁盘/带宽。
        // P1-播8 再加字节门：存量超配额且 ahead>8 片也停泵（大分片时
        // 40 片可达 GB 级）；播放推进后 prune 释放存量自动续泵，
        // ahead≤8 保底不饿死播放器。
        while !isStopped {
            lock.lock()
            let ahead = segmentDurations.count - 1 - highestServed
            let overQuota = storedBytes > Self.maxStoredBytes
            lock.unlock()
            if ahead <= 40 && !(ahead > 8 && overQuota) { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    // P1-播8 滚动删+配额（见字段处口径）。记账在锁内、删文件在锁外；
    // flushSegment（泵线程）与 response（供片线程）都可触发，prunedUpTo
    // 单调推进保证同一片只删一次。泵完后靠 response 触发继续滚动。
    private func pruneSegments() {
        var toDelete: [URL] = []
        lock.lock()
        while prunedUpTo < segmentSizes.count {
            let idx = prunedUpTo
            let behindWindow = idx < highestServed - Self.keepBehindServed
            let overQuota = storedBytes > Self.maxStoredBytes
                && idx < highestServed - 10
            guard behindWindow || overQuota else { break }
            storedBytes -= segmentSizes[idx]
            segmentSizes[idx] = 0
            prunedUpTo += 1
            toDelete.append(tmpDir.appendingPathComponent("seg\(idx).m4s"))
        }
        lock.unlock()
        for file in toDelete {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func flushRemainder() {
        drainBoxes()
        lock.lock()
        if pending.count > pendingHead {
            currentSegment.append(pending.subdata(in: pendingHead..<pending.count))
            pending.removeAll()
            pendingHead = 0
        }
        lock.unlock()
        flushSegment()
    }

    // MARK: moov/moof 解析（timescale + 分片时长）

    static func childBoxes(_ data: Data, range: Range<Int>) -> [(String, Range<Int>)] {
        var out: [(String, Range<Int>)] = []
        var pos = range.lowerBound
        let bytes = [UInt8](data)
        while pos + 8 <= range.upperBound, pos + 8 <= bytes.count {
            var size = (Int(bytes[pos]) << 24) | (Int(bytes[pos + 1]) << 16)
                | (Int(bytes[pos + 2]) << 8) | Int(bytes[pos + 3])
            let type = String(bytes: bytes[(pos + 4)..<(pos + 8)], encoding: .ascii) ?? ""
            var header = 8
            if size == 1, pos + 16 <= bytes.count {
                var large: UInt64 = 0
                for i in 0..<8 { large = (large << 8) | UInt64(bytes[pos + 8 + i]) }
                size = Int(large)
                header = 16
            } else if size == 0 {
                size = range.upperBound - pos
            }
            guard size >= header, pos + size <= bytes.count else { break }
            out.append((type, (pos + header)..<(pos + size)))
            pos += size
        }
        return out
    }

    static func parseTimescale(moov: Data) -> Double? {
        // moov/trak/mdia/mdhd：取第一条轨（视频轨在前，与 mr_pump 建流顺序一致）
        for (type, range) in childBoxes(moov, range: 8..<moov.count) where type == "trak" {
            for (t2, r2) in childBoxes(moov, range: range) where t2 == "mdia" {
                for (t3, r3) in childBoxes(moov, range: r2) where t3 == "mdhd" {
                    let bytes = [UInt8](moov)
                    guard r3.lowerBound + 4 <= bytes.count else { return nil }
                    let version = bytes[r3.lowerBound]
                    let off = r3.lowerBound + (version == 1 ? 20 : 12)
                    guard off + 4 <= bytes.count else { return nil }
                    let ts = (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                        | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
                    return ts > 0 ? Double(ts) : nil
                }
            }
        }
        return nil
    }

    // moov 各 trak 的 track_ID(tkhd) -> timescale(mdhd)，供 traf 按轨换算
    static func parseTrackTimescales(moov: Data) -> [UInt32: Double] {
        let bytes = [UInt8](moov)
        func u32(_ off: Int) -> UInt32? {
            guard off >= 0, off + 4 <= bytes.count else { return nil }
            return (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
        }
        var out: [UInt32: Double] = [:]
        for (type, range) in childBoxes(moov, range: 8..<moov.count) where type == "trak" {
            var trackID: UInt32? = nil
            var ts: Double? = nil
            for (t2, r2) in childBoxes(moov, range: range) {
                if t2 == "tkhd", r2.lowerBound < bytes.count {
                    // tkhd: version/flags(4) + creation/modification(v1 各8/v0 各4) + track_ID
                    let version = bytes[r2.lowerBound]
                    trackID = u32(r2.lowerBound + (version == 1 ? 20 : 12))
                } else if t2 == "mdia" {
                    for (t3, r3) in childBoxes(moov, range: r2) where t3 == "mdhd" {
                        guard r3.lowerBound < bytes.count else { continue }
                        let version = bytes[r3.lowerBound]
                        if let v = u32(r3.lowerBound + (version == 1 ? 20 : 12)), v > 0 {
                            ts = Double(v)
                        }
                    }
                }
            }
            if let trackID, let ts { out[trackID] = ts }
        }
        return out
    }

    static func parseSegmentDuration(_ segment: Data, timescale: Double,
                                     trackTimescales: [UInt32: Double] = [:]) -> Double {
        // 只切 moof 头部解析：旧版整片（4K 可达数 MB）拷 [UInt8] 再 childBoxes
        // 又拷一遍，泵线程每片白搬两遍。先按 box 头定位 moof 范围再切。
        var moofData = segment
        var pos = segment.startIndex
        while pos + 8 <= segment.endIndex {
            let size = (Int(segment[pos]) << 24) | (Int(segment[pos + 1]) << 16)
                | (Int(segment[pos + 2]) << 8) | Int(segment[pos + 3])
            let type = String(bytes: segment[(pos + 4)..<(pos + 8)], encoding: .ascii) ?? ""
            if type == "moof" {
                let end = size >= 8 ? min(pos + size, segment.endIndex) : segment.endIndex
                moofData = Data(segment[pos..<end])
                break
            }
            guard size >= 8, pos + size <= segment.endIndex else { break }
            pos += size
        }
        let segment = moofData
        let bytes = [UInt8](segment)
        // P1-播11：遍历全部 traf 取最大时长（旧版首个 traf 即 return，
        // 音轨在前/视频 traf 更长时分片时长偏小，时间轴压缩错位）；
        // 每 traf 按 tfhd track_ID 查自轨 timescale 换算，查不到用首轨兜底。
        // 钳制上限 15->60s：30s 长分片源旧版被钳成 15s，进度/拖动全错位；
        // 60s 以上仍钳（防解析垃圾值把清单 TARGETDURATION 撑爆）。
        var best: Double = 0
        for (type, range) in childBoxes(segment, range: 0..<segment.count) where type == "moof" {
            for (t2, r2) in childBoxes(segment, range: range) where t2 == "traf" {
                var defaultDuration: UInt32 = 0
                var total: UInt64 = 0
                var sampleCount: UInt64 = 0
                var trackID: UInt32 = 0
                for (t3, r3) in childBoxes(segment, range: r2) {
                    if t3 == "tfhd", r3.lowerBound + 8 <= bytes.count {
                        let flags = (UInt32(bytes[r3.lowerBound + 1]) << 16)
                            | (UInt32(bytes[r3.lowerBound + 2]) << 8) | UInt32(bytes[r3.lowerBound + 3])
                        trackID = (UInt32(bytes[r3.lowerBound + 4]) << 24)
                            | (UInt32(bytes[r3.lowerBound + 5]) << 16)
                            | (UInt32(bytes[r3.lowerBound + 6]) << 8)
                            | UInt32(bytes[r3.lowerBound + 7])
                        var off = r3.lowerBound + 8 // version/flags + track_ID
                        if flags & 0x1 != 0 { off += 8 }
                        if flags & 0x2 != 0 { off += 4 }
                        if flags & 0x8 != 0, off + 4 <= bytes.count {
                            defaultDuration = (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                                | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
                        }
                    } else if t3 == "trun", r3.lowerBound + 8 <= bytes.count {
                        let flags = (UInt32(bytes[r3.lowerBound + 1]) << 16)
                            | (UInt32(bytes[r3.lowerBound + 2]) << 8) | UInt32(bytes[r3.lowerBound + 3])
                        let count = (UInt32(bytes[r3.lowerBound + 4]) << 24)
                            | (UInt32(bytes[r3.lowerBound + 5]) << 16)
                            | (UInt32(bytes[r3.lowerBound + 6]) << 8) | UInt32(bytes[r3.lowerBound + 7])
                        sampleCount += UInt64(count)   // 多 trun 累加，旧版覆盖只算最后一个
                        var off = r3.lowerBound + 8
                        if flags & 0x1 != 0 { off += 4 }
                        if flags & 0x4 != 0 { off += 4 }
                        let hasDuration = flags & 0x100 != 0
                        let fieldSize = (hasDuration ? 4 : 0) + (flags & 0x200 != 0 ? 4 : 0)
                            + (flags & 0x400 != 0 ? 4 : 0) + (flags & 0x800 != 0 ? 4 : 0)
                        if hasDuration {
                            for _ in 0..<count {
                                guard off + 4 <= bytes.count else { break }
                                total += UInt64((UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                                    | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3]))
                                off += fieldSize
                            }
                        }
                    }
                }
                if total == 0, defaultDuration > 0 {
                    total = UInt64(defaultDuration) * sampleCount
                }
                let ts = trackTimescales[trackID] ?? timescale
                if total > 0, ts > 0 {
                    best = max(best, Double(total) / ts)
                }
            }
        }
        if best > 0 { return min(max(best, 0.5), 60) }
        return 2.0
    }

    // MARK: 本地 HLS 服务

    // 异步等 listener ready：旧版 DispatchSemaphore.wait 同步阻塞调用线程，
    // start() 在视图 .task（主线程）里跑时最长冻 UI 5 秒，叉/pill 全点不动。
    private func startServer() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        listener = l
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global(qos: .userInitiated))
            self?.serve(conn, buffer: Data())
        }
        let ok: Bool = (try? await withCheckedThrowingContinuation { cont in
            let once = ResumeOnce(cont)
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(returning: true)
                case .failed, .cancelled: once.resume(returning: false)
                default: break
                }
            }
            l.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                once.resume(returning: false)
            }
        }) ?? false
        guard ok, let port = l.port else { throw SessionError.serverFailed }
        playlistURL = URL(string: "http://127.0.0.1:\(port.rawValue)/live.m3u8")
    }

    private func serve(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            let text = String(data: buf, encoding: .utf8) ?? ""
            if !text.contains("\r\n\r\n") && !isComplete && buf.count < 65536 {
                self.serve(conn, buffer: buf)
                return
            }
            let firstLine = text.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            let (status, contentType, body) = self.response(for: path)
            var head = "HTTP/1.1 \(status)\r\n"
            head += "Content-Type: \(contentType)\r\n"
            head += "Content-Length: \(body.count)\r\n"
            head += "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
            var payload = Data(head.utf8)
            payload.append(body)
            conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    private func response(for path: String) -> (String, String, Data) {
        let clean = path.split(separator: "?").first.map(String.init) ?? path
        if clean.hasSuffix("live.m3u8") {
            lock.lock()
            let durations = segmentDurations
            let done = finished
            lock.unlock()
            let target = max(4, Int((durations.max() ?? 2).rounded(.up)))
            var text = "#EXTM3U\n#EXT-X-VERSION:7\n"
            text += "#EXT-X-TARGETDURATION:\(target)\n"
            text += "#EXT-X-MEDIA-SEQUENCE:0\n"
            if !done { text += "#EXT-X-PLAYLIST-TYPE:EVENT\n" }
            text += "#EXT-X-MAP:URI=\"init.mp4\"\n"
            for (i, d) in durations.enumerated() {
                text += String(format: "#EXTINF:%.3f,\nseg%d.m4s\n", d, i)
            }
            if done { text += "#EXT-X-ENDLIST\n" }
            return ("200 OK", "application/vnd.apple.mpegurl", Data(text.utf8))
        }
        if clean.hasSuffix("init.mp4") {
            lock.lock()
            let data = initData
            lock.unlock()
            if let data { return ("200 OK", "video/mp4", data) }
            return ("404 Not Found", "text/plain", Data())
        }
        if clean.hasSuffix(".m4s") {
            let name = (clean as NSString).lastPathComponent
            if let idx = Int(name.dropFirst(3).dropLast(4)) {
                lock.lock()
                if idx > highestServed { highestServed = idx }
                lock.unlock()
                pruneSegments() // P1-播8 供片推进即滚动删（泵完后也靠这里）
            }
            let file = tmpDir.appendingPathComponent(name)
            if let data = try? Data(contentsOf: file) {
                return ("200 OK", "video/iso.segment", data)
            }
            return ("404 Not Found", "text/plain", Data())
        }
        return ("404 Not Found", "text/plain", Data())
    }
}

// continuation 只 resume 一次（打开超时与打开成功竞态）
private final class ResumeOnce<T> {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?
    init(_ cont: CheckedContinuation<T, Error>) { self.cont = cont }
    @discardableResult
    func resume(returning value: T) -> Bool {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: value)
        return c != nil
    }
    @discardableResult
    func resume(throwing error: Error) -> Bool {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(throwing: error)
        return c != nil
    }
}

// MARK: - 重封装播放视图
//
// 本地 HLS 交原生 AVPlayer 控制层（选集/清晰度/弹幕/进度/方向全复用），
// 内核菜单可选回 Aether/AVPlayer。自动路由进来的重封装失败自动降 Aether，
// 手动选的重封装失败显错误+按钮，不循环。

struct RemuxPlayerView: View {
    let url: URL
    var headers: [String: String] = [:]
    // 四内核续播统一（退修片4二轮）：宿主下传续播位，旧版无此
    // 参数恒从落盘进度/0 起，与 FS/Aether/AV 会话位不一致
    var startAt: Double = 0
    var audioURL: URL? = nil
    var audioHeaders: [String: String] = [:]
    let title: String
    // 宿主已知总时长（Emby runtime/直链探得，0=未知）：固定进度
    // 分母，demuxer/探针探不到时不让分母随产出一段段涨
    var knownTotalDuration: Double = 0
    // 弹幕在宿主 controller，本页只透传入口/信息/时钟
    var danmakuInfoText: String = "关"
    var onOpenDanmakuPanel: (() -> Void)? = nil
    // 弹幕层宿主注入，透传内层 MerlinPlayerView 挂画面与
    // RexOverlay 之间；探测/错误分支不挂，等待页无弹幕压卡
    var danmakuLayer: AnyView = AnyView(EmptyView())
    var onTime: ((Double) -> Void)? = nil
    var onPlayingChange: ((Bool) -> Void)? = nil
    var onRateChange: ((Double) -> Void)? = nil
    var autoRouted = false
    var isLive = false
    // 错误页主出口文案：分离音轨回退只能无声播，文案须说清，不许写「切 Aether」误导
    var fallbackLabel = "切 Aether 播放"
    var onClose: () -> Void = {}
    var onKernelChange: (String) -> Void = { _ in }
    var onFallback: () -> Void = {}
    // P1-播13：源站 403/410（签名过期）时请宿主重新 resolve 取新链；
    // 同 URL 只触发一次（宿主回同链不循环），无回调时错误页明示过期。
    var onExpiredLink: (() -> Void)? = nil
    var progressKey: String = ""
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var autoNextEnabled = true
    // 跳片尾标记透传内层 MerlinPlayerView（宿主按 continuousPlay
    // 声明门控后下传，旧版无此参数内层直读 UD 绕过门控）
    var skipOutro: Double = 0

    @State private var session: RemuxSession?
    @State private var localURL: URL?
    @State private var statusText = "探测流形态…"
    @State private var errorText: String?
    @State private var attempt = 0
    @State private var lastPlayerTime: Double = 0
    // BUG-21：干扰/断网期间泵停产是预期（后台拉不到流），不许误判供流中断
    // 降 Aether/错误页；网络恢复且会话已死则退避重建，位置经 resumeAt 续回。
    @Environment(\.scenePhase) private var scenePhase
    @State private var interruptionMonitor = PlaybackInterruptionMonitor()
    @State private var rebuildAttempts = 0
    // P1-播2：内层播放器真实暂停态（区别于 waiting 等数据）。贴边缘手动
    // 暂停时产出停滞是预期，看门狗必须认暂停清零计数，不切内核/不弹错。
    @State private var playerPaused = false
    // P1-播3：本轮会话起播基线（重建续播位置）；播放推进越过基线+1s
    // 才算首帧后真播起来，清零重建计数。nil=本轮尚未起播。
    @State private var rebuildResetBaseline: Double? = nil
    @State private var expiredHandledForURL: String? = nil
    // 贴边缘/产出追赶等待提示（拖越已产出、续播追赶、产出慢）：
    // watchPump 每秒按 RemuxStallLogic 刷新，无等待即 nil 不常驻
    @State private var edgeHint: String? = nil

    // 过期链处理：有宿主回调且本 URL 未处理过 -> 触发重新取链并返回 true
    // （调用方不再降档/弹错）；否则 false，错误文案带 403/410 明示。
    private var expiredKey: String {
        url.absoluteString + "|" + headers.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }.joined(separator: "&")
            + "|" + (audioURL?.absoluteString ?? "")
    }
    private func handleExpiredLinkIfNeeded(_ s: RemuxSession?) -> Bool {
        guard let s, s.expiredLink, let onExpiredLink,
              expiredHandledForURL != expiredKey else { return false }
        expiredHandledForURL = expiredKey
        statusText = "链接已过期，重新取链…"
        onExpiredLink()
        return true
    }

    private func expiredHint(_ s: RemuxSession?) -> String {
        (s?.expiredLink ?? false)
            ? "；源站返回 403/410，链接可能已过期，请重试重新取链或切内核"
            : ""
    }

    // 卡住原地重建续播（2026-12-22 真机「重封装卡住就续播不了」）：
    // 旧版产出停滞/泵死/内层卡死一律直接降 Aether 或弹错误页，
    // 重建只在断网恢复/回前台时触发，卡住即出局、续播位丢失。
    // 现三路卡死先同 URL 重建会话（上限 3 次，lastPlayerTime 不动，
    // 内层 resumeAt 续回原位、pending 等产出追上），重建耗尽才
    // 降档/弹错；过期链优先走宿主重新取链，不拿旧链重建空转。
    // 真播起来（推进越过基线+1s）计数清零，见 onTime。
    private func rebuildAfterStall(_ s: RemuxSession?) -> Bool {
        if handleExpiredLinkIfNeeded(s) { return true }
        guard RemuxStallLogic.canRebuild(attempts: rebuildAttempts) else { return false }
        rebuildAttempts += 1
        statusText = "播放卡住，正在恢复…（第 \(rebuildAttempts) 次）"
        attempt += 1
        return true
    }

    // body 拆小：原先三分支+MerlinPlayerView 21 参数+双 task 挤在一个表达式，
    // Swift type-check 超时（1360 行报错）。子视图/闭包全部拆出并显式标注类型。
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            content
        }
        .task(id: startTaskID) {
            await start()
        }
        .task(id: pumpTaskID) {
            await watchPump()
        }
        .onAppear {
            interruptionMonitor.onResume = { reason in
                // 网络恢复：会话已死/已停产且贴边缘才重建，活着不打断；
                // 退避上限 3 次，超了走错误页重试（真重建）不无限循环
                guard reason == .networkLost else { return }
                let dead = session?.pumpFailed == true
                    || (session != nil && session?.isFinished == false
                        && (session?.producedDuration ?? 0) - lastPlayerTime < 2)
                if dead && RemuxStallLogic.canRebuild(attempts: rebuildAttempts) {
                    rebuildAttempts += 1
                    attempt += 1
                }
            }
            interruptionMonitor.start()
        }
        .onChange(of: scenePhase) { phase in
            // 回前台泵已死（后台被系统杀供流）：重建续原位置，不冻最后一帧
            if phase == .active, session?.pumpFailed == true,
               RemuxStallLogic.canRebuild(attempts: rebuildAttempts) {
                rebuildAttempts += 1
                attempt += 1
            }
        }
        .onDisappear {
            interruptionMonitor.stop()
            session?.stop()
            session = nil
        }
    }

    private var startTaskID: String {
        expiredKey + "|\(attempt)"
    }

    private var pumpTaskID: String {
        localURL?.absoluteString ?? ""
    }

    @ViewBuilder
    private var content: some View {
        if let localURL {
            playerView(localURL)
                .overlay(alignment: .top) {
                    if let edgeHint {
                        Text(edgeHint)
                            .font(.caption.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.top, 64)
                            .allowsHitTesting(false)
                    }
                }
        } else if let errorText {
            errorView(errorText)
        } else {
            loadingView
        }
    }

    // 参数改名 playerURL：旧名 localURL 影子 @State，failureHandler
    // 里 localURL=nil 赋到参数常量编译不过（syntax gate 实锤）
    private func playerView(_ playerURL: URL) -> some View {
        let remuxSession = session
        let kernelBinding: Binding<String> = Binding(
            get: { "remux" },
            set: { onKernelChange($0) }
        )
        // 内层卡死（进度冻结看门狗/item 失败）同样先原地重建续播，
        // 不分自动/手动路由；旧版自动路由直接降 Aether、手动无回调
        // 只剩内层错误页，卡住都续不回来。重建耗尽才降档/弹错。
        let failureHandler: () -> Void = {
            if rebuildAfterStall(session) { return }
            if autoRouted {
                onFallback()
            } else {
                localURL = nil
                errorText = (session?.pumpFailureText ?? "播放卡住") + expiredHint(session)
            }
        }
        // 总时长口径（RemuxStallLogic.displayTotal）：demuxer/
        // 探针 EXTINF/宿主任一探到真总长就固定分母，不随产出
        // 一段段涨；全探不到才以已产出兜底（G101，旧版恒回 0
        // 进度条空转 --:--、拖动被守卫挡死）。未 finished 时
        // autonext/跳片尾有 remuxUnfinished 守卫，不误触发播完。
        remuxSession?.hostKnownTotalDuration = knownTotalDuration
        let stateProvider: () -> (duration: Double, finished: Bool) = {
            (duration: RemuxStallLogic.displayTotal(
                knownTotal: max(remuxSession?.duration ?? 0,
                                remuxSession?.hostKnownTotalDuration ?? 0),
                produced: remuxSession?.producedDuration ?? 0,
                finished: remuxSession?.isFinished ?? false),
             finished: remuxSession?.isFinished ?? false)
        }
        var noticeText: String? = nil
        if audioURL != nil {
            noticeText = "分离音轨合流 · 重封装"
        }
        // 内层原生错误页与本视图错误页同文案同动作：走宿主 onFallback
        // （分离音轨无声 AV、其余 Aether，并记回退状态位），
        // 不许内层写死切 Aether 被强制路由顶回
        let errorFallback: () -> Void = { onFallback() }
        return MerlinPlayerView(
            url: playerURL,
            headers: [:],
            title: title,
            danmakuInfoText: danmakuInfoText,
            onOpenDanmakuPanel: onOpenDanmakuPanel,
            danmakuLayer: danmakuLayer,
            onTime: { t in
                // P1-播3：推进越过本轮基线+1s=真播起来，重建计数清零，
                // 长播多次断网每次都能自动重建（旧版只增不减满 3 次永不再建）
                if let baseline = rebuildResetBaseline, t > baseline + 1 {
                    rebuildResetBaseline = nil
                    rebuildAttempts = 0
                }
                // 重建/续播追赶期防冲位：新会话从 0 产出、内层先从
                // 边缘播、pending 等产出追上续播位才 seek 落点，期间
                // onTime 回的是边缘小值。旧版无条件覆盖 lastPlayerTime
                // 并上抛宿主，续播位被冲回片头、再卡住只能从头续。
                // 产出追过基线+10s 后 seek 应已落点，此时仍远低于
                // 基线认现实（seek 失败/用户拖回），恢复正常记账。
                if let baseline = rebuildResetBaseline, baseline > 5,
                   t < baseline - 2,
                   (session?.producedDuration ?? 0) < baseline + 10 {
                    return
                }
                lastPlayerTime = t; onTime?(t)
            },
            onPlayingChange: onPlayingChange,
            onRateChange: onRateChange,
            onPausedChange: { playerPaused = $0 },
            kernel: kernelBinding,
            progressKey: progressKey,
            onPlaybackFailure: failureHandler,
            episodeNames: episodeNames,
            currentEpisode: currentEpisode,
            onSelectEpisode: onSelectEpisode,
            variantLabels: variantLabels,
            currentVariant: currentVariant,
            onSelectVariant: onSelectVariant,
            onNext: onNext,
            autoNextEnabled: autoNextEnabled,
            isLive: isLive,
            remuxState: stateProvider,
            notice: noticeText,
            fallbackLabel: fallbackLabel,
            onErrorFallback: errorFallback,
            onCloseHost: onClose,
            resumeAt: isLive ? 0 : lastPlayerTime,
            skipOutro: skipOutro
        )
        .ignoresSafeArea()
        .id(playerURL.absoluteString)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
            Text(message).font(.footnote).foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            HStack(spacing: 14) {
                capsuleButton(fallbackLabel) { onFallback() }
                // P1-播3：手动重试清零重建计数，用户主动重试不该被旧账拦
                capsuleButton("重试") { errorText = nil; rebuildAttempts = 0; attempt += 1 }
                capsuleButton("关闭") { onClose() }
            }
        }
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            Text(title).font(.headline).foregroundStyle(.white)
                .lineLimit(1).padding(.horizontal, 32)
            ProgressView().tint(.white).controlSize(.large)
            Text(PlayerStageText.human(statusText)).font(.footnote).foregroundStyle(.white.opacity(0.85))
            capsuleButton("取消") { onClose() }
        }
    }

    private func capsuleButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .foregroundStyle(.white)
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
    }

    // 中途泵死/卡住信号：截断不当播完；卡住先原地重建续播
    // （rebuildAfterStall 封顶 3 次），耗尽自动路由降档、手动显
    // 错误页（可切内核/重试），不冻在最后一帧续播不了。
    private func watchPump() async {
        guard localURL != nil else { return }
        var lastProduced: Double = -1
        var producedStall = 0
        var lastHead: Double = -1
        var headStall = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // BUG-21 抑制：切后台/锁屏/中断/断网期间供流停滞是预期，
            // 不判供流中断、不降档；恢复由 onResume/scenePhase 重建或自愈。
            // P1-播2：手动暂停（含小窗里暂停）期间贴边缘停滞同理预期，
            // 清零双判计数，恢复播放后重新计时（真死了仍会触发）。
            if interruptionMonitor.suppressesWatchdog
                || UIApplication.shared.applicationState != .active
                || playerPaused {
                producedStall = 0
                headStall = 0
                lastProduced = session?.producedDuration ?? lastProduced
                lastHead = lastPlayerTime
                edgeHint = nil
                continue
            }
            // 双判看门狗（RemuxStallLogic.verdict）：产出停滞 10s
            // （泵/供字节挂住，含 produced==0 首片迟迟不出——旧版
            // produced>0 守卫把这类卡死永久放行）或播放头停滞
            // 12s/直播 8s（产出在涨/数据在前但 AVPlayer 不续播，
            // 旧版只判产出、只能等内层 15s 冻结看门狗且自动路由
            // 直接降档丢续播位）。产出追赶续播位期间播放头不动
            // 只显等待提示不重建；背压产出领先远不触发；finished
            // 不触发。拖越已产出贴边缘等待同样显提示，超时由
            // 双判重建/耗尽降档作出口，不无限死等。
            if let session, !session.isFinished {
                let produced = session.producedDuration
                if produced > lastProduced + 0.1 {
                    lastProduced = produced
                    producedStall = 0
                } else {
                    producedStall += 1
                }
                if abs(lastPlayerTime - lastHead) > 0.1 {
                    lastHead = lastPlayerTime
                    headStall = 0
                } else {
                    headStall += 1
                }
                let verdict = RemuxStallLogic.verdict(
                    headStallSeconds: headStall,
                    producedStallSeconds: producedStall,
                    produced: produced, head: lastPlayerTime,
                    finished: false, paused: false, suppressed: false,
                    isLive: isLive)
                switch verdict {
                case .ok:
                    edgeHint = nil
                case .waitEdge:
                    edgeHint = RemuxStallLogic.edgeWaitHint(
                        produced: produced, head: lastPlayerTime,
                        knownTotal: max(session.duration,
                                        session.hostKnownTotalDuration))
                case .rebuildProducedStall, .rebuildHeadStall:
                    let diag = session.pumpFailureText
                    let hint = expiredHint(session)
                    let reason = verdict == .rebuildProducedStall
                        ? "产出停滞 \(producedStall)s" : "播放头停滞 \(headStall)s"
                    NSLog("[Remux] stall verdict=%@ produced=%.1f head=%.1f attempts=%d",
                          reason, produced, lastPlayerTime, rebuildAttempts)
                    edgeHint = nil
                    session.stop()
                    if rebuildAfterStall(session) {
                            // 原地重建续原位（过期链则宿主重新取链）
                    } else if autoRouted {
                        onFallback()
                    } else {
                        localURL = nil
                        errorText = diag + "，" + reason
                            + " 播放位 \(String(format: "%.1f", lastPlayerTime))s" + hint
                    }
                    return
                }
            }
            if session?.pumpFailed == true {
                let diag = session?.pumpFailureText ?? "重封装供流中断"
                let hint = expiredHint(session)
                let dead = session
                edgeHint = nil
                session?.stop()
                if rebuildAfterStall(dead) {
                    // 原地重建续原位（过期链则宿主重新取链）
                } else if autoRouted {
                    onFallback()
                } else {
                    localURL = nil
                    errorText = diag + hint
                }
                return
            }
            if session?.isFinished == true { edgeHint = nil; return }
        }
    }

    private func start() async {
        // 首轮会话种子续播位：内层 resumeAt/重建基线/preroll
        // 减半同认 lastPlayerTime；重建轮次保留实际播放位
        if attempt == 0, !isLive, lastPlayerTime == 0, startAt > 0 {
            lastPlayerTime = startAt
        }
        session?.stop()
        session = nil
        localURL = nil
        errorText = nil
        statusText = "探测流形态…"
        // 主/音频探测并行（监工FAIL二轮）：旧版串行各 3 秒预算，
        // 分离音轨慢源探测期黑屏最长 6 秒。async let 同发，
        // 总等待 = 两者较慢者（≤3 秒封顶不变）
        async let mainProbeTask = StreamProbe.probe(
            url: url, headers: headers, isLive: isLive)
        async let audioProbeTask: StreamProbeResult? = {
            guard let audioURL else { return nil }
            return await StreamProbe.probe(
                url: audioURL, headers: audioHeaders, isLive: isLive)
        }()
        let probe = await mainProbeTask
        let audioProbe = await audioProbeTask
        if Task.isCancelled { return }
        statusText = probe.reason.isEmpty ? "重封装中…" : "重封装中（\(probe.reason)）…"
        // P1-7 缓冲秒数接重封装现成入口 prerollSeconds：设置值五分之
        // 一钳 6...20 秒（默认 60→12 与旧版一致，续播减半快起播）；
        // 25 秒起播软上限不变，慢源不因大缓冲无限等。直播 preroll
        // 目标恒 0 不受影响。
        let bufSec = UserDefaults.standard.object(forKey: "settings.bufferSeconds") as? Double ?? 60
        let preroll = min(max(bufSec / 5, 6), 20)
        let s = RemuxSession(url: url, headers: headers, probe: probe,
                             audioURL: audioURL, audioHeaders: audioHeaders, audioProbe: audioProbe,
                             isLive: isLive,
                             prerollSeconds: lastPlayerTime > 5 ? preroll / 2 : preroll)
        if !isLive {
            s.onPrerollProgress = { produced, target in
                Task { @MainActor in
                    statusText = "预缓冲 \(String(format: "%.0f", produced))/\(String(format: "%.0f", target)) 秒…"
                }
            }
        }
        s.hostKnownTotalDuration = knownTotalDuration
        session = s
        do {
            // 脱离主线程：建目录/起服务/等首片都在后台，主线程只收结果刷 UI
            let local = try await Task.detached(priority: .userInitiated) { try await s.start() }.value
            if Task.isCancelled {
                s.stop()
                return
            }
            // P1-播3 基线：续播位置（直播 0）；onTime 推进越过后清零重建计数
            rebuildResetBaseline = isLive ? 0 : lastPlayerTime
            playerPaused = false
            localURL = local
        } catch {
            let hint = expiredHint(s)
            s.stop()
            if Task.isCancelled { return }
            if handleExpiredLinkIfNeeded(s) {
                // 宿主重新取链中，不降档不弹错
            } else if rebuildAttempts > 0 && RemuxStallLogic.canRebuild(attempts: rebuildAttempts) {
                // 卡住重建途中会话起不来：继续下一轮重建（计数封顶
                // 3 不空转），不一失败就降档丢续播位。首轮起播失败
                // （rebuildAttempts==0）不走这里，自动路由照旧快降。
                rebuildAttempts += 1
                statusText = "播放卡住，正在恢复…（第 \(rebuildAttempts) 次）"
                attempt += 1
            } else if autoRouted {
                // 自动路由失败不困死：降 Aether（能播优先），手动选才显错误
                onFallback()
            } else {
                errorText = ((error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription) + hint
            }
        }
    }
}
