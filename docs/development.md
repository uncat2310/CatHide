# 猫猫藏藏 · macOS 开发与致谢

[返回首页](../README.md)

## 从源码构建

使用带 macOS 26 或更新 SDK 的 Xcode 和 Swift 6 工具链。应用、OCR 助手和更新助手均使用 Swift，模型由系统 Core ML 执行。

```bash
git clone https://github.com/uncat2310/CatHide.git
cd CatHide
swift test
CATHIDE_PACKAGE_ONLY=1 bash Scripts/build_app.sh
bash Scripts/package_release.sh
```

- `.build/package/CatHide.app` 是应用包，`.build/release-assets/` 包含通用 DMG、ZIP 和校验文件。用 `CATHIDE_BUILD_ROOT` 指定其他构建目录。运行测试时用 `swift test --scratch-path <构建目录>` 复用构建缓存。可将 `CATHIDE_TEST_TMPDIR` 指向已有的可写目录，单独放置测试生成的图片、视频、工作簿和更新包。
- 需要安装时，退出应用后运行 `TARGET_APP_DIR=/Applications bash Scripts/build_app.sh`。未指定目录时，脚本仅在已有且可写的 `/Volumes/ROG/Applications` 安装，其他环境只打包。
- `CATHIDE_SIGN_IDENTITY` 可指定本地签名身份，默认查找 `CatHide Local Signing`。找不到时使用临时签名，重编译后可能需要重新授权，自动安装更新也需要一致的签名身份。

## 许可与致谢

原创代码采用 [MITNC-1.0](../LICENSE)。快捷键录制使用 [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts)（[MIT](../Resources/KeyboardShortcuts-LICENSE.txt)）。本机文字识别使用由 PaddleOCR 和 RapidOCR 模型转换的 Core ML 资源，详见 [来源与修改说明](../Sources/MosaicCore/OCRModels/NOTICE.txt) 和 [Apache 2.0 许可](../Sources/MosaicCore/OCRModels/Apache-2.0.txt)。演示聊天记录和表格为虚构样例。
