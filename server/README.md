# 自托管服务

本目录包含四个相互独立的 HTTP 函数实现：`fc-enrich`（聚合 OCR、视觉向量、标签与人脸）、`fc-ocr`（端侧模型文件托管的 OCR）、`fc-face`（人脸检测与嵌入）、`fc-cluster`（云端近重复拉取与分区）。源码使用 Python 标准库 HTTP 服务；`fc-enrich`、`fc-ocr`、`fc-face` 另用 numpy、Pillow 与 ONNX Runtime，`fc-cluster` 只依赖 numpy。运行环境为阿里云函数计算或兼容的容器环境，内网对象存储挂载可选。

## 通用约定

受保护端点使用 `Authorization: Bearer <token>`，token 为空时 fail-closed，不以空值开门。各函数独立配置；跨函数调用需要把上游的地址与 token 指向下游。诊断端点仅用于本地排障，部署时不应公开暴露。

## 环境变量

| 变量 | 所属函数 | 用途与缺省行为 |
|---|---|---|
| `PORT` | enrich / face / cluster | 监听端口，缺省 9000；OCR 函数固定使用 9000 |
| `ENRICH_TOKEN` | enrich / face / cluster | 入站 Bearer token；为空时拒绝启动或拒绝受保护端点 |
| `OCR_URL` / `OCR_TOKEN` | enrich | 下游 OCR 地址与 token；token 缺失时 OCR 泳道进入 partial |
| `FACE_URL` / `FACE_TOKEN` | enrich | 下游人脸地址与 token；地址为空时人脸班关闭 |
| `WEMM_MAX_CONC` | enrich | 视觉泳道并发，缺省 15 |
| `VIS_SLICE_CONC` | enrich | 长图切片内并行，缺省 3；置 1 完全串行 |
| `LANE_TIMEOUT_S` / `LANE_DEADLINE_S` | enrich | 泳道超时与整轮死线，缺省 120 秒 |
| `TONGYI_URL` / `TONGYI_KEY` / `TONGYI_MODEL` | enrich | 多模态嵌入端点、key 与模型名；`TONGYI_URL` 必填且无带主机的默认值（代码默认是不带主机的相对路径，缺省即视觉泳道 partial）；key 缺失时同样 partial |
| `TAG_TOPK` | enrich / cluster pull | 标签输出上限，缺省 15 |
| `TAG_LIST_*` / `TAG_MATRIX_*` / `ANCHORS_*` | enrich | 资产加载顺序为随包文件、内网挂载、HTTP 下载；后缀为 `_MOUNT` 与 `_URL` |
| `OSS_BUCKET` / `OSS_ENDPOINT` / `ALIBABA_CLOUD_*` | enrich / cluster | sha 缓存与服务端拉取所需的对象存储凭证；缺失则缓存或拉取停用 |
| `AUTH_TOKEN` | OCR | OCR 入站 Bearer token，须与 enrich 侧 `OCR_TOKEN` 同值；空值 fail-closed |
| `FACE_DET_PATH` / `FACE_EMB_PATH` | face | 本地人脸 det 与 emb 模型路径；缺省为同目录的 `det_10g_fp16.onnx`、`r50_fp16.onnx` |
| `OCR_FC_SELFTEST` / `FACE_FC_SELFTEST` / `ENRICH_SELFTEST` | OCR / face / enrich | 离线自检开关，置 1 时运行契约自检后退出 |
| `MAAS_KEY` | OCR | 文本向量调用 key；为空不影响本地 det/rec |
| `MODEL_MOUNT` / `MODEL_URL` | OCR | 模型文件来源：内网挂载或 HTTP 下载到临时目录 |
| `ORT_THREADS` | OCR | ONNX Runtime 线程数；缺省按 CPU 核数 |
| `CLUSTER_MAX_BODY_MB` | cluster | 请求体上限，缺省 32 MB |
| `CLUSTER_BUDGET_S` | cluster | 单轮拉取预算，缺省 90 秒；万张以上库可调大并同步函数超时 |
| `CLUSTER_COS_CHUNK_ROWS` | cluster | 余弦计算的行分块大小，缺省 32；主机或域较大时可按预算调整 |
| `CLUSTER_THREADS` | cluster | 拉取并发与数值库线程数，缺省 1 |

模型与凭证只从环境变量读取，不写入源码。建议使用函数平台的密钥管理能力注入。

## 模型文件

`fc-ocr` 需要 `det.onnx`、`rec.onnx` 与 `keys.txt`，来源为 PP-OCRv6 small 的公开模型与字典；运行前通过挂载点或下载地址提供。`fc-face` 需要 `det_10g_fp16.onnx` 与 `r50_fp16.onnx`，来源为 InsightFace 上游预训练权重的 fp16 ONNX 导出（检测＝SCRFD-10G 系列，嵌入＝ArcFace `w600k_r50`），限非商用研究用途；应用全本地档也用同名文件，但需另行放到应用支持目录的 `models/egg2/face/`，详见 `docs/MODELS.md`。模型文件均不随本仓库分发。

## 标签词表矩阵

`fc-enrich` 的矩阵为 4585×1152 float32，行序与 `tag_list.json` 完全一致。每行的文本形式是「标签原文后接全角问号」，与客户端检索的文本查询口径一致；加载时按行做 L2 归一。再生成方法：取固定标签列表，对每个标签把「标签原文＋全角问号」作为完整文本条目，调用与服务端视觉泳道相同的多模态嵌入端点与模型（`TONGYI_URL`／`TONGYI_MODEL`，缺省 `tongyi-embedding-vision-plus`），请求体格式见 `app/lib/data/embedding/tongyi_embedding.dart` 文件头注释、与服务端 `tongyi_image` 同端点，得到 1152 维向量，按标签顺序写成 float32 矩阵，并核对行数、维度、行序、文本模板与归一化口径；随后同步更新缓存版本标识。矩阵文件不随仓库提供；`tag_list.json` 与两份 8×1152 锚点文件已随附，矩阵行序必须与 `tag_list.json` 一致。

## 自检

`fc-enrich`、`fc-face`、`fc-ocr` 支持环境变量或命令行开关触发离线自检；`fc-cluster` 的自检依赖未随附的夹具，需要用户自行准备同格式数据后再运行。自检不访问网络，也不需要真实密钥。
