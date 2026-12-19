# MerlinPlayer

个人自用 iOS 播放器：Hamo JS 模块（apiVersion 3）+ 猫源（内嵌 Node）+ Emby + TMDB，
四内核智能路由（Aether / FSPlayer / 重封装 RemuxKit / AVPlayer），弹幕、文件夹网格、
网盘登录（八家）。未签名 IPA，需自签安装（删旧装新）。

## 构建

- XcodeGen 生成工程：`xcodegen generate`（project.yml 为唯一工程定义，版本单源 MARKETING_VERSION/CURRENT_PROJECT_VERSION）
- CI：GitHub Actions `build-ipa`（macos-15 / Xcode 26.3），先跑纯逻辑单测门禁，
  再编未签名 IPA 并发 Release（tag `build-<run号>`，notes 含分支/sha/版本/SHA-256）
- 依赖：AetherEngine 7.83.1（SPM exact）、FSPlayer 1.1.5（SPM binaryTarget）、
  NodeMobile（CI 下载并校验 SHA-256）、自编译裁剪 FFmpeg n8.1.3（ffmpeg-build/）

## 安全边界

- 模块按 env 声明逐项给 Cookie/custom，未声明拿不到；凭据存 Keychain
- 猫源本地服务绑回环 + 随机 token；$http 做 SSRF 拦截（私网/回环/元数据/逐跳重定向）
- 数据文件双槽备份，损坏隔离不覆盖；脚本哈希钉扎变更需二次确认
- 模块与媒体内容由用户自行添加，本应用不提供内容

## 许可证

见 LICENSE（本项目代码）与 NOTICE.md（第三方组件）。
