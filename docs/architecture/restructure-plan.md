# Koma-macOS 结构分层重构方案

> 本文件交给执行者（GPT）实施。A 部分是目标结构和分层规则；B 部分是执行步骤和验收标准。
> 原则：**先搬文件、后改代码；每个阶段单独提交、单独通过验证；不改任何业务行为。**

---

## A. 目标结构

### A1. 外层（仓库根目录）

```
Koma-macOS/
├── README.md / README.en.md
├── 启动 Koma.command              # 用户入口，保留在根目录
├── core/                          # 引擎：Rust 核心 koma-core + 它拉起的 Python 模型进程
│   ├── Cargo.toml  Cargo.lock  build.rs
│   ├── src/                       # 见 A2
│   ├── python/                    # 模型进程（检测/OCR/修补），路径不变
│   ├── native/  resources/  LICENSES/  THIRD_PARTY.md  README.md
├── macos/                         # macOS 应用外壳（SwiftUI）+ 打包
│   ├── Sources/                   # 见 A3（改为分子目录）
│   ├── Helpers/                   # ← 原 macos/tools/（MetalFX、RealCUGAN 辅助可执行程序）
│   ├── Resources/  patches/  release/  scripts/
│   ├── requirements.txt  requirements.lock
│   └── 启动.command  安装.command
├── scripts/                       # 用户/安装/发布会调用的入口脚本（内容不变）
├── tools/
│   └── core/                      # ← 原 tools/rust_migration/（cargo 封装、OpenCV 构建、verify_*）
├── docs/
│   ├── development.md / .en.md    # 开发说明，留在 docs 根目录
│   ├── architecture/              # 长期有效的设计文档
│   │   ├── layering.md            # 新增：A 部分的长期版本
│   │   ├── rust-core-migration.md  rust-core-validation.md  layout-migration.md
│   │   └── macos-super-resolution.md
│   ├── records/                   # 带日期的评审、基准、交接记录（只读归档）
│   │   └── fh-benchmark-2026-11-26.md, macos-*-2026-11-*.md, omlx-integration-2026-11-07.md,
│   │       structure-evaluation-2026-09-14.md, macos-flow-audit.md,
│   │       super-resolution-metalfx-handoff.md, super-resolution-realcugan-handoff.md
│   ├── history/进度汇总/           # ← 原根目录 进度汇总/
│   └── licenses/
└── samples/
```

**外层的取舍：**

| 改动 | 原因 |
|---|---|
| `tools/rust_migration` → `tools/core` | 迁移已经完成，里面放的是长期使用的核心构建和回归工具，名字已经不准确 |
| `macos/tools` → `macos/Helpers` | 避免和根目录 `tools/`（开发工具）混淆；它们是随应用打包的辅助程序 |
| `进度汇总/` → `docs/history/进度汇总/` | 根目录只留源码和入口 |
| `docs/` 分成 `architecture/` 和 `records/` | 区分长期规则和一次性记录 |

**明确不改（非目标）：**

- **`core/python/` 不移动**：`display_cache.rs` 用 `include_bytes!("../python/…")` 把 worker 源码算进缓存身份，Swift、`package.py` 和测试也都写死了这个路径。
- **运行时和产物目录不动**：`.models/`、`.runtime/`、`macos/.venv/`、`macos/.runtime/ollama/`、`macos/.build/`、`macos/dist/Koma.app`、根目录 `dist/`、`core/target/`。已安装的用户依赖这些路径，`Info.plist` 里也记录了 `ProjectRoot`。本次只在 `layering.md` 里列出它们，不迁移。
- 不拆 Cargo workspace，也不把 Swift 改成 SwiftPM 多 target（可作为以后的独立工作）。
- **不新建名为 `tests/` 或 `test/` 的目录**：`.gitignore` 会忽略它们。

### A2. 内层：Rust 核心 `core/src/`

#### 分层（只允许从上往下依赖）

```
L6  main.rs, cli/            命令行定义与子命令实现
L5  server/                  JSONL 常驻服务：请求分发、跨页调度、章节 OCR
L4  runtime/                 应用会话：页面来源、编辑/历史、校对、导出、显示缓存
L3  translate/               LLM 翻译：服务客户端、协议与校验、批处理、视觉翻译、译名表
L2  page/  super_resolution  页面领域：蒙版/几何、分镜结构/识别装配、清字修补/显示区域；超分
L1  image/  store/  models/  基础设施：像素编解码、原子持久化与缓存配额、Python 模型子进程
L0  compat, jsonl            旧缓存 JSON 兼容读取、受限 JSONL 读行
```

