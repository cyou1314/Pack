# Pack DMG 构建说明

## 当前构建边界

DMG 由 `installer/build-dmg.sh` 生成。构建脚本会打包：

- 本仓库的 SwiftUI App；
- 本仓库的 Hub 与备份脚本；
- 固定依赖锁对应的 Python 3.12 运行时；
- 外部自研 Engine 的 `headless.cjs`、`gateway-page.js`、`package.json` 与 `Electron.app`。

**`pack-headless-l2` 是基于 Muse4AI 桌面核心构建的 Pack 无头载荷。** Pack 历史施工新增了 `desktop/src/main/headless.ts`，L2 打包脚本以此为入口加入本机会话交接。安装器默认从 `~/pack-headless-l2` 读取这些已构建文件。该派生源码和经审核的实际产物锁仍需固定到发布流程，单独克隆 Pack 或当前 Muse4AI 上游都无法完成这条 DMG 构建链。[无头入口施工记录](../docs/history/HEADLESS-STEP1-BRIEF.md) · [L2 构建说明](../runtime/l2-handoff/README.md) · [Engine 方案](../docs/ENGINE-OPTIONS.md)

## 构建输入

| 环境变量 | 默认值 | 要求 |
|---|---|---|
| `PACK_BUILD_PYTHON_ROOT` | `~/.cache/codex-runtimes/codex-primary-runtime/dependencies/python` | 内含 `bin/python3` 与 `lib/python3.12` |
| `PACK_BUILD_VENV` | `~/.pack/local-hub/.venv` | Python 3.12 venv；`pip freeze` 必须与 `python-requirements.lock` 完全一致 |
| `PACK_BUILD_ENGINE` | `~/pack-headless-l2` | 内含 `app/headless.cjs`、`app/gateway-page.js`、`app/package.json` 和可执行的 `Electron.app`；headless bundle 必须包含 L2 handoff 协议 |
| `PACK_BUILD_ENGINE_LOCK` | `installer/engine.lock.json` | 经确认的 Engine 产物锁；没有锁文件时拒绝构建，不会自动生成 |
| 位置参数 1 | `~/commander-work/Pack-local-installer.dmg` | 输出 DMG；目标路径必须不存在 |

构建需要 macOS、Swift 工具链、`rsync`、`ditto`、`codesign`、`hdiutil` 和 `PlistBuddy`。终端用户安装 DMG 不需要预装 Python 或联网安装 Hub 依赖。

## Engine 产物锁

从已确认的 Engine 源码 commit 构建并准备加密 Electron 后，在独立输出位置创建锁（不可覆盖现有锁）：

```bash
python3.12 installer/engine-lock.py create \
  --engine /path/to/pack-headless-l2 \
  --source-revision "$VERIFIED_SOURCE_COMMIT" \
  --lock /path/to/engine.lock.json
```

`VERIFIED_SOURCE_COMMIT` 必须是实际来源仓库的完整 Git commit ID；工具只检查其格式，不能证明来源真实性。锁记录三个 App 文件 SHA-256、Engine 版本和 Electron 树哈希（文件内容、路径、可执行位、内部相对符号链接）。不记录用户数据、凭证、时间戳、所有者或扩展属性。签名与 Fuse 仍单独验证。锁应经审核后固定到发布仓库；不要在每次构建时重新生成以绕过校验。

目前没有实际外部 Engine 产物可供核验，因此仓库不提供伪造的 `engine.lock.json`。

## 单独核验 Engine 载荷

收到 Engine 产物和已审核的锁之后，可以先在 macOS 上运行：

```bash
PACK_BUILD_PYTHON_ROOT="/path/to/python-3.12" \
PACK_BUILD_ENGINE="/path/to/pack-headless-l2" \
PACK_BUILD_ENGINE_LOCK="/path/to/engine.lock.json" \
bash installer/build-dmg.sh --check-engine
```

预检读取现有文件，验证锁中的 SHA-256、L2 静态标记、Electron Cookie 加密 Fuse 和代码签名，成功时输出锁中的 Engine 源码 commit。这个入口无需 Hub venv，不创建 staging 目录或 DMG。完整构建继续核验 Python 与 Hub 依赖，以及复制到 staging 后的 Engine。

## 执行

