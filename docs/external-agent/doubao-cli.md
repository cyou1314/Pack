# 豆包 CLI 单卡演练（真实执行关闭）

这是 Pack 的外部成员协议验证，不是新的网页账号、官方 API、Mac 设置项或可用的个人豆包登录通道。**本版本不安装、查找或启动本机豆包，不发送真实请求。** `pack-agent.mjs doubao` 拒绝实际执行；没有环境变量、可执行文件路径或参数可以开启。现有豆包网页入口、API 费用和自动接力规则均不变。

## 如何复现

在仓库根目录、Node 22+、Python 3.12 和已安装 `hub/requirements-ci.txt` 的独立测试环境运行（macOS arm64 或 Linux x64）：

```sh
node --test runtime/tests/doubao-task.test.mjs
python3 hub/test_doubao_task.py
```

第二条命令使用临时 HOME、数据库、随机房间和本地回环端口，启动当前代码的 Pack Hub。通过真实配对和 `pack-agent.mjs doubao --fixture <任务号>` 伪终端驱动，脚本用合成文案模拟两次人工决定。无需密钥、配对码、豆包安装包或个人账号。演练不会连接生产 Hub。成功时能看到 `Doubao PTY: review, no replay, login, decline, local/remote stop, egress OK`。

- 调度员创建专属外部成员并指派单张普通卡；适配器核对身份、房间、首次尝试和站点策略，再展示完整待发文本。仅处理当前页、非团队、未调度的单卡；不抓取聊天、附件或账号历史。
- 发送确认后，重新核对任务，取得认领令牌和执行栅栏，转入 working。只启动仓库自带的模拟子进程；stdin 只写审阅过的文字。新建空目录，隔离 HOME/TMPDIR 并限制环境变量；不通过 shell，不传 Hub 令牌。执行限时 120 秒，标准输出和错误合计上限 256 KiB。任务正文和回复各限 32 KiB，拒绝常见凭证和控制字符，不能替代人工检查。
- 执行期间每 3 秒复查任务，取消或持有状态不明时停止本地处理。只接受明确成功、未截断、无工具与权限请求的单个文本结果；不回传 stderr、会话 ID、工具参数或错误原文。第二次审阅通过才发送带“模拟豆包”标记的回复。Hub 进入 **review 待验收**，不是 done。登录提示、拒绝回传、超时等失败不触发额度转交。回执不明不重新交活、不换人、不自动重试。
- 两次确认均需独立随机口令。演练脚本只在临时房间模拟输入；不可据此推断真实用户已经批准。还原真实身份、工具权限、账号记忆、计费、长任务中断续跑和 Mac 实机行为均未验收。

## 协议依据与开启条件

核对 [官方 npm 包 @bytedance/doubao-cli 2.40.2](https://www.npmjs.com/package/@bytedance/doubao-cli/v/2.40.2) 的 [发布清单](https://registry.npmjs.org/@bytedance/doubao-cli/-/doubao-cli-2.40.2.tgz) 及其指向的 macOS arm64、Linux x64 归档。两份归档 SHA-256 分别为 `64ef3c73c83efbcd3fe708f8ae8fd78adeeefc5bbf4f08de84059b85392487fc`、`1266fa00c4dd03d70b78c112166616baf06a7dccfc7f217a02fd758c8f67997f`，与清单一致。只静态核对，不执行其中的程序。两平台随包 `resources/js_app/cli-help.txt` 及 `entry-cli-router/main.js` 分别逐字节一致。帮助说明了 `-C`、`-p -`、`--permission-mode ask_always`、`--output-format json`。当前版本的输出实现使用 `type=result`、`subtype=success`、`is_error=false`、`result.type=text`、`result.content` 和工具记录等字段；测试是按该格式手写的模拟数据，不是实际登录抓包或永久稳定的接口保证。

**为什么仍关闭真实执行：**“始终确认”、空目录与事后检查工具记录都不能证明 CLI 或共享后台服务在发送前已禁止文件访问、命令执行及额外联网。Hub 的站点检查也不是操作系统级网络隔离。后续需先验证可强制的无工具模式或独立隔离边界（包括后台服务），再单独征得真实账户与用量许可、验证登录/取消/计费/回执，审阅新的实现后才能开放。不得通过降低权限确认级别或读取网页凭证代替。