规则：
1. 每一层只能依赖更低的层。**同一层的不同包之间不能互相依赖。**
2. 同一个包内部（例如 `translate/` 下的文件之间）可以互相引用。
3. `page/` 内部还有一层顺序：`block` ← `mask` ← `layout`，`mask` ← `inpaint`。`layout` 和 `inpaint` 之间不能互相依赖。
4. 不再使用 `#[path = …]`，统一采用 `foo.rs` + `foo/` 的写法（不写 `mod.rs`，与现有的 `service.rs` + `service/` 一致）。
5. 父模块用 `pub(crate) mod child;` 声明子模块，调用方写完整路径，例如 `crate::page::mask::ink::Box4`。**不要在 crate 根目录加 `pub use` 来伪装旧路径。**

#### 文件映射（旧 → 新）

| 层 | 旧文件 | 新位置 |
|---|---|---|
| L0 | `compat.rs` | `compat.rs` |
| L0 | `protocol.rs` | `jsonl.rs`（只有受限读行功能，改名后避免和翻译协议混淆） |
| L1 | `imaging.rs` | `image/codec.rs` |
| L1 | `raster.rs` | `image/raster.rs` |
| L1 | `vision_decode.rs` | `image/decode.rs` |
| L1 | `vision_image.rs` | `image/vision_input.rs` |
| L1 | `persistence.rs` | `store/persistence.rs` |
| L1 | `cache_policy.rs` | `store/cache_policy.rs` |
| L1 | `translation_cache.rs` | `store/translation_cache.rs` |
| L1 | `models.rs` | `models/worker.rs` |
| L1 | `model_images.rs` | `models/images.rs` |
| L2 | （新增） | `page/block.rs`：文字块字段判定，见 B3 |
| L2 | `ink.rs` / `manual_ink.rs` | `page/mask/ink.rs` / `page/mask/ink/manual.rs` |
| L2 | `ocr_review.rs` | `page/mask/ocr_review.rs` |
| L2 | `geometry.rs` | `page/mask/geometry.rs` |
| L2 | `preserved_bubbles.rs` | `page/mask/preserved_bubbles.rs` |
| L2 | `panels.rs` | `page/layout/panels.rs` |
| L2 | `structure.rs` | `page/layout/structure.rs` |
| L2 | `overlay.rs` | `page/layout/overlay.rs` |
| L2 | `ocr.rs` | `page/layout/ocr.rs` |
| L2 | `ocr_reconciliation.rs` | `page/layout/ocr_reconciliation.rs` |
| L2 | `background.rs` | `page/inpaint/background.rs` |
| L2 | `texture.rs` | `page/inpaint/texture.rs` |
| L2 | `reading.rs` | `page/inpaint/reading.rs`（最终显示区域，依赖修补） |
| L2 | `super_resolution.rs` | `super_resolution.rs` |
| L3 | `service.rs` | `translate/client.rs` |
| L3 | `service/unload.rs` / `service/unload_tests.rs` | `translate/client/unload.rs` / `translate/client/unload/tests.rs` |
| L3 | `model_session.rs` | `translate/session.rs` |
| L3 | `local_engine.rs` | `translate/local_engine.rs` |
| L3 | `translation.rs` | `translate/protocol.rs` |
| L3 | `translate_pipeline.rs` | `translate/pipeline.rs` |
| L3 | `vision_pipeline.rs` / `vision_pipeline/batch.rs` | `translate/vision.rs` / `translate/vision/batch.rs` |
| L3 | `glossary.rs` | `translate/glossary.rs` |
| L4 | `runtime.rs` | `runtime.rs` |
| L4 | `runtime_page_source.rs` | `runtime/page_source.rs` |
| L4 | `runtime_export_source.rs` | `runtime/export_source.rs` |
| L4 | `runtime_layout_review.rs` | `runtime/export_source/layout_review.rs` |
| L4 | `export_preflight.rs` | `runtime/export_source/preflight.rs`（只有导出来源使用） |
| L4 | `manual_ocr.rs` | `runtime/manual_ocr.rs` |
| L4 | `runtime_page_history.rs` | `runtime/page_history.rs` |
| L4 | `runtime_glossary.rs` | `runtime/glossary_review.rs`（与现有模块名一致） |
| L4 | `runtime_proofreading.rs` | `runtime/proofreading.rs` |
| L4 | `ocr_residency.rs` | `runtime/ocr_residency.rs` |
| L4 | `display_cache.rs` | `runtime/display_cache.rs`（编排识别、翻译审核和显示区域，所以放在 runtime） |
| L5 | `server.rs` | `server.rs` |
| L5 | `server_chapter_ocr.rs` / `server_process.rs` | `server/chapter_ocr.rs` / `server/process.rs` |
| L6 | `main.rs`（625 行） | `main.rs`（只保留 clap 定义与分发）+ `cli/` |