```bash
PACK_BUILD_PYTHON_ROOT="/path/to/python-3.12" \
PACK_BUILD_VENV="/path/to/pack-hub-venv" \
PACK_BUILD_ENGINE="/path/to/pack-headless-l2" \
PACK_BUILD_ENGINE_LOCK="/path/to/engine.lock.json" \
bash installer/build-dmg.sh "/path/to/output/Pack-local-installer.dmg"
```

构建脚本会先检查所有输入，并验证 headless bundle 含有 `PACK_L2_SOCKET_DIR`、`handoff.sock` 和 Keychain service 契约；还会检查 Electron Framework 的 Cookie Encryption Fuse 已启用，并验证 Electron bundle 签名。需要准备加密 Electron 时，使用 `runtime/l2-handoff/prepare-electron.py` 生成独立输出，不要修改原始 Electron.app。

构建前及 Engine 复制到 staging 后都执行锁校验。DMG 根目录包含 `engine.lock.json` 和 `BUILD-INFO.txt`，记录 Pack commit、锁中声明的 Engine source revision、Engine package version、L2 静态检查结果和构建时间。锁匹配不等于源码已可复现构建或 IPC 已完成端到端测试。

## 发布前必须补齐

1. 将 Engine 源码仓库纳入组织管理，或以 Git submodule/vendor 方式固定到 Pack。
2. 固定 Engine commit，并把该 commit 纳入 CI 与发布构建。
3. 在 macOS CI 中使用该固定 Engine 运行完整 DMG 构建和安装器验收。

在这三项完成前，Hub / Swift App 的 CI 通过不等于完整 DMG 可以从干净克隆复现。

## 离线检查 Hub 安装清单

`installer/manager.py` 的 `HUB_PROGRAM_FILES` 是 DMG 暂存、安装、重装检查、卸载及源码本地安装脚本共用的程序白名单。Hub 启动依赖 `room_team.py` 以及三个 `collaboration_*.py` 模块。不要将数据库、凭证或其他用户文件加入白名单。

```bash
PACK_PYTHON=python3.12 bash installer/build-dmg.sh --check-hub
python3.12 installer/test_manager_paths.py
```

第一条命令仅在临时目录按 DMG 正式复制逻辑执行 `hub.py init`，不启动服务，退出时清理测试数据库和令牌。第二条在 CI 中另验证漏掉 `room_team.py` 时初始化确实失败，以及安装中断、卸载和重装后的文件归属与数据保留。这些检查不需要 Engine、签名或真实账号，不代表完整 DMG 已构建或通过真机验收。

## 下载后先配对试用包（不执行包内代码）

适用于 GitHub Actions 的 `pack-first-try-ARM64-<commit>` 产物，**不是正式 DMG**。使用受信任的仓库副本和 Python 3.12，在解压之前核对外层 ZIP。请从目标仓库的 Actions 运行页及该次上传日志或产物元数据独立确认：

- 预期提交（完整 40 位）、运行编号和第几次运行。重跑后尝试次数会变化。
- 预期产物的 SHA-256（允许 `sha256:` 前缀）。不能从下载包内的清单反推此值，也不能将内层 `Pack-First-Run.zip` 的摘要用作外层摘要。

```bash
python3.12 -I installer/verify_trial_artifact.py "$DOWNLOADED_ZIP" \
  --sha256 "$ARTIFACT_DIGEST" --commit "$EXPECTED_COMMIT" \
  --run "$RUN_ID" --attempt "$RUN_ATTEMPT"
```

默认显示中文核对结果。追加 `--json` 可得到包含两层摘要及 16 项文件摘要的可保存验收记录。校验失败时以非零状态退出，不输出成功记录；请先核对下载对象与目标运行，勿跳过检查。工具仅支持当前试用包布局，外层及各层展开大小分别限 128 MiB。

校验器先按外部摘要核对原始字节，再在内存中检查内外清单、来源说明、Hub 提交、试用 App 标识与版本、最低系统版本和 arm64 可执行文件头。**不联网、不安装、不运行包内脚本，不验证 GitHub 账号、Apple 签名、公证或真实功能。** 仍须在 Mac 上按试用文档完成签名和启动检查。可用 `python3.12 -I installer/test_trial_artifact.py` 单独运行错包、篡改、缺件及版本不一致回归。
