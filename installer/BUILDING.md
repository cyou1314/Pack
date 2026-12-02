# Pack DMG 构建说明

## 当前构建边界

DMG 由 `installer/build-dmg.sh` 生成。构建脚本会打包：

- 本仓库的 SwiftUI App；
- 本仓库的 Hub 与备份脚本；
- 固定依赖锁对应的 Python 3.12 运行时；
- 外部自研 Engine 的 `headless.cjs`、`gateway-page.js`、`package.json` 与 `Electron.app`。

**Engine 源码目前不在 Pack Git 仓库中，也没有配置 Git submodule。** 默认从 `~/pack-headless-l2` 读取。因此仅克隆 Pack 仓库还不能独立构建完整 DMG；这属于当前发布可复现性缺口，不应通过复制未知版本的 Engine 来绕过。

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

DMG 构建与安装器使用固定 Hub 程序文件白名单，包括五个 collaboration 模块；CI 检查清单一致性。构建预检拒绝缺失/符号链接程序文件，并用打包的 Python 在 staging 中验证模块导入（不初始化数据库或启动服务）。安装器在修改本机安装根目录之前检查程序包，卸载和安全重装检查使用相同白名单。继续采用原有卸载保留数据后重装流程，不提供原地覆盖升级。协作 schema 仍默认不创建；不得将包含已启用协作数据的数据库降级到不支持协作的旧 Hub。

### Experimental browser payload (not included in production DMG)

Browser CI pins the checked-in npm lock and builds an isolated candidate using `stage-browser-candidate.sh NEW_DIRECTORY BROWSER_CACHE NODE_BINARY` with already installed, trusted development dependencies. `browser-payload.py create/verify --payload DIR --lock FILE --revision FULL_COMMIT --architecture arm64` inventories the exact payload and detects changes. Candidate reports explicitly have release_approved:false; do not substitute them for the approved Engine lock or install them on a user's Mac. Independent binary provenance, code-signing, redistribution notices, both target architectures, installer transaction integration and production feature gating remain required.

For opt-in GUI testing only, use `bash app/make-browser-dev-bundle.sh /absolute/new/PackNativeDev.app CANDIDATE_DIRECTORY CANDIDATE_MANIFEST`. It verifies the same revision and local architecture before/after copying and signing, reserves a new destination, and enables the developer-only fixed bundled launch path. No production DMG changes or automatic dependency installation. The bundle shares Pack's existing identity/data; quit normal Pack before opening. The candidate must be explicitly trusted by the developer; ad-hoc signatures are not publisher assurance.

### Explicit collaboration schema migration

The installer deliberately does **not** create the optional collaboration schema. After Pack is installed and the Hub database exists, inspect first with:

```bash
~/.pack/local-hub/python/bin/python3 ~/.pack/local-hub/collaboration_migrate.py --enable-collaboration --dry-run
```

Only after reviewing `status: ready`, explicitly apply with the same command without `--dry-run`. The migration takes a SQLite online snapshot into `~/.pack/local-hub/backups/migrations/`, writes a SHA-256 manifest, verifies the backup with `PRAGMA integrity_check`, then uses one `BEGIN IMMEDIATE` transaction to add the collaboration tables, task-guard triggers and `pack_schema_migrations` v1 marker. Existing Hub tasks/messages/members are not rewritten. Repeat runs verify the marker and required objects and do not create another backup. Failure rolls back the schema transaction and retains the pre-migration snapshot; the tool never auto-restores a backup over a live database. Symlinked/unowned DBs, unsafe SQLite sidecars, incompatible Hub schemas, partial or unversioned collaboration objects fail closed. This is an explicit feature opt-in, not part of install/reinstall. Keep backups through acceptance and never downgrade a DB after enabling the collaboration ledger.

The Hub program-only payload is the explicit 27-file `HUB_PROGRAM_FILES` allowlist in `installer/manager.py`, `installer/build-dmg.sh`, and the two local install/uninstall scripts. It includes the canonical `collaboration_task_adapter.py` and the imported experimental registry modules. The installer verifies the exact allowlist and rejects missing/symlinked files. Staged payload smoke testing uses the canonical ledger's owner and integer member IDs, verifies source provenance and single reservation, and does not enable experimental live collaboration.
