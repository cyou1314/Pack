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

## 检查挂载后的安装镜像

挂载 DMG 后，从其根目录运行 `bash ./install.command --check`。检查读取包内的 Hub 文件、Python 版本与依赖、App 的安装标识和本机架构，校验 App 与 Electron 的签名、Engine 产物锁、无头入口、L2 标记及 Electron Cookie 加密 Fuse。成功后输出架构和锁中记录的 Engine 源码 commit。架构检查由包内 Python 完成，签名使用 macOS 自带的 `codesign`。该入口不创建安装目录和 LaunchAgent，也不连接服务。

正常安装在写入本机状态前执行同一检查。Engine 复制到目标目录后、服务启动前，再核对锁、架构、签名和 Fuse。DMG 构建在生成镜像前先对 staging 执行检查。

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


## 群聊协作模块打包

完整打包使用固定的 Hub 程序白名单，构建前核验所有白名单文件，复制后用包内 Python 验证 Hub 与协作模块可从 staging 导入。独立 Engine 预检只核验 Engine 载荷。卸载与安全重装用同一程序清单，并保留数据。协作 Schema 的适用范围见下方兼容说明。

### Experimental browser payload (not included in production DMG)

Browser CI pins the checked-in npm lock and builds an isolated candidate using `stage-browser-candidate.sh NEW_DIRECTORY BROWSER_CACHE NODE_BINARY` with already installed, trusted development dependencies. `browser-payload.py create/verify --payload DIR --lock FILE --revision FULL_COMMIT --architecture arm64` inventories the exact payload and detects changes. Candidate reports explicitly have release_approved:false; do not substitute them for the approved Engine lock or install them on a user's Mac. Independent binary provenance, code-signing, redistribution notices, both target architectures, installer transaction integration and production feature gating remain required.

For opt-in GUI testing only, use `bash app/make-browser-dev-bundle.sh /absolute/new/PackNativeDev.app CANDIDATE_DIRECTORY CANDIDATE_MANIFEST`. It verifies the same revision and local architecture before/after copying and signing, reserves a new destination, and enables the developer-only fixed bundled launch path. No production DMG changes or automatic dependency installation. The bundle shares Pack's existing identity/data; quit normal Pack before opening. The candidate must be explicitly trusted by the developer; ad-hoc signatures are not publisher assurance.

### Collaboration schema compatibility (integration branch)

The current Hub initializes the canonical owner-scoped metadata ledger and immutable blocked task links. The previous #52 v1 ledger is preserved verbatim as `collaboration_legacy_v1.py` for offline migration analysis and isolated synthetic regression rehearsals only. It is a different schema, not an upgrade to the canonical ledger. Do not run its migration on a production Hub database. The legacy migration CLI refuses apply; a dry run reports compatibility without writing. Normal Hub init and serve reject the old or mixed schema; the internal Python rehearsal entry used by the legacy tests is not a CLI, environment flag or MCP tool. No live executable collaboration is enabled by the adoption branch.

The Hub program-only payload is the explicit 28-file `HUB_PROGRAM_FILES` allowlist in `installer/manager.py`, `installer/build-dmg.sh`, and the two local install/uninstall scripts. It includes the canonical `collaboration_task_adapter.py`, frozen compatibility code and experimental registry modules. The installer verifies the exact allowlist and rejects missing/symlinked files. Staged payload smoke testing exercises the canonical ledger's owner/source/member provenance and single reservation. The historical v1 migration, dispatch and MCP tests run separately on disposable synthetic databases; they do not certify an upgrade of a real database or live activation of the experimental path.
