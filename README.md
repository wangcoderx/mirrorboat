# 镜舟 · 大文件上传器

镜舟是一个本地原生 macOS 应用，用于可视化运行和监控 `ossutil` 大文件分片上传。

## 安全边界

- 只复用本机已经配置好的 `ossutil`。
- 不读取、不显示、不保存 AccessKey ID 或 AccessKey Secret。
- 不会自动删除 OSS 文件或未完成分片。
- 暂停只终止本应用启动的上传进程，已上传分片和本地断点会保留。

## 默认上传参数

- 分片大小：64 MiB
- 单文件并发：4
- 大文件阈值：100 MiB
- 断点目录：`~/Library/Application Support/MirrorBoat/checkpoints/`

## 使用

1. 从源码构建或双击“镜舟.app”。
2. 确认本地文件和 OSS 目标。
3. 先点“核对”查看现有分片任务。
4. 点“开始上传”。
5. 等状态显示“上传完成”并且完整文件大小与本地一致。

如果 macOS 首次打开时提示无法验证开发者，请在 Finder 中右键应用并选择“打开”。本应用由本机编译并使用 ad-hoc 签名，没有联网安装额外组件。

## 本地构建

需要 macOS 13+、Xcode Command Line Tools 和已配置的 ossutil。

```bash
bash build.sh
open build/镜舟.app
```

公开版本初始路径为空，请主动选择本地文件并输入目标 OSS 地址。
