# Koma 的 Rust 核心（macOS）

本目录实现 Koma macOS 版的 Rust 核心。迁移时完成了 35 页效果与显示性能对照及真实窗口流程验收。目标职责与验收标准见 [迁移记录](../docs/architecture/rust-core-migration.md)。Python 模型进程仅运行检测、OCR 和背景修补模型。 [源码分层与目录](../docs/architecture/layering.md)

## 本地开发

使用 Rust 工具链以及现有、已安装模型的 Python 环境。下列基础测试无需重新下载模型，不读取 API Key，不访问翻译接口。

```sh
python3 tools/core/cargo.py test
macos/.venv/bin/python -m unittest discover -s core/python -p 'test_*.py'
```

首次运行 Cargo 前，先构建与稳定 Python 环境相同的原生 OpenCV 4.11.0；构建到工作目录，不安装到系统：

```sh
python3 -m venv .runtime/build-tools
.runtime/build-tools/bin/python -m pip install cmake==3.31.6 ninja==1.11.1.4
python3 tools/core/build_opencv.py \
  --directory .runtime/native-deps \
  --cmake .runtime/build-tools/bin/cmake \
  --ninja .runtime/build-tools/bin/ninja
python3 tools/core/cargo.py build
```

## 模型边界

- Rust 创建、串行使用和关闭模型子进程，限制请求超时；取消或超时后不能复用可能含旧响应的通道。
- 标准输入/输出使用带请求编号的 JSONL；诊断只写标准错误。
- 图像和蒙版通过任务目录中的 uint8 二进制数组传递，附带形状；避免重复 PNG/base64 转换。
- Python 模型延迟加载并在同一进程内复用，不自动下载模型，不保留任务/翻译缓存。
- 输出路径必须位于任务目录，禁止覆盖已有数组；原图和原始译文不是输出目标。

`model-health` 可验证握手和退出，`model-run` 用于批量验证真实模型输入输出。完整 `display` 流程经由 `core/src/models/images.rs` 交换受限原始数组，Python 只处理模型输入/输出。

`image-probe` 检查原生解码像素，`panel-probe` 和 `structure-probe` 运行 Rust 分镜、对话分组、阅读顺序和译文同步。输入缓存只读，结果输出到标准输出。`structure-probe --mode build` 强制重建，`--mode sync` 仅同步译文，默认 `ensure` 保留缓存失效规则。

`ink-probe` 核对显示框、页码保留和独立长划线补全后的蒙版哈希。它使用已有检测蒙版，不加载模型。

`geometry-probe` 核对气泡/旁白轮廓、排版矩形、擦除多边形及旧缓存边界。`background-probe` 接收一组局部修补请求，核对清字计划及蒙版，不运行修补模型。对应的迁移期全量差分脚本已归入 Git 历史；当前核心显示行为通过合成输入回归验证。

## 完整显示生成

构建 release 后运行（输入路径由调用方指定，输出 JSON 写标准输出）：

```sh
python3 tools/core/cargo.py build --release
core/target/release/koma-core display --image /path/to/page.webp --cache /path/to/page.json \
  --python macos/.venv/bin/python --worker core/python/model_worker.py --weights .models
```

三个模型参数必须一起提供。省略时走原生非模型修补路径；`--text-mask /path/to/mask.png` 可提供已有检测蒙版。输出兼容现有显示协议 version 3，包含 `regions` 和 `preserved`。每次调用只读原图/译文，模型数组放在独立临时目录。

`background-render` 用于局部修补差分验证。`verify_reader_behavior.py` 将既有阅读显示行为断言接到 Rust CLI；完整章节像素与人工截图验收保留为历史记录，不属于当前离线核心回归。

实际 OCR 页面组装、持久显示缓存、常驻任务服务和本地引擎生命周期已接入 Koma，验收结果与性能口径见 [验收报告](../docs/architecture/rust-core-validation.md)。

## 常驻应用服务

