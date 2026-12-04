# Pack 工作流模板

[打开工作流目录](collaboration.json)

Pack 从 `pack-workflows` 分支读取模板。每次运行记录模板 ID、版本和目录文件的 Git 对象 ID，重开旧任务时按该对象恢复。

新增模板时，使用新的 `familyID` 并从 `version` 1 开始。修改模板时，保留原版本，新增一条使用相同 `familyID` 的记录，并将 `version` 加一。默认预算以百万分之一美元计。

| 模式 | `workerCount` | `instructions` 角色 |
| --- | --- | --- |
| `focus` | 0 | `answer` |
| `compare` | 1–2 | `independent-analysis`、`synthesis` |
| `team` | 1–3 | `worker`、`review`、`synthesis` |

这是公开仓库中的模板目录，仅保存可公开复用的角色说明和默认配置。
