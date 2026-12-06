# 声流 ShengLiu

**Fully local. Easy to use. Faithful to what you say.**

**完全本地，轻松上手，忠实记录你说的话。**

声流是 Apple Silicon Mac 上的中英混合语音输入工具。按 **Control + Option + 空格** 开始说话，文字出现在当前输入框，再按一次结束。

- **完全本地** — 下载好 App 后，语音识别和句子整理都在 Mac 上运行。本地模式可断网使用，音频与文字留在本机。
- **轻松上手** — 安装包附带运行环境和模型，自动安装器负责下载与校验。完成首次系统授权后，按快捷键就能说。
- **忠实原话** — 保留中英混合、你的用词和语序。句子整理只调整标点、大小写，以及有限的重复和犹豫词；改动未通过内容保留检查时采用原转写。也可以关闭整理。

[下载安装器](https://github.com/Essoz/ShengLiu/releases/download/v0.1.13/ShengLiu-Installer-v0.1.13.zip) · [全部下载与发布说明](https://github.com/Essoz/ShengLiu/releases/tag/v0.1.13)

**当前为 v0.1.13 预发布。** 修复 0.1.12 的外部输入框句尾选区回归；旧版用户请升级。新版已完成编译和打包检查。句子整理的实际质量、延迟、内存峰值和浏览器兼容性仍需要更多使用反馈。

## 功能

- 本地 Qwen3-ASR 1.7B / 0.6B，8-bit 量化，可在设置中选择。
- 本地 Qwen3 0.6B、4-bit 句子整理，调整标点、大小写及有限的重复和犹豫词。
- 练习本可以修订本次语音的末尾。外部输入框在停顿整理完成后追加粘贴，不依赖设置句尾选区。
- 中英混合保留原文。整理结果须通过词序和内容保留检查，未通过时采用原转写。
- 可拖动、可关闭的悬浮窗。macOS 26+ 使用 Liquid Glass。
- 英文专名拼写设置、练习本，以及可选的阿里云千问实时 API。

## 安装

需要 Apple Silicon Mac。应用编译目标为 macOS 14+，各旧版系统的兼容性尚未逐一验证。构建应用需要 macOS 26 SDK 或更新版本，以编译 Liquid Glass 界面。

下载 [ShengLiu-Installer-v0.1.13.zip](https://github.com/Essoz/ShengLiu/releases/download/v0.1.13/ShengLiu-Installer-v0.1.13.zip)，解压后双击 **Install-ShengLiu.command**。安装器会打开终端，自动下载、校验完整 App，并安装到 `~/Applications/ShengLiu.app`。下载阶段需要联网和约 12 GB 临时空间，已有安装会先保留为备份。

随后从 Applications 打开声流，完成麦克风和辅助功能授权。完整 App 随附 Python、两个语音模型和文字整理模型，占用约 3.8 GiB 磁盘，运行本地模式时可以断网。实际识别仍可能有误，尤其是专名和长句。

### 手动下载

完整包以 ZIP 分卷提供。将当前版本所有附件下载到同一目录，在终端运行下面的命令，或使用仓库中的安装脚本自动下载、校验和安装。

```sh
cat ShengLiu-v0.1.13-macos-arm64.zip.part* > ShengLiu-v0.1.13-macos-arm64.zip
shasum -a 256 -c SHA256SUMS
ditto -x -k ShengLiu-v0.1.13-macos-arm64.zip .
```

将解压出的 ShengLiu.app 放到 Applications。应用及安装器尚未经过 Apple 公证，App 采用 ad-hoc 签名，macOS 可能阻止首次打开。请参阅 Apple 的 [安全打开 Mac 应用说明](https://support.apple.com/en-us/102445)。

也可以在终端下载安装脚本并运行。

```sh
curl -fL https://github.com/Essoz/ShengLiu/releases/download/v0.1.13/install-release.sh -o install-release.sh
bash install-release.sh
```

## 使用

1. 在菜单栏打开声流设置，选择本地识别，保存设置。
2. 点击目标文本框，按 **⌃⌥空格** 开始录音。
3. 正常说话。浮窗连续显示识别草稿，停顿时进行本地整理，再追加到外部输入框；练习本支持草稿修订。
4. 再按 **⌃⌥空格**，或点击浮窗的停止按钮，补全并结束。

滚动页面可以继续录音。点击其他位置、手动打字或切换应用会停止写入。浮窗的关闭按钮会先结束当前输入。菜单中可复制最近识别结果。

在设置里关闭「本地句子整理」可使用原先的流式确认方式。需要固定语言时可选择「中文为主」或「English」。默认使用「自动 · 中英混合」。

## 隐私与资源

本地模式的音频和转写在内存中处理，正常使用不保存录音或转写日志。API Key 存在 macOS 钥匙串中。选用千问 API 时音频会发送至配置的阿里云服务，需自行提供 API Key 和工作空间 ID。

两个语音模型每次加载一个，文字整理模型按需加载。应用监控原生进程与识别进程的内存，接近约 5 GB 时停止并释放模型。这是预算监控，实际峰值仍需测量。默认空闲 30 秒后释放模型，可改为 5 分钟。

输入兼容性依赖目标应用提供的辅助功能接口。24 秒音频窗口的边界、很长的句子、专名以及中英切换仍可能影响识别和断句。兼容粘贴有一次有条件的补发，浏览器异常延迟仍可能造成重复。

## 从源码构建

安装 Xcode Command Line Tools（macOS 26 SDK 或更新）和 [uv](https://docs.astral.sh/uv/getting-started/installation/)，然后运行以下命令。首次准备需要联网下载固定版本的 Python 依赖和模型。

```sh
git clone https://github.com/Essoz/ShengLiu.git
cd ShengLiu
bash setup.sh
```

产物位于 `dist/ShengLiu.app`，缓存位于 `.build/`。准备好运行环境后，修改 Swift 或 Python 源码可运行 `bash build.sh` 重新打包。构建脚本不会启动 App。

开发检查入口为 `bash test.sh`。这些检查覆盖部分文本、焦点、剪贴板和音频处理逻辑，不构成真实语音准确率或跨应用兼容性评测。首次公开发布没有重新运行测试或进行干净机器安装验证。

## 模型与许可证

声流源码采用 MIT 许可证。模型和运行依赖分别遵循原项目许可证，版本与来源见 [第三方说明](THIRD_PARTY_NOTICES.md)。模型下载固定到 commit，依赖版本记录在两个 `requirements.lock` 文件中。