`serve --cache-root <pages> --assets-root <assets> --seed-root <legacy-pages> --python <python> --worker core/python/model_worker.py --weights <weights>` 使用标准输入/输出 JSONL。每条请求具有唯一字符串 `id` 和 `op`，支持 `health`、`load_page`、`process`、`display`、`edit`、`ocr_crop_preview`、`ocr_crop_apply`、`ocr_crop_apply_batch`、`export_preflight`、`chapter_export_page`、`release_export`、`models`、`unload_model`、`release_engine`、`cancel`、`shutdown`。凭据仅在请求内传递，不放进命令行、响应或推理子进程环境。

`glossary_list` 读取章节所用的作品译名表。`glossary_save` 和 `glossary_remove` 校验原有译名后更新作品目录的 `.koma-glossary.json`。翻译请求根据原图路径解析作品，只向模型提供目标日文命中的词条。`glossary_scan_page` 只读检查某一模式已有的译文。`glossary_apply` 绑定作品、原图缓存、页面版本、原文、旧译文和命中词条，保存用户确认的单框修改。


导出窗口逐页发送 `export_preflight`，参数为原图 `image`、所选 `mode` 和本次 `super_resolution` 设置。只读预检返回 `ready`、`missing` 或 `uncertain`，以及来源、手改对照、待核对框数和 `fingerprint`。指纹涵盖原图、设置和两种方式的缓存版本。`chapter_export_page` 接受可选的 `expected_fingerprint`，发现来源变化会返回 `page_revision_changed`。同一导出任务使用同一 `export_id`，结束时调用 `release_export`。

`chapter_layout_page` 使用相同的来源、设置和可选指纹，返回原图坐标下的页面与回填区域。macOS 用 PNG 导出的排版逻辑判定哪些文字框能放下。自动预检传 `allow_model_work: false`，缺少有效的区域缓存时报告该页尚未核实。用户主动检查时可以传 `true` 生成可复用的区域，无需生成导出图像。

`unload_model` 按 `provider`、`base_url`、`model` 指定目标。切换模型时只释放本次会话实际请求过推理的模型；手动按钮传入 `explicit: true`，也可释放此前已加载的指定模型。`shutdown` 和标准输入关闭都会清理本次会话使用的翻译模型；`shutdown` 在清理结束后回执，未能确认卸载时返回 `unload_error`。

Rust 串行调度跨页处理任务；显示请求单独限流，共用延迟启动的模型进程。取消后销毁并等待受中断的模型进程退出，下一次推理使用新进程和临时目录；标准输入关闭会取消任务并清理子进程。非终态进度事件在客户端过慢时可合并丢弃，终态和每页完成事件可靠发送。调用方必须持续读取输出。

整册 `process` 可传 `chapter: true`。无前置增强的 `both` 任务先返回首个有译文页，再分组完成识别和翻译。客户端可用 `chapter_phase` 显示当前阶段，用 `page_retrying` 标记暂时失败的翻译。重试利用本页检查点，每页只发送一次最终 `page_finished`。视觉任务在队列内按图片内容复用最近两份 JPEG，双图请求将同页固定图像放在各批目标编号前，供支持前缀缓存的服务复用。 最后一个导出会话结束时会回收空闲的图像模型进程，后续请求按需重新启动。

页面和显示缓存目录不得与只读种子缓存重叠。首次打开按图像哈希复制已有页面，原文、译文和未知元数据保留。编辑支持版本校验，拒绝过期修改及越界写入。显示缓存含代码、输入和模型文件身份以及载荷校验，损坏时重新生成。

`verify_runtime.py --output <new-directory>` 自动生成两页素材，验证真实常驻服务的队列、取消、崩溃恢复、手改保护和缓存隔离；故障测试使用模拟推理与回环 HTTP，不运行真实 OCR 或修补模型。

`macos/scripts/build.sh` 生成 `macos/dist/Koma.app`，标识为 `local.koma.reader.rust`。默认数据位于 `~/Library/Application Support/KomaReaderRust`，首次配置只读迁移旧版 `KomaReader` 配置到独立副本，不访问钥匙串。`macos/Sources/Core/NativeCoreService.swift` 持有 Rust 服务的管道，持续读取并匹配请求编号；Swift 保留界面和排版。本地 Ollama 启停由 Rust 的 `core/src/translate/local_engine.rs` 管理：仅在调用方允许启动、无密钥且使用既定本地地址时启动指定安装文件；已运行的外部服务由原进程继续提供，Koma 通过服务接口卸载指定模型。取消未完成的启动或退出时清理自有进程组及 runner。`serve --ollama <executable>` 提供安装文件，默认不启动任何服务。

