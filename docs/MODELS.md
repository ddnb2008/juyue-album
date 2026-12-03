# 模型与数据资产

本页记录运行时下载或远端调用所用的资产，以及随仓库附带的少量衍生资产。仓库不携带模型二进制或 4585×1152 词表矩阵；随附的 `server/fc-enrich/tag_list.json`、`server/fc-enrich/tongyi_anchors_v2.npy` 与 `app/assets/anchors/anchors.bin` 是作者用嵌入模型生成的标签表与 8×1152 锚点矩阵，按本仓库 MIT 许可发布。本地模型由应用内下载器逐件校验字节数与 SHA-256；下载列表的唯一事实源是 `app/lib/data/model_store/model_manifest.dart`。

## 本地下载清单

核心组 8 件共 301,467,829 字节，落在应用支持目录的 `models/egg2/`；OCR 组 3 件共 31,114,837 字节，落在 `paddle_models/`。应用内下载完成后按字节数与 SHA-256 校验，不需要手动放置。

| 文件 | 字节数 | SHA-256 | 来源 | 条款 |
|---|---:|---|---|---|
| `egg_vocab_matrix.bin` | 14,085,120 | `df4f94799146bc70fc7306c98c12c7cb11525938655884e6f8cd1eef99489d16` | 作者公共对象存储桶 | 本仓库 MIT |
| `egg_vocab_list.json` | 64,832 | `c9c0d9f40680ae2b25055a99528fd932c26b1531d4c2fd174cd4a1f8ad402d55` | 作者公共对象存储桶 | 本仓库 MIT |
| `egg_anchors.bin` | 24,576 | `d4bbe04a94526459c0521519506cae59c499227a5b694070dedf55f2a1334b03` | 作者公共对象存储桶 | 本仓库 MIT |
| `tokenizer.json` | 32,170,510 | `4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4` | ModelScope 仓库 onnx-community/embeddinggemma-2-ONNX | Gemma 条款 |
| `model_q4f16.onnx` | 495,298 | `53feeced79582d661e30adeaa9829cea90d92b1c78347e26fd123773580f71d0` | ModelScope 仓库 onnx-community/embeddinggemma-2-ONNX | Gemma 条款 |
| `model_q4f16.onnx_data` | 156,862,464 | `c39fbaa1fb4221f04beb82786a06b81999c514fd39e84fcd58ef79413c87fa56` | ModelScope 仓库 onnx-community/embeddinggemma-2-ONNX | Gemma 条款 |
| `egg_vision_encoder_q4f16.onnx` | 150,693 | `55975fba53928162eee37e9eea2a69965c10c0411ed14c24ea149efa55a8aa68` | ModelScope 仓库 onnx-community/embeddinggemma-2-ONNX | Gemma 条款 |
| `vision_encoder_q4f16.onnx_data` | 97,614,336 | `842f996aff092e300c966266ae0cc60771c6ca16282fee04ca83f0f159bc6b33` | ModelScope 仓库 onnx-community/embeddinggemma-2-ONNX | Gemma 条款 |
| `ppocr_keys_v6_small_utf8.txt` | 74,947 | `b5f2bfe2bdd9448429e3e82b51c789775d9b42f2403d082b00662eb77e401c5d` | 作者公共对象存储桶 | Apache-2.0 |
| `PP-OCRv6_small_det.onnx` | 9,880,512 | `d73e0058b7a8086bbd57f3d10b8bcd4ff95363f67e06e2762b5e814fe9c9410e` | ModelScope 仓库 PaddlePaddle/PP-OCRv6_small_det_onnx | Apache-2.0 |
| `PP-OCRv6_small_rec.onnx` | 21,159,378 | `5435fd747c9e0efe15a96d0b378d5bd157e9492ed8fd80edf08f30d02fa24634` | ModelScope 仓库 PaddlePaddle/PP-OCRv6_small_rec_onnx | Apache-2.0 |

EmbeddingGemma-2 q4f16 包含文本塔与视觉塔，各自的 `.onnx_data` 伴件名称写入计算图，不能改名。PP-OCRv6 small 的 det/rec 从 ModelScope 取得，字典与 egg 系列小件经作者公共对象存储桶取得。

## 人脸模型

本地人脸客户端与 `server/fc-face` 使用 InsightFace 预训练的 SCRFD 检测模型与 ArcFace 嵌入模型（`det_10g_fp16.onnx`、`r50_fp16.onnx`）。这两份文件不是上游模型库的原始文件名，也不在 `app/lib/data/model_store/model_manifest.dart` 的下载清单里：全本地档需要使用者自行从 InsightFace 上游预训练权重取得 fp16 ONNX（检测＝SCRFD-10G 系列的 fp16 导出，嵌入＝ArcFace `w600k_r50` 的 fp16 导出；若上游只提供 fp32 权重，须自行导出为 fp16 ONNX），分别保存为上述文件名，放到应用支持目录的 `models/egg2/face/`。应用在初始化时只检查这两个路径存在，不下载、不校验内容或哈希；文件缺失时人脸步骤静默跳过，不向界面报错。`server/fc-face` 的服务端供料方式见 `server/README.md`。这些权重通常用于非商用研究用途；商用前请自行确认许可与授权。裁片只保留在应用支持目录，模型文件不随仓库分发。

## 远端 API

云端档使用配置的模型 API：qwen 文本向量与判官、智谱助手大脑、Google ML Kit 中文识别（作为内置 OCR 的回退）；这些能力不构成随仓库分发的模型文件。事件与照片命名、载体判定等端点由配置字段提供。

## 服务端词表矩阵

`server/fc-enrich` 使用 4585×1152 的 float32 词表矩阵，行序必须与已随附的 `tag_list.json` 一致。每行的文本形式是「标签原文后接全角问号」，调用与服务端视觉泳道相同的多模态嵌入端点与模型（`TONGYI_URL`／`TONGYI_MODEL`，缺省 `tongyi-embedding-vision-plus`），以文本条目提交这个完整字符串，得到 1152 维向量；请求体格式见 `app/lib/data/embedding/tongyi_embedding.dart` 文件头注释，与客户端检索的文本查询同空间；加载时逐行 L2 归一。词表矩阵不随源码发布，请按服务端说明自行生成或以同格式提供；`tag_list.json` 与两份 8×1152 锚点文件已随附。矩阵变更必须同步版本标识，否则缓存中的标签分数会与新空间混用。