`cli/` 的拆法：`cli/serve.rs`、`cli/translate.rs`（Translate、ListModels）、`cli/display.rs`（Display、BackgroundRender）、`cli/recognize.rs`（Recognize、ModelHealth、ModelRun）、`cli/probes.rs`（所有 `*Probe` 和 `VisionImage` 开发验证入口）。

#### 目前违反分层的依赖（必须在 B3 修掉，且只有这些）

| # | 违规依赖 | 处理 |
|---|---|---|
| 1 | `persistence → runtime::PageRevisionChanged` | 把 `PageRevisionChanged` 移到 `store/persistence.rs`，runtime 里改成引用这个新位置 |
| 2 | `persistence::FileObserver` 实现了 `translate_pipeline::Observer` | 把 `FileObserver` 整体移到 `translate/pipeline.rs`；main/cli、runtime、page_history 的调用方改用新路径 |
| 3 | `translate_pipeline → runtime::refresh_confirmed_translation`（定义在 `runtime_proofreading.rs`） | 把函数移到 `translate/pipeline.rs`，`runtime/proofreading.rs` 反过来引用它 |
| 4 | `structure → translation::{accepted_vision_echo, saved_glossary_echo}`，`overlay → translation::low_impact` | 把这三个纯判定函数移到 `page/block.rs`；`translate/protocol.rs` 改为引用 `page::block` |

另外两处**允许保留**，因为它们在同一个包内部：`ink ↔ ocr_review`（都在 `page/mask`）、`cache_policy ↔ translation_cache`（都在 `store`）。

### A3. 内层：macOS 应用 `macos/Sources/`

Swift 仍然编译成单一模块（swiftc 直接编译所有源文件），目录只用来约定分层：

```
macos/Sources/
├── App/                       L4 入口
│   └── KomaApp.swift          ← KomaReader.swift 中的 KomaReaderApp(@main) + KomaAppDelegate
├── Reader/                    L3 状态中枢：Reader(ObservableObject) 拆成按功能分的扩展
│   ├── Reader.swift           属性、初始化、页面选择/加载（loadFolder/select/reloadPage…）
│   ├── Reader+Models.swift    模型/连接/引擎：savedConnection…refreshModels, release*Model
│   ├── Reader+Typography.swift typographyOverride…reflowCurrentPageTypography, prepareReadingRegions
│   ├── Reader+Editing.swift   move/saveEdit/setPreserveBubble/confirmOCR/editBlock/retryBlock
│   ├── Reader+Crop.swift      beginCrop…saveCrop
│   ├── Reader+Processing.swift run/runQueue/cancel/enhanceChapter/pageCacheChange/refreshChapterCache
│   ├── Reader+Export.swift    defaultChapterExportOptions/checkChapterExportPage/chapterLayoutPage/exportChapter
│   ├── Reader+Lifecycle.swift startup/prepareForShutdown/shutdown*
│   └── ReaderWorkspaceState.swift
├── Features/                  L2 界面（只有这一层可以引用 Reader 并编写 View）
│   ├── Workspace/   ReaderWorkspaceView, ImagePanController, ReaderPagePicker, ReaderBlockMarker, ReadingOverlayView
│   ├── Inspector/   ReaderInspectorView, ReaderInspectorDivider, InspectorTypographyView, ReaderTextFrameEditor
│   ├── Crop/        ReaderCropCanvas, ReaderCropReviewPanel
│   ├── Glossary/    ReaderGlossaryView, GlossaryTermEditor
│   ├── ChapterReview/ ChapterReview(Session), ReaderChapterReviewView
│   ├── Export/      ExportPreflight(Session), ReaderExportOptionsView, ChapterLayoutReviewEditor
│   ├── Settings/    TranslationSettingsView(← TranslationConnection.swift 改名), ReaderProcessingSettingsView
│   ├── Diagnostics/ ReaderDiagnosticsView
│   └── Shared/      ReaderAppearance
├── Domain/                    L1 纯逻辑与数据：不引用 Reader，不写 View
│   ├── PageModel.swift        ← ReadingLayout.swift 中的 Codable 数据类型（OCRReview, TextBlock, PageResult, ReadingRegion, ReadingTextStyle…）
│   ├── ReadingLayout.swift    排版引擎（CoreText 部分）
│   ├── ReaderCropCorrection.swift, WorkGlossary.swift, PageCacheEdits.swift
│   └── Export/  ChapterExport.swift, ChapterTypography.swift, ChapterLayoutReview.swift
└── Core/                      L0 与 Rust 核心和本地配置打交道
    ├── NativeCoreService.swift, ReadingOverlayService.swift
    ├── NativeCoreDTO.swift    ← KomaReader.swift 中的 NativeLoadedPage, OCRReconciliation
    └── TranslationLocalConfig.swift
```

