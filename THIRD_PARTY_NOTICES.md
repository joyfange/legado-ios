# 第三方许可

小浣熊阅读（项目仓库：<https://github.com/Aminark/legado-ios>）由 Aminark 维护。本项目的新增与修改部分以 GNU GPL v3 提供；第三方材料保留其原版权与适用许可。根目录 [LICENSE](LICENSE) 是完整 GPL v3 文本。

## 阅读 Legado

- 项目：<https://github.com/LegadoTeam/legado>。
- 许可：GNU General Public License v3，完整文本见 [Legado-LICENSE.txt](App/Resources/Legado-LICENSE.txt)。
- 材料：部分业务模块、默认 TXT 目录规则 [txtTocRule.json](App/Resources/txtTocRule.json) 和 HTTP TTS 配置 [httpTTS.json](App/Resources/httpTTS.json)。两份配置对应 `app/src/main/assets/defaultData/` 下的同名文件，原作者署名保留在配置中。
- 版权归 Legado 原作者及其贡献者。Aminark 于 2026-10-13 起修改应用品牌、界面与公开文档；后续修改日期和内容见 [CHANGELOG](CHANGELOG.md) 与 Git 历史。

## SwiftSoup

- 项目：<https://github.com/scinfu/SwiftSoup>。
- 用途：HTML 与 CSS 解析。
- 许可：MIT，完整版权及许可见 [SwiftSoup-LICENSE.txt](App/Resources/SwiftSoup-LICENSE.txt)。

## Kanna

- 项目：<https://github.com/tid-kijyun/Kanna>。
- 用途：XPath 解析。
- 许可：MIT，完整版权及许可见 [Kanna-LICENSE.txt](App/Resources/Kanna-LICENSE.txt)。

## ZIPFoundation

- 项目：<https://github.com/weichsel/ZIPFoundation>，固定版本 `0.9.20`；iOS 工程使用 [Vendor/LegadoZIPFoundation](Vendor/LegadoZIPFoundation/README.md) 中的原版源码，避免与 Readium 的异步 ZIP 分支产生 SwiftPM 包标识冲突。
- 用途：按需读取 EPUB ZIP 容器与校验资源 CRC。
- 许可：MIT，完整版权及许可见 [ZIPFoundation-LICENSE.txt](App/Resources/ZIPFoundation-LICENSE.txt)。

## Readium EPUB 阅读组件

- 项目：<https://github.com/readium/swift-toolkit>，固定版本 `3.8.0`，兼容 iOS 15。
- 用途：渲染 EPUB 的 XHTML/CSS、SVG、内嵌插图、表格、目录与阅读位置。
- 许可：BSD-3-Clause。随 App 使用的 Zip、Readium Fuzi、Readium ZIPFoundation、CryptoSwift、DifferenceKit 的完整版权及许可一并收录在 [Readium-LICENSE.txt](App/Resources/Readium-LICENSE.txt)，可在 App「关于 → 开源许可」中查看。
- 随阅读组件分发的 OpenDyslexic、iA Writer Duospace、AccessibleDfA 字体保留原始资源，版权及许可说明一并收录在上述许可文件中。
- iOS 依赖版本和来源由 Xcode 工程内的 `Package.resolved` 锁定；未使用 Readium LCP 或云端解密服务。

## Yuedu-reader（MOBI / AZW3 转换、漫画与 PDF 阅读器、有声书与 JSON 电子书导入）

- 项目：<https://github.com/CHANG-JUI-LIN/Yuedu-reader>。
- 用途：导入 MOBI / AZW3 / AZW / PRC 时转成 EPUB。移植的文件在 [Sources/LegadoCore/MOBI](Sources/LegadoCore/MOBI)（`MOBIFile`、`MOBIHeaders`、`MOBIIndex`、`MOBIMetadata`、`MOBIByteReader`、`PalmDOCDecompressor`、`MOBI6Converter`、`KF8Converter`、`MOBIMarkupNormalizer`、`MOBIConvertedBook`、`MOBIEPUBWriter`、`EPUBPackageArchive`、`MOBIZlib`），已去掉 Yuedu 的应用依赖（日志、性能追踪、本地化、书库），ZIP 写入改用 ZIPFoundation 0.9.20 的同步接口。
- 用途（漫画与 PDF 固定页阅读器）：CBZ / ZIP 漫画和 PDF 原样导入，用移植自 Yuedu-reader 的固定页阅读器阅读。
  - [Sources/LegadoCore/LocalBook/LocalMangaArchive.swift](Sources/LegadoCore/LocalBook/LocalMangaArchive.swift)：移植自 `Modules/Core/Comic/LocalMangaArchive.swift`（漫画页挑选与自然排序、跳过 `__MACOSX` 和隐藏文件、`ComicInfo.xml`、按页从压缩包读取的共享读取器），ZIP 读取改用 ZIPFoundation 0.9.20 的同步接口，增加 GB18030 文件名和按子文件夹分章。
  - [Sources/LegadoCore/LocalBook/LocalPDFArchive.swift](Sources/LegadoCore/LocalBook/LocalPDFArchive.swift)：移植自 `Modules/Core/PDF/LocalPDFArchive.swift`（打开、书名作者、书签展平成目录），封面改用 Core Graphics 绘制。
  - [App/Features/FixedPageReader](App/Features/FixedPageReader)：移植自 `Modules/Features/FixedPageReader/`（`FixedPageReaderView`、`FixedPageReaderViewController`、`Paged/`、`Webtoon/`、`FixedPageZoom`、`FixedPageZoomableScrollView`、`FixedPageReaderConfiguration`、`FixedPageReadingMode`、`FixedPageAutoScrollButton` 等）以及 `Modules/Core/Comic/FixedPageImageLoader.swift`、`FixedPageCropBordersProcessor.swift`、`FixedPageSplitProcessor.swift`、`MangaChapter.swift`、`Modules/Core/PDF/PDFPageRasterizer.swift`；图片加载由 Nuke 改为 ImageIO 缩小解码加内存缓存，界面改为兼容 iOS 15 的写法和简体中文，去掉了 Yuedu 的书源、在线漫画、订阅、统计和日志依赖。
  - Yuedu-reader 在这些文件里注明，翻页 / 条漫模式、双页、切分双页大图、裁切留白、条漫布局等做法改编自 Aidoku（<https://github.com/Aidoku/Aidoku>，GPL-3.0），与本项目的 GPL v3 相容。
  - 固定页阅读器里墨卷自己加的工具（[App/Features/FixedPageReader/FixedPageReaderTools.swift](App/Features/FixedPageReader/FixedPageReaderTools.swift)：PDF 朗读、全书搜索、书签列表）以及菜单的玻璃样式是本项目的代码（GPL v3），不来自 Yuedu。