## 普通翻译与 OCR 区域分类

`overlay-probe --cache /path/to/page.json --image /path/to/page.webp` 只读输入并返回旧 OCR 区域协议及缓存变化标记；它与最终显示区域生成是不同阶段。

`translate` 从已有 OCR 页面开始，用 Rust 完成翻译请求、响应校验、普通翻译批处理和逐批保存。此命令会向配置的模型发出真实生成请求；`list-models` 仅查询模型元数据。认证读取进程环境变量 `KOMA_TRANSLATION_API_KEY`，不会写入页面缓存或指标，也不会传给 Python 模型进程。应用从独立本地配置读取连接信息，通过私有管道传递凭据。

```sh
core/target/release/koma-core translate \
  --cache /path/to/input-page.json --destination /path/to/output-page.json \
  --image /path/to/page.webp --status /path/to/translation-status.json \
  --provider omlx --base-url http://127.0.0.1:8000/v1 --model installed-model \
  --unit blocks --batch-size 8
```

`--unit dialogues` 使用完整对白；`--block-id` 仅处理指定块，保留手工修改；`--metrics` 可选输出只含已知计时/计数字段的 JSONL。目标页面原子替换、权限 0600。部分翻译失败保存在对应文字块的 `error` 中，命令成功结束不等于所有句子都翻译成功。

`verify_translation_protocol.py` 对照提示词、解析规则和本地模拟 HTTP；`verify_translate_pipeline.py` 对照每批请求、页面与保存快照。这些脚本只使用模拟模型回复，不访问已有 oMLX/Ollama 服务。`protocol-probe`、`service-probe`、`translation-probe` 用于开发验证，应用接入由 Koma 实际运行验证。

## 视觉翻译

给上述 `translate` 命令加 `--vision` 即使用视觉流程。必须通过 `--image` 提供当前页，服务须为 oMLX。可选的 `--previous-image /path/to/previous-page.webp` 接收同章紧邻上一页的原图绝对路径，作为画面参照。`serve` 的 `process` 请求可通过 `previous_images` 按当前页路径提供对应的上一页路径。Mac 阅读器从章节第三张起提供该参照，前两张仅发送当前页。

每批最多处理 8 个当前页文字块。每张完整页 JPEG 的最长边限制为 1775 像素。视觉请求关闭思考，输出上限为 8192 个 token，并要求 oMLX 按本批文字框编号强制生成严格的 JSON。生成的识别修正建议保存在 `vision_source`，原 `source` 由用户确认后更新。

`vision-image --image /path/to/page.webp` 只生成模型输入图片，返回包含 JPEG data URL 和尺寸的 JSON，不调用任何模型。解码、EXIF 方向、颜色转换、缩放和 JPEG 编码均在原生核心内执行。Rust 缩放规则对照 Pillow，许可与来源见 [第三方说明](THIRD_PARTY.md)。CMYK 解码通过一个受限 C ABI 桥调用与 OpenCV 相同的 libjpeg，桥内没有业务流程。`core/build.rs` 使用任务目录里的头文件和静态库；自定义依赖根目录时，可对 `cargo.py` 设置 `KOMA_NATIVE_DEPS`。

`verify_vision_pipeline.py` 以本地模拟服务对照完整图片请求、源文保护、建议、缓存初始化和保存快照。`vision-probe` 仅作为这些开发验证的传输入口。

公开检出可用 `python scripts/check_regressions.py` 运行 `core/python/` 下的模型进程测试。原生差分检查从固定的 Git 历史中提取 Python 参照实现和测试断言，在临时目录完成比较。完整 Git 克隆可以离线运行下列检查。各选项见 [开发说明](../docs/development.md)。

```sh
python3 tools/core/cargo.py build
macos/.venv/bin/python scripts/check_regressions.py --native
```
