# Freefall 本地模型前置门①：真实适配器，模拟服务

本阶段不运行模型，不读真实屏幕，不改 Pack 或安装包。固定 Freefall 0.2.0 [3353e626…](https://github.com/walidboulanouar/freefall/tree/3353e6265c6103ae8f437257df86f4077e17bda8)，只暂存 12 个核验过的源文件及 [MIT 许可](https://github.com/walidboulanouar/freefall/blob/3353e6265c6103ae8f437257df86f4077e17bda8/LICENSE)。依赖只取上游 [brain-lock](https://github.com/walidboulanouar/freefall/blob/3353e6265c6103ae8f437257df86f4077e17bda8/scripts/brain-lock.txt) 中 HTTPX 所需七项，逐条用相同哈希，禁止源码构建和未锁依赖。CI 下载的是校验轮子，不登录任何模型服务。

- 同一个 [Pack 合成 JPEG](freefall-offline-samples/pack-local-ocr-sample.jpg)，经真正上游兼容 Provider 组包、分段 SSE 解析和输出；替换的只有 HTTP 客户端接缝。MockTransport 核验恰一份内联 JPEG、固定提供器 ID/路径/消息，没有认证、工具、Cookie 或其他来源。这里没有实际监听的服务端。
- URL 仅允许字面 `127.0.0.1:11434/v1`。客户端忽略环境代理、禁重定向，所有非 200 和错误媒体类型拒绝；注入假的危险环境变量也不能改路换密钥。审计钩子拒绝真实网络与外部程序，不尝试云端或账户回退。
- 上游 SSE 解析本身可能接受 EOF，也只提取混合事件的 content。这里在**模拟入口外层**先检查有且只有一个末尾 `[DONE]`，拒绝截断、终止后还有数据、重复字段、同帧 content + tool_calls、非文字事件和超限。原始上游源码与组包/解析路径保持不变，这不是完整的生产 SSE 网关。
- 唯一许可的固定字面标签成为演练回执，不读取、执行或转发模型指令；不导入采集、麦克风、执行器、语音或 CLI。

没有真实模型推理证据，不能称作完整 Freefall 接入。下一门仍需独立批准的离线模型环境、核验运行时与权重、随机合成图及外网为零的操作证据；Pack 现有截图识字仍由 Apple Vision 提供。
