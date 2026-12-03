# Juyue Album（聚阅相册）

Juyue Album is a Flutter-based Android photo library app. It groups photos by events, offers a fully local operating mode, and exposes an assistant that calls tools instead of only chatting. This repository contains the app, a bundled OCR fork, optional self-hosted server functions, and public documentation.

## 项目简介

聚阅相册是一个面向 Android 的相册自动分类与助手应用。核心差异有三点：按事件组织照片（以天为节、以语义簇为行）、提供完全本地运行档、助手通过工具调用完成检索、整理与清理。

仓库布局：`app/` 是 Flutter 工程，`forks/` 是内置 OCR 插件源码，`server/` 是可选的云函数实现，`docs/` 是隐私与模型说明。

## 两种模式与隐私边界

- **云端档**：扫描读取本机媒体库元数据；聚合阶段把按长边压缩的缩略图或图片、OCR 文本、向量、标签与人脸结果交给用户自托管的函数，再由函数转发到用户配置的模型 API。助手对话与会话命名使用各自配置的端点；轮内最多附带当前展示照片的 512 像素缩略图。服务端与密钥均由用户自己配置；详见 `docs/PRIVACY.md`。
- **全本地档**：识别、文字识别、向量与聚类在设备上完成，常规处理不发照片内容到云端。模型运行时通过应用内下载器获取，下载本身需要联网。助手聊天与会话命名在本地档被禁用，用户文字与工具结果不出端；本地检索仍可执行。

模式由应用设置切换；切换后若提示需要重启，请按提示重启。两种模式使用不同的本地数据库文件，互不混用。

## 环境要求

- Flutter 3.47.7 stable，Dart SDK 约束 `^3.13.2`
- JDK 17；Android compileSdk 37，minSdk 24（Flutter 默认值），targetSdk 取 Flutter 默认值；NDK 30.0.16138531
- Android 真机或模拟器（API 24+）；只支持 Android，其它平台目录为未维护的 Flutter 样板

## 构建步骤

1. 复制 `app/lib/core/config/app_secrets_example.dart` 为同目录的 `app_secrets.dart`，按下方字段表填值。该文件不入库；留空字段会让对应云端功能不可用。模板中的 8 个地址字段默认是 `https://example.invalid/...` 占位地址（RFC 6761 保留域，永不解析），必须替换为你自己的端点；留空=该功能不可用。
2. 在 `app/` 下执行 `flutter pub get`、`flutter analyze`、`flutter test`。
3. 运行 `flutter run`，或构建调试包 `flutter build apk --debug`。

应用标识为 `com.ddnb2008.juyue`。`versionCode` 为 pubspec 版本号加 10000。默认 release 构建沿用 debug 签名；如需正式发布，请自行配置 `signingConfig`，仓库不附带任何 keystore。

### 配置字段

下表字段由模板文件转录。全本地档下这些字段都可以留空，仅云端档对应功能不可用。

| 字段 | 用途 | 留空后果 | 本地档 |
|---|---|---|---|
| `maasEmbeddingUrl` | 多模态嵌入端点，供云端视觉向量与相关文本嵌入使用。 | 云端档对应功能不可用 | 全本地档可留空 |
| `maasKey` | 上述端点的鉴权 key，同时供判官与文本嵌入复用。 | 云端档对应功能不可用 | 全本地档可留空 |
| `baiduOcrToken` | 可选云端疑难 OCR token；默认关闭的云端复读开关需要它。 | 可选功能关闭 | 全本地档可留空 |
| `enrichUrl` | 聚合 enrich 函数的完整调用路径。 | 云端档对应功能不可用 | 全本地档可留空 |
| `enrichToken` | 聚合 enrich 与相关函数的 Bearer token。 | 云端档对应功能不可用 | 全本地档可留空 |
| `textEmbUrl` | 兼容模式文本向量端点。 | 云端档对应功能不可用 | 全本地档可留空 |
| `plusBaseUrl` | 判官链路的 MaaS 基址。 | 云端档对应功能不可用 | 全本地档可留空 |
| `namingUrl` | 事件与照片命名端点。 | 云端档对应功能不可用 | 全本地档可留空 |
| `soUrl` | 载体判定端点。 | 云端档对应功能不可用 | 全本地档可留空 |
| `zhipuKey` | 助手大脑的正式 key；正式包恒使用此值。 | 云端档对应功能不可用 | 全本地档可留空 |
| `zhipuKeyDebug` | 调试包专用测试 key；留空时调试包沿用正式 key，正式包永不读取。 | 可选功能关闭 | 全本地档可留空 |
| `faceEndpoint` | 预留字段，当前无代码读取；云端人脸由聚合函数服务端转调。 | 无 | 全本地档可留空 |
| `fcClusterUrl` | 云端聚类函数端点。 | 云端档对应功能不可用 | 全本地档可留空 |

