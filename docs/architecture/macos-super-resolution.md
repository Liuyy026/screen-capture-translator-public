# macOS 前置可选超分

> 历史记录：本文涉及的阶段性测试/评测脚本已于 2026-11-14 精简。旧命令请使用 [精简前源码](https://github.com/Liuyy026/screen-capture-translator-public/tree/75c7276a93f1d6a55ff09592cf1b2dbd3aede91f)；当前回归入口为 `scripts/check_regressions.py`。本文结果不代表本轮重新验证。

macOS 阅读器可用 MetalFX 或 Real-CUGAN 生成增强图，供阅读、视觉辅助翻译和导出使用。首次识别和圈选后补识别整页时，原图短边达到 900 像素且长边达到 1280 像素，就直接用原图检测和识别日文。较小页面在开启增强并成功生成增强图后，使用增强图识别，再把坐标映射回原图。

## 使用

顶部「处理设置」中的「前置增强」可选关闭、MetalFX 或 Real-CUGAN。目标为 2560 或 3840 像素，默认 2560。默认按长边等比例放大，也可按高度设置目标。已达目标时使用原图。

- MetalFX 只提供标准预设，使用真实 spatial scaler，无需权重下载。
- Real-CUGAN 提供保守、标准、降噪，使用 models-se 对应模型和 2/3/4 倍推理，必要时 Lanczos 缩小到指定尺寸。超出最大 4 倍的请求明确失败。
- 初始关闭。增强选项为当前会话设置，重开应用后需重新选择。
- 「增强原文」显示增强后的页面。「中文」按当前底图尺寸绘制这页已有的译文。
- 切换后端、尺寸或预设会复用同一原图在当前翻译方式下的识别、译文、手改和保留原框设置。
- 底部「本页诊断」显示当前图像的宽 × 高（px），以及超分、识别、翻译和回填的状态。点击有问题的对白可定位右侧编辑框。
- 「整章超分」按当前设置生成整章增强图片。前置增强关闭时，整章超分和「导出漫画」均使用 MetalFX。导出使用已有译文，并保留指定页面的章节页码。参见[导出操作](../../macos/README.md#导出漫画)。
- 停止按钮覆盖页面增强及处理队列。失败时保留原图并说明错误，不静默切换后端。

此版本不提供后置增强，不把两次超分串联使用。原图文件始终只读。

## 文件与运行依赖

- `macos/Helpers/MetalFXUpscaler.swift` → `macos/.build/koma-sr-metalfx`。
- `macos/Helpers/RealCUGANUpscaler.swift` → `macos/.build/koma-sr-realcugan`，调用原生 arm64 ncnn/MoltenVK 程序。
- `core/src/super_resolution.rs` 管理统一协议、尺寸、缓存、输出校验、超时与取消；Rust 在 OCR 前选择有效图。
- `macos/scripts/build.sh` 构建两套 helper 和 `macos/dist/Koma.app`。Real-CUGAN 资源缺失不影响编译，但能力检查会显示不可用。
- 首次准备 Real-CUGAN 可运行 `bash macos/scripts/prepare_realcugan.sh`。脚本校验发行包的 SHA256，并把引擎和模型放在当前仓库的 `.runtime/super-resolution/realcugan/`。
- 超分运行不依赖 Python；现有 OCR、背景修补仍使用其原有 Python 模型适配器。准备脚本和测试脚本可以使用 Python。
- 当前说明适用于 `main` 中的 macOS 源码构建，应用依赖仓库目录和本机运行环境。

源码构建的默认数据目录为 `~/Library/Application Support/KomaReaderRust/`。增强图片在 `super-resolution-v1/<identity>/effective.png`。识别和译文按原图内容保存到 `pages/` 或 `pages/vision-v1/`。缺少对应记录时，可从 `pages/enhanced-v1/` 中根据增强元数据核对并导入一份旧结果，保留旧记录及原坐标。图片缓存身份包含输入内容、设置、实际尺寸、helper 和模型/系统身份，命中时检查输出内容哈希及尺寸。

Real-CUGAN 分块使用精确的全图特征同步（`-c 1`），减少粗略同步在密集网点漫画上引起的偏色与模糊。更新 helper 后会重建对应的增强图，已保存的 OCR、译文和手改可继续复用。参数定义见[上游 Real-CUGAN 说明](https://github.com/nihui/realcugan-ncnn-vulkan#full-usages)。

## Real-CUGAN 无损 PNG 加速

2026-11-09 已将源码版快速 PNG 编码同步到本仓库的 Mac Rust 候选版。它把中间 PNG 的行滤波固定为 0，继续使用无损 DEFLATE。helper 优先读取 `.runtime/super-resolution/realcugan/fast-png/` 中的引擎和 models-se；未准备快速引擎的 checkout 使用 20220728 发行包。设置 `KOMA_REALCUGAN_ROOT` 可以明确指定包含引擎和 models-se 的目录（例如原发行包目录）。发行包和模型留在原路径。

- 源码开关见 [上游补丁](../../macos/patches/realcugan-fast-png.patch)，[构建脚本](../../macos/scripts/build_realcugan_source.sh)分别编译基线与优化版。复现此次结果使用 Vulkan SDK 1.2.162.0、静态 OpenMP 11 和 macOS 11 部署目标。本机已将静态库与头文件放入 `.runtime/super-resolution/realcugan/source-build/`。
- 完成本地验证后，把构建输出的 `fast/realcugan-ncnn-vulkan` 放入运行资源的 `fast-png/`，并让其中的 `models-se` 指向原发行包的模型目录。运行 `macos/scripts/build_realcugan.sh` 构建 helper 并检查当前选中的引擎 SHA256。本机已完成该步骤，运行资源的 `fast-png/manifest.json` 记录编译来源和校验值。
- 独立副本的七组 `standard`、128 分块对照中，纯编码耗时减少 5.9%–11.9%，整页耗时减少 1.9%–8.2%。七组输出与原发行版逐像素一致，最终 PNG 文件哈希也一致。主项目本地同步验收与独立计时报告见 `.runtime/super-resolution/realcugan/fast-png-sync-review/`。
- 引擎和 helper 身份参与图片缓存键，新版会生成对应的增强图片。增强过程中切换运行资源时，该次请求会要求重试。

## 缓存容量与自动清理

macOS 阅读器默认分别计算以下两项缓存额度。

| 缓存 | 上限 | 超限后清到 | 范围 |
| --- | ---: | ---: | --- |
| 图片 | 5 GB | 4.5 GB | MetalFX、Real-CUGAN、清字蒙版与显示结果合计 |
| 识别与译文 | 500 MB | 450 MB | 普通、视觉辅助和旧版增强结果的整页 OCR/译文 JSON 合计 |

GB/MB 使用十进制字节。达到上限不清理；超过时按最近使用时间淘汰，保留约 10% 空间，避免频繁在上限附近反复生成、删除。
- **30 天未使用自动过期**，按最后使用时间计算，而非单看创建日期。读取命中的增强图、显示缓存、蒙版和识别/译文记录会续期；旧版本没有访问记录时，从现有文件修改时间开始计算。
- 先删除过期内容；仍超限才淘汰未过期的最久未使用内容。
- 图片范围：`super-resolution-v1/<identity>/` 中完整、可识别的增强图片条目，以及 `reading-native-v1/pages/`、`reading-native-v1/masks/` 中按内容键命名的可重建缓存。
- 识别/译文范围：`pages/<hash>.json`、`pages/vision-v1/<hash>.json`、`pages/enhanced-v1/<identity>/<hash>.json` 及其 `vision-v1/` 子目录。仅自动生成且具有明确来源标记的页面允许自动淘汰；清除后需要重新识别和翻译（若存在稳定版种子缓存，原有复用逻辑仍适用）。
- **不清理**原图、手改页面、来源无法确认的旧记录、模型、连接配置、独立实验副本、构建结果或测试报告。两项限额不是整个项目或应用数据目录的总大小上限。
- 新识别页面带 `cache_retention={version:1,kind:automatic}`。修改日文原文、译文或「保留原框」状态会将整页标为 `kind:manual`。任一块有手改标记同样保护整页，重新翻译后保护仍生效。
- 旧版没有可靠标记来区分自动 OCR 与人工修正原文，所以不从“edited=false”推断旧记录可删。未标记旧记录、损坏记录、不支持的格式和大于 16 MiB 的异常记录保守保留，不自动补写 automatic 标记。
- 后台启动时、逐页处理及请求完成后检查；后台保持运行时，每 60 秒再检查一次。应用关闭期间不运行清理，下一次启动再检查。
- 正在读写缓存的任务会阻止清理；当前查看的增强图及译文记录单独保护。译文使用独立锁文件，原子保存手改内容时仍保持保护。进程间文件锁同时保护共享这些缓存目录的其他 Koma 进程。取消请求或进程结束后，系统释放相应锁。
- 两项限额都是持久缓存的管理目标，**不是文件系统硬配额**：任务写入、当前查看、手改/旧版保留记录或清理失败可能使实际占用超过限制；释放活动占用后自动重试。手改和旧版保留记录计入译文占用统计，但不会为凑容量而删除，所以保护内容较多时可能持续超限。旧版、不遵守缓存锁的后台不应与新版共用目录运行。
- 为保护用户数据，符号链接、含未知文件的目录和未完成的 `inference-*` 目录跳过自动删除。正常失败/取消仍由原有任务清理临时目录；本策略不把异常退出留下的未知内容强行纳入递归清理。

删除图片缓存后会重新生成增强图。识别和译文复用独立记录及其 500 MB/30 天策略，手改内容始终保护。依赖旧增强元数据的历史结果在成功导入后也能独立复用。

本轮测得增强图约 2 MB/页、显示结果约数 MB/页，因此 5 GB 适合作为首版默认值；实际可容纳页数受彩色素材、页面纹理和保存的增强版本数影响，不能按固定页数承诺。

当前两组文本样本共 56 个记录，中位大小分别约 34 KB 和 47 KB，500 MB 约可容纳上万页，适合作为译文缓存默认值；视觉记录、对白数量和多版本会影响实际容量。

实现：`core/src/store/cache_policy.rs` 协调统一锁和调度，`core/src/store/translation_cache.rs` 负责独立的识别/译文额度。`cache_status` 顶层仍返回图片额度与清理报告，`translations` 返回译文额度、过期天数、保护规则与独立清理报告；原图和手改不参与删除。

历史缓存策略验收输出曾保存在 `.runtime/super-resolution/cache-policy-review/`：

- `unit-tests.log`：18 项单元测试通过，包含 6 项策略测试，覆盖过期/续期、合计容量与淘汰顺序、当前页保护、乱序请求、外部活动锁、未知文件/符号链接保护及边界时间。
- `policy-runtime-final/report.json`：真实后台 5.4 GB 逻辑容量测试（稀疏文件，不实际分配 5.4 GB）、跨进程锁、启动与空闲清理、分段请求完整性、真实 GPU 重建和手改缓存复用。
- `runtime-regression/report.json`：35 页缓存复用、队列、编辑、取消、异常恢复、退出回归。
- `front-flow/report.json`：关闭、MetalFX、Real-CUGAN 三条真实超分/OCR/显示链路通过；译文使用本地固定回复，不用于评估翻译质量。
- `window/report.json`：真实 SwiftUI 三状态验证，界面已显示缓存规则。

复现新增资源管理验证：

```sh
python3 tools/core/cargo.py test --quiet
PYTHONDONTWRITEBYTECODE=1 macos/.venv/bin/python tools/super_resolution/verify_cache_policy.py \
  --root "$PWD" --input /absolute/low-resolution-page.png \
  --output /absolute/new-policy-review --lock /absolute/gpu-test.lock
```

译文额度扩展的验收输出位于 `.runtime/super-resolution/translation-cache-review/`：

- `unit-tests.log`：22 项单元测试通过，包括四种译文目录、手改原文/旧数据/损坏内容保护、LRU、独立锁跨原子保存及无用锁回收。
- `policy-runtime/report.json`：真实后台超过 500 MB 的逻辑容量测试（本测试独占硬链接，实际只占数 MB），与图片额度互不挤占；过期、访问续期、当前页/跨进程保护、仅修改日文原文的保护及空闲自动清理。
- `runtime-regression/report.json`：原有 35 页队列、编辑、重试、取消及退出流程回归。
- `front-flow/report.json`：关闭、MetalFX、Real-CUGAN 的真实 OCR/显示流程，使用本地固定译文；新生成页面具备自动来源标记。
- `window/report.json`：三种模式的实际界面验证；关闭超分时也能看到两项缓存规则。

```sh
PYTHONDONTWRITEBYTECODE=1 macos/.venv/bin/python tools/super_resolution/verify_translation_cache.py \
  --root "$PWD" --input /absolute/low-resolution-page.png --output /absolute/new-translation-policy-review
```

## 历史整合验收

实际环境：Apple M5 Max，macOS 27.0.1 (26A434)。两个独立交付提交为 `69affc4`（MetalFX 与公共接入）和 `addcbe3`（Real-CUGAN）；主候选版分别整合为 `69134d0` 和 `4ee3531`，随后补充双后端构建与联合验证。

主验收数据在本 checkout 的 `.runtime/super-resolution/`，不提交漫画、模型或输出图片：

| 检查 | 结果 | 证据 |
| --- | --- | --- |
| 两个 helper 相同输入/目标 | 8 个输出精确尺寸，源文件不变 | `integrated-helpers/report.json` |
| 原图及符号链接覆盖保护 | 4 个拒绝覆盖检查通过 | 同上 |
| Rust 单元测试 | 12 通过 | `integrated-unit-tests.log` |
| 关闭/MetalFX/Real-CUGAN 的真实前置链路 | 三条流程均完成真实检测、OCR、翻译接口和清字显示 | `integrated-flow/report.json` |
| 图像与坐标一致 | 原图 389×540；两种增强均 1037×1440，OCR 记录的尺寸一致 | 同上 |
| 缓存与手改保护 | 三份独立缓存；原图缓存人工修改未变；增强普通 OCR 可复用于对应视觉缓存 | 同上 |
| 有效译文完整性 | 三种结果都覆盖本样本 19 个识别块，无遗漏 | `integrated-display-audit.json` |
| 真实 SwiftUI 窗口切换 | MetalFX、Real-CUGAN、关闭三状态显示与尺寸检查通过 | `integrated-window-final/report.json`，截图同目录 |
| 原始输入保护 | 35 张原图与其基线/稳定翻译缓存，共 105 个文件内容不变 | `source-protection-check.json` |

整合测试的翻译服务是本地固定回复，不连接共享 oMLX/Ollama，不代表语言模型翻译质量通过。真实 OCR 与背景模型参与，固定译文仅用于验证端到端传递、清字与排版。

独立交付还验证了原有 35 页流程、请求取消与进程树回收、快速切页、缓存损坏修复、方向处理、资源缺失等，详情见 [MetalFX 交接](../records/super-resolution-metalfx-handoff.md) 与 [Real-CUGAN 交接](../records/super-resolution-realcugan-handoff.md)。

## 早期效果与耗时

联合测试使用第 20 页人工缩小到高 540/720/1080，再输出高 1440/2160。四个样例/后端的进程墙钟（包含初始化、解码、模型执行与 PNG 写出）：

| 输入高度→目标高度 | MetalFX | Real-CUGAN 保守 |
| --- | ---: | ---: |
| 540→1440 | 0.101 s | 2.281 s |
| 540→2160 | 0.139 s | 0.746 s |
| 720→2160 | 0.146 s | 0.814 s |
| 1080→2160 | 0.144 s | 0.902 s |

仅为本轮运行，未清空系统缓存，不是纯 GPU 时间、稳定速度承诺或完整章节基准。首次与后续运行成本不同。全流程约 13–15 秒的数值包含 OCR/背景模型和初始化，不能与上表超分阶段混用，也不能用于宣称加速。

已查看联合文字裁剪 `integrated-helpers/text-comparison.png` 和三个状态的真实界面截图：MetalFX 边缘更锐，但低清文字周围可能出现明显锐化痕迹；Real-CUGAN 字形轮廓更干净，但细碎网点/排线会被平滑或重组。540 输入中已经丢失的笔画没有得到可靠恢复。1080 输入的文字较清楚，增强仍会改变部分纹理。

两种增强在联合样本中都识别到 19 块，与低清原图数量一致；数量相同不等于文字正确率相同。本轮没有人工字符级标注，也没有证明 OCR 准确率提升。人工降采样只用于配对观察，不能代替真实低清下载素材的验收。

## 复现早期联合验证

在仓库根目录执行，输出目录应选新的独立目录：

历史脚本取自 [精简前的源码](https://github.com/Liuyy026/screen-capture-translator-public/tree/75c7276a93f1d6a55ff09592cf1b2dbd3aede91f)。将 `HISTORICAL_CORE_TOOLS` 设为该版本中 `cargo.py` 所在目录的绝对路径。

```sh
zsh macos/scripts/build.sh
python3 tools/core/cargo.py test --quiet
PYTHONDONTWRITEBYTECODE=1 macos/.venv/bin/python tools/super_resolution/verify_integrated_helpers.py \
  --root "$PWD" --source /absolute/source.webp --output /absolute/new-helper-review --lock /absolute/gpu-test.lock
PYTHONDONTWRITEBYTECODE=1 macos/.venv/bin/python tools/super_resolution/verify_front_pipeline.py \
  --root "$PWD" --input '/absolute/new-helper-review/输入 页面 高540.png' \
  --output /absolute/new-flow-review --lock /absolute/gpu-test.lock
PYTHONDONTWRITEBYTECODE=1 python3 "$HISTORICAL_CORE_TOOLS/run_sr_review.py" \
  --flow /absolute/new-flow-review --runtime-subdir runtime \
  --image '/absolute/new-helper-review/输入 页面 高540.png' --output /absolute/new-window-review \
  --engines metalfx,realcugan,off --axis height --lock /absolute/gpu-test.lock
```
