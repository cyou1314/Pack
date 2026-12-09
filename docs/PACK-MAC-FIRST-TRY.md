# Pack 首次真机试用

从候选提交的 GitHub Actions 下载 macOS 试用包。解压外层 ZIP 后可看到 `Pack.app.zip`、`Hub/`、`SOURCE.txt` 和 `SHA256SUMS`。`SOURCE.txt` 里的 App 与 Hub 提交应一致。试用包使用开发签名，支持 Apple 芯片和 macOS 14 或更新版本。

使用专门的 macOS 测试账号。App 的 Agent 配置、钥匙串和执行记录仍归当前 macOS 用户。测试账号请使用样例资料和独立的 Provider 测试 Key。

## 启动同版测试 Hub

需要 Python 3.12。在解压后的候选包根目录打开终端，先核对归档，再启动测试 Hub。

~~~sh
shasum -a 256 -c SHA256SUMS
ditto -x -k Pack.app.zip .
codesign --verify --deep --strict Pack.app
python3.12 -m venv .trial-venv
.trial-venv/bin/python -m pip install -r Hub/requirements-ci.txt
.trial-venv/bin/python Hub/mac-trial.py "$PWD/Pack-Trial"
~~~

保持该终端运行。Hub 仅监听 `127.0.0.1:8794`，首次创建独立的测试配置、群主和一条样例消息。退出时按 Control-C。以后在相同目录执行最后一条命令可复用测试房间。端口被占用时先确认是哪一个 Hub，测试程序会退出并保留原内容。

## 启动 App 并验收

保持解压目录不变，在另一个终端执行下面的命令。通过 macOS 正常的信任与打开流程启动开发构建。固定地址开关会让这次启动只使用所选 Hub，不跟随发布地址。

~~~sh
PACK_CONFIG_PATH="$PWD/Pack-Trial/config.json" \
PACK_PIN_HUB_URL=1 \
PACK_EXPERIMENTAL_COLLABORATION_UI=1 \
"$PWD/Pack.app/Contents/MacOS/PackApp"
~~~

| 试用步骤 | 通过条件 | 要记录的证据 |
|---|---|---|
| 冷启动 | 正常打开，进入 `pack-main` 后看到样例消息，切页和返回房间时界面状态正确 | macOS 版本、App 提交、房间名 |
| 零费用检查 | 打开「本机协作」，可以看到是否已有可执行 Agent。添加并绑定测试 Agent 后预留任务卡，确认预留、打开任务、审阅和取消均未发出 API 请求 | 任务卡 ID、服务商侧用量 |
| 一次受控执行 | 用一条新的群主消息发起任务，审阅完整请求及预算，再确认执行。用测试 Key 完成一次单 Agent 调用，检查结果、回执模型与用量，然后审阅并发布 | Provider、模型、任务卡 ID、估算及真实费用、消息 ID |
| 退出与恢复 | 关闭 App，停止并重启同一测试 Hub，再打开原任务。应显示原结果和消息 ID，群聊仍只有一份结果 | 原任务卡和消息 ID、重启后用量 |
| 限额与身份 | 另发一条群主样例消息并预留测试任务。用低于基础预留的预算进入审阅，确认没有认领和模型调用。软件提示应指出下一步要检查的设置 | 阻止位置、Hub 状态及调用次数 |

验收证据请去掉凭证、私人资料和完整响应。GitHub Actions 源码与测试记录、真实 Mac 操作记录和正式安装发布记录分别保留。正式分发还需要签名、公证和完整 DMG 验收。