## 构建期联网

- `sqlite3` 包的原生资产构建钩子按 pubspec 中的地址模式从官方发布下载预编译 `libsqlite3`。
- 内置 OCR fork 的 Gradle 构建会下载 OpenCV 4.2.0 Android SDK 官方发布包（zip 约 218 MB，解包约 880 MB，含 arm64-v8a/armeabi-v7a/x86/x86_64 四架构）与 ONNX Runtime 1.27.0 Android AAR（解包约 117 MB），缓存在 fork 的 `android/cache`。OpenCV 地址可用 `-PopenCvUrl=` 覆盖；网络受限时需自行配置代理或替换为可信镜像，本仓库不预设任何代理端口。

## 模型

本地模型的 11 个下载件不在仓库里，全部由应用内下载器获取，不需要手动放置。核心组 8 件共 301,467,829 字节落在应用支持目录的 `models/egg2/`；OCR 组 3 件共 31,114,837 字节落在 `paddle_models/`。逐件文件名、字节数、校验值与来源见 `docs/MODELS.md`。其中四件（核心组三件与 OCR 字典）经作者公共对象存储桶下载，流量计作者账户；如需离线或自托管，请按 `docs/MODELS.md` 自行准备同内容文件并保持 manifest 校验一致。

全本地档的人脸识别另需两份模型：`det_10g_fp16.onnx` 与 `r50_fp16.onnx`，不在上述 11 件下载清单内，也没有应用内下载路径。请自行从 InsightFace 上游预训练权重取得对应的 fp16 ONNX（检测模型为 SCRFD-10G 系列的 fp16 导出，嵌入模型为 ArcFace `w600k_r50` 的 fp16 导出；若上游提供的是 fp32 权重，需自行导出为 fp16 ONNX），放到应用支持目录的 `models/egg2/face/`。应用只在初始化时检查这两个文件是否存在，不下载、不校验内容与哈希；任一文件缺失时人脸步骤静默跳过，不弹界面提示。详见 `docs/MODELS.md`。

## 自托管服务

四个函数（聚合 enrich、OCR、人脸、聚类）的源码与环境变量见 `server/README.md`。不部署服务端也能使用全本地档。

## 内置 fork

`forks/flutter_paddle_ocr_v5` 来源于 mencomao/flutter-paddle-ocr，Apache-2.0 许可，许可证随源码分发。相对上游的本地改动主要是把识别线程池改为按 CPU 核心数定大小，避免多实例被全局串行化；此外提供 x86_64 ABI、NEON 指令的标量回退与 ONNX Runtime 引擎支持。构建期下载 OpenCV 与 ONNX Runtime，下载物不入库。上游修复对应问题后可移除本 override。

## 已知限制

- 仅在 Android 上实测；界面文案仅中文，无多语言资源。
- release 构建默认 debug 签名；正式签名需自行配置。
- 模型二进制不随仓库分发；人脸模型涉及 InsightFace 预训练权重，限非商用研究用途。
- 本地模型下载经 ModelScope 或作者公共对象存储桶，首次使用需要联网。
- 地图页在两种模式下都会向第三方商业地图瓦片服务商请求当前视口瓦片；使用前请核对服务商条款。
- `app/test/fixtures/local_mode/test_image.png` 是 64×64 合成图，既是测试夹具也是 pubspec 资产，路径不可移动。

## 许可

本项目采用 MIT 许可证，见 `LICENSE`。第三方组件、字体与模型条款见 `NOTICE` 与 `docs/MODELS.md`。
