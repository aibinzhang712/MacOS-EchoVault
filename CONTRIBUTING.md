# Contributing to EchoVault

感谢你关注并参与 EchoVault！/ Thank you for your interest in contributing to EchoVault!

## 开发环境要求 / Prerequisites

- Apple Silicon Mac (`arm64`)
- macOS 27.0 或以上 / macOS 27.0 or later
- Xcode 27.0 或以上 / Xcode 27.0 or later
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（可选但推荐：`brew install xcodegen`）

## 构建与离线测试 / Build & Offline Tests

```bash
# 生成工程并执行 Release 构建与本地打包 / Generate project, build Release, and package DMG
./scripts/setup_and_build.sh

# 仅构建应用，跳过 DMG 打包 / Build app only without DMG packaging
SKIP_DMG=1 ./scripts/setup_and_build.sh

# 运行离线回归测试套件（使用合成音频与隔离目录，不影响真实应用与录音）
# Run offline regression suite (synthetic audio & isolated directories)
./scripts/test_offline.sh
```

> **注意 / Note**：请勿将日常使用的磁盘卷传给 `EV_TEST_SECOND_VOLUME`；`disk_full_test.swift` 仅用于带标记文件的专用临时测试镜像卷。

## 提交规范 / Pull Request Guidelines

1. **保持零第三方依赖与原生架构**：EchoVault 完全基于 Swift / SwiftUI / AppKit / Core Audio / AVFoundation 构建，提交 PR 前请避免引入臃肿依赖。
2. **保护实时音频线程**：Core Audio 回调与 `AVCaptureAudioDataOutput` 回调内禁止磁盘 I/O、重锁阻塞或大块内存分配。
3. **验证编译与回归测试**：提交前请确保 `./scripts/test_offline.sh` 与 `SKIP_DMG=1 ./scripts/setup_and_build.sh` 均通过，且编译零警告。
4. **隐私与脱敏检查**：请勿在代码、测试样例、截图或文档中提交本机绝对路径、真实客户名称、个人录音文件或任何密钥信息。
5. **保持改动聚焦**：尽量按单一功能或缺陷拆分 PR，并在描述中说明验证方式与适用范围。

## 许可证 / License

向本仓库提交贡献即表示你同意将你的贡献按照本项目的 [Apache License 2.0](LICENSE) 发布。
