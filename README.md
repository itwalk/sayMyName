# SayMyName

[English](README.en.md) | 简体中文

离线优先、隐私友好的原生 macOS 菜单栏语音输入工具。

> **v0.1.0-alpha · Apple Silicon · macOS 14 及以上**

> 社区版使用临时签名，没有 Developer ID，未经 Apple 公证。首次启动可能被 macOS 拦截。

## 下载与安装

从 [GitHub Releases](https://github.com/itwalk/sayMyName/releases) 选择 **SayMyName-0.1.0-alpha-arm64.dmg** 和同名的 `.dmg.sha256`。若发布页尚未提供该文件，可[从源码运行](#从源码运行)。源码 ZIP 需要自行编译。

![安装示意图：拖到应用程序、核实安全提示、下载语音模型并授权](docs/install/zh.svg)

1. **核对下载。** 确认仓库和版本可信。将两个文件放在「下载」目录，打开终端运行下方命令，文件名应与发布页一致。结果应为 `OK`。校验可以发现文件变化，无法验证发布者身份。
2. **复制应用。** 双击 DMG，把 SayMyName 拖到 Applications，推出磁盘映像，从「应用程序」启动。镜像内的 `START-HERE.html` 可离线查看。
3. **处理安全提示。** 若系统仅提示开发者身份无法验证，确认来源可信后，在尝试打开后一小时内前往「系统设置 → 隐私与安全性」，找到 SayMyName，点「仍要打开」并按提示验证。受管理的 Mac 可能禁止此操作，请联系管理员。[Apple 安全提示说明](https://support.apple.com/zh-cn/102445)
4. **开始听写。** 在菜单栏点击波形图标，按[首次使用](#首次使用)下载一个模型并授权。使用右 Option 需输入监控，改用 ⌥ + 空格可免除此权限。仅本地模式无需账号和 API 密钥。

```sh
cd ~/Downloads
shasum -a 256 -c SayMyName-0.1.0-alpha-arm64.dmg.sha256
```

**校验不符、系统提示文件损坏或检测到恶意软件时，请停止安装。** 无需关闭 Gatekeeper 或移除隔离属性。升级时先退出旧版，再替换「应用程序」中的副本。若无法唤起或粘贴，重新检查麦克风、辅助功能及输入监控权限，按提示退出并重新打开应用。

## 特性

- 默认快捷键为**右 ⌥ Option**：按住说话、松开粘贴，双击锁定免按住录音。可在设置的「Trigger」中切换预设（`⌥ + Space` 免输入监控权限、右 ⌘、F5、Fn）或自定义快捷键，并选择触发模式（按住/双击锁定、点按切换、仅按住、仅双击）。
- SenseVoice Small int8 本地中英混合识别，音频不离开 Mac。
- WhisperKit 支持自动检测或指定中文、英文。
- 本地清理语气词，并统一输出简体中文。
- 智能润色：Smart 模式检测口误自纠（“三点不对四点”）与连续重复短语，无视长度阈值触发 LLM；LLM 基于完整原文判断，而非删残文本。
- 个人词典：专有名词作为 LLM 术语提示；错词替换规则在本地确定性执行（最长优先、单遍扫描、防级联），纯本地模式同样生效，支持 JSON 导入导出。
- 转写历史：默认仅内存保留最近 20 条，菜单栏支持复制 / 重贴 / 加错词替换；可选本机持久化（0600 权限 + 保留策略 + 一键清空）。
- 按应用切换风格：内置「通用 / 代码与终端 / 即时聊天 / 文档与邮件」四套模板，绑定应用后自动切换 Prompt 与润色模式，聊天应用可自动去句末句号。
- 5 分钟长录音：SenseVoice 经 Silero VAD 按自然停顿分段解码（无停顿 25 秒强制切分 + 0.3 秒重叠去重），WhisperKit 30 秒滑窗；录音悬浮条实时计时，最后 15 秒变色提醒。未安装 VAD 模型时自动回落 60 秒上限。
- LLM 超时保护：超时可配 2–30 秒，并按文本长度动态兜底（`max(配置值, min(30, 3 + 字数/40))`），长文润色不再过早降级。
- 说完即译：菜单栏一键切换目标语言（英/日/中/德），整段听写后由 LLM 翻译并粘贴，不强制转回简体中文；Local-only 模式自动停用。
- 选区语音改写（实验性）：独立快捷键按住说指令（如“改正式一点”），松开后改写当前选中文本。仅读取 AX 选中文本（不碰剪贴板），派发前二次校验焦点与选区；校验失败改为复制结果，绝不误覆盖。需在设置中明确开启（含外发范围说明），Local-only 模式不可用。
- 支持 DeepSeek、Ollama 和其他兼容服务。
- 智能调用、始终润色和纯本地三种模式；接口失败时自动使用本地结果。
- API Key 保存于 macOS 钥匙串，录音不落盘。默认在内存中保留最近 20 条记录，退出后清空。
- 若原应用已退出或切到后台，自动粘贴会停止。可在菜单栏选择「Copy recent transcript」手动复制。
- 原生 Swift 6、SwiftUI 和 AppKit，不依赖 Electron。

## 工作原理

```text
录音快捷键 → AVAudioEngine → SenseVoice/WhisperKit → 本地文本清理
                                              ↓（可选）
                                    OpenAI 兼容 LLM 润色
                                              ↓
                                  剪贴板 + Command-V 注入
```

SenseVoice 通过 App 内嵌的 sherpa-onnx 和 ONNX Runtime 直接运行，不需要
启动 Ollama。Ollama 仅在用户选择它作为可选文字润色模型时才需要运行。

更多实现细节见 [架构文档](docs/ARCHITECTURE.md)。

## 系统要求

- macOS 14 或更高版本
- Apple Silicon Mac
- 从源码编译时需支持 Swift 6 的 Xcode
- SenseVoice 模型约 228 MB 的磁盘空间

## 从源码运行

1. 用 Xcode 打开 `SayMyName.xcodeproj`。
2. 等待 Swift Package Manager 解析依赖。
3. 在 Target → Signing & Capabilities 中选择自己的开发团队；必要时换成唯一
   Bundle Identifier。
4. 运行 SayMyName，跟随首次使用引导。

## 首次使用

1. 在引导中选择 SenseVoice Small（推荐）或 WhisperKit。阅读模型条款并勾选同意，点击「下载并安装」。下载和解压需要额外临时空间。
2. 允许麦克风和辅助功能。默认右 Option 还需要输入监控。也可改用 ⌥ + 空格，点按开始，再按结束。
3. 按提示说一句话，或点击「开始录音」再点击「结束并转写」。本次试说不会粘贴、写入历史或发送给 AI。
4. 点击「完成」即可保持仅本地模式。打开任意文本编辑器，按住右 Option 说话，松开输入。
5. 可选 AI 功能支持 DeepSeek、OpenAI、Ollama 和自定义地址。选择智能或始终润色，填入实际模型与密钥后测试连接。Ollama 需另行启动并安装语言模型。

已有用户保留原设置，可从菜单栏「使用引导…」重新进入。设置中的「本地语音识别」支持重试、重装及移到废纸篓。旧版 WhisperKit 共享缓存只读，不会随应用管理的模型删除。Whisper 可选 Tiny、Base、Small、Medium 和 Large v3 Turbo，首次运行可能另行下载分词器。大模型的速度和中文准确率尚未做本机对比测试。

如果偏好终端，可在阅读并接受模型条款后运行 `scripts/install-sensevoice.sh --accept-model-license`。正常使用无需执行脚本。

SayMyName 是 Agent 菜单栏应用，不显示 Dock 图标。启动后请在屏幕右上方寻找
波形图标；录音时屏幕下方会显示提示条。按住说话时提示条延迟约 130 毫秒出现，误触短按不会闪屏。组合键误触（如 `⌥ + ←`）会静默取消本次录音；免按住录音时可按 `Esc` 或点击提示条上的按钮取消。

## SenseVoice 模型

安装脚本从 sherpa-onnx 官方 Release 下载以下模型：

`sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17`

安装位置：

```text
~/Library/Application Support/SayMyName/Models/sensevoice-small-int8/
├── model.int8.onnx
├── tokens.txt
├── silero_vad.onnx
└── MODEL_LICENSE_REFERENCE.txt (if supplied)
```

脚本会验证文件 SHA-256：

```text
model.int8.onnx  c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51
silero_vad.onnx  9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6
tokens.txt       f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc
```

官方下载与模型说明见
[sherpa-onnx SenseVoice 文档](https://k2-fsa.github.io/sherpa/onnx/sense-voice/pretrained.html)。

模型来源及署名见[第三方声明](THIRD_PARTY_NOTICES.md)。请先阅读 [SenseVoiceSmall 模型许可](https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE)。

## LLM 润色配置

请填写最终服务地址。仅支持 HTTPS 或本机回环 HTTP，禁止重定向和 URL 内的凭据、查询参数及片段。更换地址后需为新地址重新保存密钥。

SayMyName 请求 `${Base URL}/chat/completions`，使用 Bearer API Key 和非流式
OpenAI Chat Completions JSON。

| 服务 | Base URL | Model 示例 | API Key |
| --- | --- | --- | --- |
| DeepSeek | `https://api.deepseek.com` | `deepseek-flash` | DeepSeek API Key |
| Ollama | `http://127.0.0.1:11434/v1` | 本机 `ollama list` 中的名称 | 填写任意非空值，如 `ollama` |
| 智谱标准 API | `https://open.bigmodel.cn/api/paas/v4` | 账户可用的 GLM 模型 | 智谱标准 API Key |

远程接口必须使用 HTTPS；只允许 `localhost`、`127.0.0.1` 和 `::1` 使用 HTTP。
本地模型冷启动时可把超时设置为 10 秒。测试时可先选择“Always refine”，确认后
再切回“Smart LLM”。

## 隐私

- 录音只在内存中处理，不写入音频文件。
- 可选历史保存在本机未加密的 JSON 文件中。
- LLM 请求会附带词典提示。润色发送草稿和提示词，翻译发送听写内容，选区改写发送选中文字和口述指令。连接测试只用固定测试内容。
- 选择“Local only”可避免向任何 LLM 接口发送文字。

完整说明见 [PRIVACY.md](PRIVACY.md)。

## 命令行构建

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project SayMyName.xcodeproj \
  -scheme SayMyName \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build
```

社区版需按[发布指南](docs/RELEASING.md)生成，以排除语音合成代码并打包第三方许可。默认 Xcode 产物仅供本机开发。

## 已知限制

- 目前只保存一套 LLM 接口配置，尚不支持多供应商配置档案。
- SenseVoice 当前通过 ONNX Runtime CPU provider 推理，未使用 ANE。
- 没有自动更新机制，也没有经过公证的安装包。
- 权限与代码签名身份关联，重新签名或更换 Bundle Identifier 后可能需要重新授权。

## 参与项目

提交代码前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。安全问题请参考
[SECURITY.md](SECURITY.md)，第三方组件和模型说明见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 许可证

SayMyName 源码采用 [MIT License](LICENSE)。第三方依赖和模型不受该许可证覆盖。