- 用途（有声书）：MP3 / M4A / M4B / AAC / FLAC / WAV 和装着音频的 ZIP 原样导入。[Sources/LegadoCore/LocalBook/LocalAudiobook.swift](Sources/LegadoCore/LocalBook/LocalAudiobook.swift) 移植自 `Modules/Core/Audio/LocalAudiobookArchive.swift`（音频条目挑选与自然排序、按文件名分章、m4b 章节标记、标题 / 艺术家 / 封面元数据、压缩包里的封面），ZIP 读取改用 ZIPFoundation 0.9.20 的同步接口，压缩包整个存进书库、播放时才解压用到的那一章。播放页 [App/Features/Audiobook/LocalAudiobookPlayerView.swift](App/Features/Audiobook/LocalAudiobookPlayerView.swift) 是本项目的代码（GPL v3），参考了 Yuedu 有声书的功能（按章进度、倍速、定时关闭、锁屏控制），没有移植它的代码。
- 用途（JSON 电子书）：[Sources/LegadoCore/LocalBook/JSONBookEPUBConverter.swift](Sources/LegadoCore/LocalBook/JSONBookEPUBConverter.swift) 移植自 `Modules/Core/EPUB/BookParsing.swift` 的 `JSONBookParser`（书名作者字段、章节列表的查找、每章标题和正文的读取），导入时转成 EPUB；增加了书源、订阅、规则、朗读引擎等配置 JSON 的排除。
- 用途（在线有声书、导入深链、书源请求超时）：
  - [App/Features/Audiobook/LocalAudiobookPlayerView.swift](App/Features/Audiobook/LocalAudiobookPlayerView.swift) 里的 `HeaderedMediaAsset` 移植自 `Modules/Core/Audio/HeaderedMediaAsset.swift`（带书源请求头的 `AVURLAsset`）；在线有声书（音频书源）播放模式是本项目的代码，参考了 Yuedu 把章节地址按正文规则解析成音频流再交给播放器的做法。
  - [Sources/LegadoCore/Book/NetworkBookService.swift](Sources/LegadoCore/Book/NetworkBookService.swift) 的 `readsChapterURLAsMedia` 参考 `Modules/Core/BookSource/BookSourceFetcher+Chapter.swift` 的 `readsChapterURLAsContent`（音频 / 视频书源不下载章节地址），并扩展到「播放地址||字幕地址」和只用 baseUrl 的正文规则。
  - [Sources/LegadoCore/Import/RuleImportInput.swift](Sources/LegadoCore/Import/RuleImportInput.swift) 的 `ImportDeepLink` 移植自 `Modules/Core/BookSource/BookSourceImportDeepLink.swift`（legado:// / yuedu:// 的 import、booksource/importonline 写法，`src` / `url` 参数），增加了 mojuanimport 协议、未编码 JSON 的 `src` 和按类型匹配。
  - [Sources/LegadoCore/Networking/HTTPClient.swift](Sources/LegadoCore/Networking/HTTPClient.swift) 的 `SourceRequestTimeout` 采用 `Modules/Services/Network/WebFetcher.swift` 中 `sourceRequestTimeout`（60 秒）的取值与理由。
  - JS 规则在同一次页面解析里复用 JSContext（[JavaScriptRuleEvaluator.swift](Sources/LegadoCore/RuleEngine/JavaScriptRuleEvaluator.swift) 的 `JavaScriptContextReuse`）参考了 Yuedu 每个书源常驻一个 JSContext、jsLib 只执行一次的设计，代码是本项目自己写的。
- 许可：Mozilla Public License 2.0（文件级 copyleft），完整文本见 <https://mozilla.org/MPL/2.0/>。这些文件保留 MPL-2.0 许可声明，修改后的源码按 MPL-2.0 随本项目公开；本项目其余部分仍以 GPL v3 提供（MPL-2.0 第 3.3 节允许与 GPL 组合）。

## foliate-js（MOBI 解析）

- 项目：<https://github.com/johnfactotum/foliate-js>，`mobi.js`（commit 9a676796）。上述 Yuedu-reader MOBI 文件中开头注明「Ported from foliate-js」的部分移植自它。
- 许可：MIT。

```
MIT License

Copyright (c) 2022 John Factotum

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## 测试数据与演示内容

测试中的规则样本仅用于兼容验证，不打包为 App 默认书源。具体说明见 [测试样本说明](Tests/LegadoCoreTests/Fixtures/README.md)。演示模式使用虚构书籍元数据和项目内演示文本；发布截图不使用个人书架、登录信息或付费章节。

第三方材料继续遵循其各自许可。GPL 覆盖软件的使用和分发，不提供第三方网站、书籍、封面或服务的内容授权。
