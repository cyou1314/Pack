# Pack Browser Driver (experimental)

Independent, opt-in adapter. Uses Playwright Core 1.65.1 (Apache-2.0) and its matching Chromium, with one persistent profile per Native Account UUID. Does not change the current Muse Engine, install browser dependencies on an end user's Mac, or connect to a real provider. Normal mode uses a visible browser; CI explicitly enables headless mode on a loopback fixture.

The caller must provision a dedicated private (0700), user-owned Pack root, NOT an existing everyday browser data directory. A directory lease rejects duplicate opens across cooperating managers. Ambiguous launch/close failures retain the lease for recovery: do not remove it until the owning process/browser has been confirmed stopped. No account login, credential export, network automation policy, cancellation of active page tasks, process-tree supervision, IPC or App integration yet. Raw context is an internal trusted-code interface, not an Agent tool surface.

The package version is fixed, but registry integrity metadata could not be retrieved here; no package-lock or browser artifact hash is fabricated. The separate experimental CI job installs the exact version and runs a local Chromium smoke test. Release packaging remains blocked until the dependency lock, verified downloads, licensing notices and full lifecycle acceptance are complete.

Run mock tests: node --test runtime/browser-driver/sessions.test.mjs.
Real Chromium smoke (separate dev environment): cd runtime/browser-driver; npm install --ignore-scripts --no-audit --no-fund; node node_modules/playwright-core/cli.js install chromium; node --test chromium.smoke.mjs.

PackApp 的第一阶段原生账号网页会话目前使用 WebKit 的 per-Agent 持久数据分区，不调用本 Browser Driver。Browser Driver 仍是独立实验模块，尚未接入 App、任务调度或 Agent 工具授权；不要把它视为当前原生账号会话的运行时。