规则：
- `Core/`、`Domain/` 不引用 `Reader`、不定义 `View`。`Domain/` 允许 `import AppKit/CoreText`，因为排版需要。
- `Reader/` 不定义 `View`。
- `Features/` 之间尽量不要互相引用；需要共享的放到 `Features/Shared/`。
- **注意**：`ReaderCropCorrection.swift` 里有 `extension TextBlock`，`InspectorTypographyView.swift` 里有 `ReadingTextDirection` 的扩展。搬动时不要拆散声明，也不要重复声明。

---

## B. 执行步骤（给执行者）

### 通用要求

- 每个阶段一个 commit，提交信息用中文，说明本阶段做了什么。
- **所有移动都用 `git mv`**，保留历史。
- 每个阶段结束都必须通过 **全量验证**（下文 V），失败就在本阶段内修好，不要带到下一阶段。
- 只做本文写明的改动。**不顺手重写逻辑、不格式化无关代码、不改协议和缓存格式。**
- 搬完以后用 `git grep` 检查旧路径还有没有残留引用。

### 全量验证 V

```sh
python3 tools/core/cargo.py build --release          # B1 之前写 tools/rust_migration/cargo.py
python3 tools/core/cargo.py test
macos/.venv/bin/python -m unittest discover -s core/python -p 'test_*.py'
zsh macos/scripts/build.sh                           # Swift 应用完整构建
macos/.venv/bin/python scripts/check_regressions.py --native
# 如果本地有 macos/tests/*Tests.swift：再加 --swift
```

另外记录 `cargo build` 的 warning 数量，不得比 B0 基线多。

### B0. 基线（开始前）

1. **当前工作区有大量未提交修改和未跟踪文件**（`glossary.rs`、`runtime_*.rs`、`server_chapter_ocr.rs`、`vision_pipeline/`、多个 Swift 新文件等）。**先请用户确认提交或暂存，再开始。** 绝不能在脏工作区上执行 `git mv`。
2. 在干净的工作树上跑一遍 V，记录结果和 warning 数作为基线。
3. 新建分支 `refactor/layering`。

### B1. 外层（只移动，不改代码逻辑）

1. `git mv tools/rust_migration tools/core`。更新所有引用：`macos/scripts/build.sh`（`../tools/rust_migration/cargo.py`）、`scripts/check_regressions.py`（`sys.path` 和 `verify_*.py` 的路径）、`scripts/migrate_structure.py`、`tools/core/fixtures.py`、`tools/core/verify_sr_cancellation.py`、`core/README.md`、`README*.md`、`macos/README*.md`、`docs/*.md`。
2. `git mv macos/tools macos/Helpers`。更新 `macos/scripts/build.sh`、`macos/scripts/build_realcugan.sh` 和相关文档。
3. 重排 docs：按 A1 移到 `docs/architecture/` 和 `docs/records/`，把 `进度汇总/` 移到 `docs/history/进度汇总/`，并修正所有 Markdown 相对链接。
4. `git grep -nE 'rust_migration|macos/tools|进度汇总/'` 检查。**只允许 `docs/history/` 内部的历史记载里残留旧路径。**
5. 跑 V，然后提交。

### B2. Rust：纯搬迁（不改函数体）

1. 按 A2 的映射表 `git mv`，建立父模块文件（`image.rs`、`store.rs`、`models.rs`、`page.rs`、`page/mask.rs`、`page/layout.rs`、`page/inpaint.rs`、`translate.rs`、`runtime/export_source.rs` 等），删除所有 `#[path]`。
2. 只改 `mod` 声明和 `use crate::…` / `crate::x::` 路径；`protocol::` 改成 `jsonl::`。
3. **`runtime/display_cache.rs` 中的 `include_bytes!` 列表必须指向新路径**（例如 `../page/inpaint/reading.rs`、`../../python/model_worker.py`），且列表内容和顺序保持不变。
4. 测试里用到的 `core/python/...` 字符串保持不变（目录没有移动）。
5. 本阶段暂时不处理 A2 列出的 4 处违规依赖，它们只是换了路径。
6. 跑 V，然后提交。

