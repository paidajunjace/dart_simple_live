# 本 Fork 的现状与维护说明

上游：[xiaoyaocz/dart_simple_live](https://github.com/xiaoyaocz/dart_simple_live)（master，最后上游提交 2026-08-27）
本仓库：`paidajunjace/dart_simple_live`，**以斗鱼（douyu）为主线做过深度改造**，不再跟随上游自动同步。

---

## 1. master 现在是什么状态（2026-12-10 重整）

合并前仓库里躺着 5 条互不相干、历史互相孤立（彼此 `unrelated histories`）的分支，无法 merge，只能各自看：

| 分支 | 最后提交 | 内容 | 处置 |
|---|---|---|---|
| `fix/douyu-seamless-renew` | 2026-11-25 | **最完整的一条线**：斗鱼续流、双槽无缝换源、音频修复、Windows 出包、弹幕回前台修复 | **提升为 master**（1.11.21 → 1.12.0） |
| `build/windows-pc` | 2026-11-23 | Windows PC 出包 + Xposed 取证模块 | 已被上一条线包含，删除 |
| `ci/core-douyu-hardening` | 2026-11-18 | `DouyuPlayParser` 纯函数解析器 + 单测 + CI 门禁 | **代码已移植进 master，删除分支** |
| `fix/debug-log-export` | 2026-11-18 | 调试日志导出合并磁盘/内存日志 | 已被主线包含，删除 |
| `fix/android-audio` | 2026-11-18 | 音频设备起不来不再静默 | 已被主线包含，删除 |

`master` 的历史因此是一次「换轨」：新 master 的根提交是原 fork 的起点提交，与旧 master 的 22 个 commit 不共享祖先。旧 master 已打标签 **`rollback/pre-consolidation-master`**，任何时候可以取回。

```bash
git fetch --tags
git checkout -B master rollback/pre-consolidation-master   # 一键回到重整前
```

## 2. 本次做了哪些优化

1. **解析逻辑与网络解耦**：`simple_live_core/lib/src/douyu/douyu_play_parser.dart`
   `getH5Play` 的响应解析抽成纯函数 `DouyuPlayParser.parseUrl / describeError`，`douyu_site.dart` 的 `getPlayUrl` 改为调用它。
   收益：解析顺序（`rtmp_url` → `mixed_url` 混合流 → `av1_url`）可以离线单测，改坏了 CI 立刻红，不必真连斗鱼。
2. **补上真正的测试**：`simple_live_core/test/douyu_play_parser_test.dart`（85 行，覆盖 HTML 反转义、尾斜杠去重、mixed 回退、错误描述）。
3. **CI 重建**：
   - 新增 `core-ci.yml`：`dart analyze`（error 即失败）+ **离线**单测 `douyu_play_parser_test.dart` 作为门禁；
     原有 `simple_live_core_test.dart` 是联网集成测试（bilibili 弹幕、douyin 分类/搜索），在托管 runner 上会随机红，
     已降级为 `continue-on-error` 的观察项，不再误伤门禁。
   - `flutter-analyze.yml`：固定 Flutter **3.38.3**（原 `3.38.x` 会随上游漂），先 `core` 再 `app` 的 pub get，push 到 `master` 也触发。
   - 所有构建流水线加 `concurrency` + `cancel-in-progress`，同一分支连推不再排队烧机器。
   - 打包流水线新增 `v*` 标签触发（原来只有 `douyu-v*`）。
4. **版本号**：`1.11.21+11121` → `1.12.0+11200`，作为这次重整的基线。

## 3. 已知的分支遗留问题

- **`tools/xposed/`** 下的 Xposed 取证模块（`com.yg.didchange`）在主线里被整体删除过又重建过，`build-xposed-module.yml` 仍在，但 `tools/xposed/` 是「桩 + apksigner 自建」路线，依赖仓库内 `api-82.jar`。这条线只服务于斗鱼取流取证，日常构建不需要，**打 APK/Windows 不依赖它**。
- **`simple_live_console/pubspec.lock`** 被多个分支反复带进来，是 501 行的 lock 噪音，与 app 构建无关。
- **`dynamic_color`（锁 1.8.1）、`auto_orientation_v2`（锁 2.3.8）** 是当年为绕 KGP 2.1.0 的兼容性锁的版本，注释已写在 pubspec 里。升 Kotlin/AGP 之前不要动这两个。

## 4. 常用命令

```bash
# 只验证核心库（最快，不需要 Flutter）
cd simple_live_core && dart pub get && dart test

# 安卓侧载包
cd simple_live_app && flutter pub get && flutter build apk --release --split-per-abi

# Windows 桌面版
cd simple_live_app && flutter config --enable-windows-desktop && flutter build windows --release
```

CI 入口：`Actions → core-ci / flutter-analyze / build-douyu-apk / build-windows-pc`。
打标签即出包：`git tag v1.12.0 && git push origin v1.12.0` → 同时产出 APK（分 ABI）与 Windows 目录包。