> ⚠ **缓存影响**：`display_cache` 用源码内容算显示缓存的身份。B2/B3 改了 `use` 路径，用户已有的显示缓存都会作废一次，下次打开会重新生成（要重新跑修补模型）。这是预期内的代价。**不要为了避开它去改哈希机制。** 在提交说明和 `layering.md` 里写明这一点。

### B3. Rust：修复 4 处违规依赖

按 A2 表格逐条处理，每条改完都编译一次。完成后新增 `tools/core/check_layers.py`：

- 扫描 `core/src/**/*.rs`，跳过 `#[cfg(test)]` 之后的部分，解析 `use crate::{…}`（包括多行写法）和 `crate::xxx::` 引用；
- 按 A2 的层级表把每个文件归到顶层包（`page/*` 再归到子包）；
- 违反规则 1 或 3 时打印 `文件 → 目标` 并以非零状态退出；
- 在 `scripts/check_regressions.py --native` 里调用它。

跑 V（`check_layers.py` 必须通过），然后提交。

### B4. Rust：拆分 `main.rs`

按 A2 拆到 `cli/`。子命令名、参数、默认值和输出格式都保持不变。可以用 `koma-core --help` 和每个子命令的 `--help` 做前后对比。跑 V，然后提交。

### B5. Swift：目录搬迁

1. 按 A3 `git mv`。本阶段只搬整个文件，不拆分文件。
2. `macos/scripts/build.sh` 把 `Sources/*.swift` 改成递归收集（例如 zsh 的 `Sources/**/*.swift(N)`）。
3. `scripts/check_regressions.py` 把 `glob('*.swift')` 改成 `rglob('*.swift')`。
4. 跑 V（包括 `build.sh` 构建出 `Koma.app`，以及 `macos/scripts/build_and_run.sh --verify` 启动 10 秒不崩溃），然后提交。

### B6. Swift：拆分大文件

1. 把 `KomaReader.swift` 拆成 `App/KomaApp.swift`、`Core/NativeCoreDTO.swift` 和 `Reader/Reader*.swift`（拆法按 A3 的方法分组）。
   - `#if !KOMA_REVIEW_HARNESS` 必须继续包住 `@main struct KomaReaderApp`。
   - Swift 的 `private` 只在本文件内可见，所以扩展拆到其他文件后，被跨文件访问的 `private` 成员要改成默认的 internal。**只放宽确实需要的成员**；只读的 `@Published` 属性用 `private(set)`。
   - **存储属性只能放在 `Reader.swift` 主体里**，扩展中只放方法。
2. `ReadingLayout.swift`：把 Codable 数据类型移到 `Domain/PageModel.swift`，排版引擎留在原文件。
3. `TranslationConnection.swift` 改名为 `Features/Settings/TranslationSettingsView.swift`（文件里实际只有 `TranslationSettingsView`）。
4. `ReaderWorkspaceView.swift`（714 行）把 `ReaderCanvasView`、`ReaderStatusView` 拆成同目录下的独立文件，原来的 `private struct` 改为 internal。
5. 跑 V + `build_and_run.sh --verify`，再手动打开一次应用做冒烟检查：选择文件夹、翻页、选中文字框、打开导出窗口。然后提交。

### B7. 文档与收尾

1. 把本文 A 部分整理成 `docs/architecture/layering.md`。内容包括：最终目录树、层级规则、`check_layers.py` 的用法、运行时和产物目录一览（A1 非目标里列出的那些路径）、缓存作废说明。
2. 更新 `core/README.md`、`macos/README*.md`、`docs/development*.md` 中的文件路径。
3. 删除本文件（`restructure-plan.md`），或者移到 `docs/records/`。
4. 跑 V，然后提交。

### 完成标准

- `core/src` 根目录只剩 `main.rs`、`compat.rs`、`jsonl.rs`、`super_resolution.rs` 和各个包的父模块文件；全仓库没有 `#[path`。
- `check_layers.py` 通过，并且已接入 `check_regressions.py --native`。
- `macos/Sources` 根目录没有散落的 `.swift` 文件；`KomaReader.swift` 已删除；没有单个文件超过 600 行（`ReadingLayout.swift` 的排版引擎例外）。
- V 全部通过，warning 数不多于基线，应用能启动并通过冒烟检查。
- `git grep` 查不到旧路径（`docs/history/` 除外）。
