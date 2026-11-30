# Koma · macOS

简体中文 | [English](README.en.md) | [项目首页](../README.md)

本页说明 `main` 中的 macOS 阅读器源码构建。架构和历史验收见[项目首页](../README.md)。以下命令均在仓库根目录执行。

## 首次准备

要求 Apple Silicon、macOS 14+、可用的 `xcrun swiftc`、Rust/Cargo、Python 3 和 uv。从源码构建的 Koma 还依赖项目内原生 OpenCV、Python 3.12 环境和模型权重。

先构建项目内 OpenCV 4.11.0，不写入系统库目录（首次会下载源码和构建工具）：

```sh
python3 -m venv .runtime/build-tools
.runtime/build-tools/bin/python -m pip install cmake==3.31.6 ninja==1.11.1.4
python3 tools/rust_migration/build_opencv.py \
  --directory .runtime/native-deps \
  --cmake .runtime/build-tools/bin/cmake \
  --ninja .runtime/build-tools/bin/ninja
```

若已经有本项目可用的 `macos/.venv` 和 `.models/`，无需重复安装。新环境可选择下列一种准备方式：

**使用已有 oMLX 服务：**只准备识别与修补依赖，oMLX 及其视觉/语言模型由用户在现有服务中配置。

```sh
uv venv --python 3.12 macos/.venv
uv pip install --python macos/.venv/bin/python -r macos/requirements.lock
macos/.venv/bin/python scripts/prepare_models.py
python3 macos/scripts/setup_reading_model.py
```

以上命令会下载 OCR/检测及约 197 MiB 的背景修补权重。已安装的权重由运行时离线读取，不会在阅读时自动下载。

**需要项目内 Ollama 和 Qwen3 4B：**在 OpenCV 准备完成后执行旧安装器，再安装背景模型：

```sh
python3 macos/scripts/setup.py
python3 macos/scripts/setup_reading_model.py
```

此安装器会建立 Python 环境、下载 OCR、Ollama 与 Qwen3 4B，必要时启动本地 Ollama 完成模型下载，最后构建 Koma。仅使用现有 oMLX 时不需要此步骤；安装器也不会代为安装 Rust 或构建原生 OpenCV。安装完成后可使用下方的双击入口。

## 构建与启动

日常双击仓库根目录的 **[启动 Koma.command](../启动%20Koma.command)**，或本目录的 **启动.command**。两者共用 `scripts/build_and_run.sh --open`：已构建就直接打开，已运行就切回窗口；缺少应用/核心构建产物或移动仓库后自动构建并检查启动。首次依赖未准备时会保留具体错误，提示按本页完成准备，不自动安装或下载模型。

```sh
# 构建、启动，并检查进程持续存活 10 秒
./macos/scripts/build_and_run.sh --verify

# 只构建，不启动应用或翻译服务
zsh macos/scripts/build.sh

# 打开已构建的 Koma
open macos/dist/Koma.app
```

输出应用为 `macos/dist/Koma.app`，标识 `local.koma.reader.rust`。更新源码后，运行 `--verify` 重新构建并重启当前仓库的应用。`--logs` 可查看日志，`--debug` 可进入 LLDB。应用按构建时记录的仓库路径查找核心、环境和模型，移动仓库后须重新构建。

首次访问桌面中的漫画或运行环境时，请完成 macOS 文件夹授权。`--verify` 是启动检查，不代替实际翻译或界面验收。

1. 点击「打开文件夹」，选择直接包含图片的文件夹。
2. 点击「识别并翻译」。也可以通过「更多」菜单只识别日文，或翻译整个文件夹。
   关闭前置增强时，整册任务先交付首张有译文的页面，再分段识别和翻译。临时服务错误会自动重试一次，已完成的译文继续保存在页缓存中。
3. 底部切换「原图 / 文字框 / 中文」和缩放比例。开启超分时，「原图」显示为「增强原文」。「适合窗口」会完整显示整页。点击页码展开缩略图，也可用两侧箭头翻页。
4. 在右侧对白栏编辑选中的文本，点击「保存修改」写入缓存。切换对白或翻页会保留本次运行中的草稿。只修改日文会清除旧译文，同时修订日文和中文会一并保存。
5. 重新翻译单句前先保存编辑，再点击「重新翻译」。底部「对白」按钮可收起或展开对白栏。可拖动左侧分隔线调整对白栏宽度。选中对白后，展开「排版」调整字体、字号和方向。「重排本页」沿用已保存的译文。
6. 顶部「处理设置」可选择超分、翻译方式、服务和模型。「整章超分」按当前设置处理整个文件夹，前置增强关闭时使用 MetalFX。切换超分设置会复用本翻译方式下的识别、译文和手改记录。参见[超分说明](../docs/macos-super-resolution.md)。
7. 打开底部「本页诊断」，查看图像实际像素尺寸及超分、识别、翻译和回填状态。点击异常对白可定位到编辑区，也可从这里在访达中找到本机日志。

仓库根目录 `samples/` 中的两张原创 WebP 测试图包含横排和竖排日文，可用于检查流程，不代表真实漫画上的识别准确率。

疑似网点或空白的识别框会暂停翻译与回填。可在「本页诊断」定位，核对原图后，在对白栏点击「确认为文字，恢复处理」。保存、停止处理、恢复旧译文和广色域导出的修复记录见[Mac 流程检查](../docs/macos-flow-audit.md)。

### 漏字与排版位置

点击「圈选补识别」进入补字模式。在原图上框住一列或一行漏字，右栏会显示识别结果、建议去向和拼好的整句。一次圈住多条对白时，画布放大这一区域，继续在里面分别框出漏字。整圈只用于定位。每一处都可改字、重框、选择目标对白或新增对白。去向不明确时，先比较两个候选结果，再选要补到哪条对白。已有框可能包含漏字，范围重叠时请对照原图核对。可同时填写整句中文译文。确认后一次保存本页所有补字，未更换的旧译文保留为待核对，取消则放弃本次补字。

切到「中文」并展开对白栏，选中要调整的对白。拖动排字框内部可以移动中文，拖动左右手柄可以调宽。原字仍在原处清除。位置随章节保存并用于导出。在对白的「排版」中点「恢复位置」可恢复自动布局并保留字号。

### 保留原框

在右侧编辑区选中对白，再切换为「保留原框」。同一气泡内归为一组的对白一起保留，后续处理会跳过该气泡的翻译、清字和回填。气泡边界无法确定时，保留当前识别框。选择「翻译此框」可恢复处理。该选择立即写入当前翻译方式的本地缓存，已有译文也会保留。

### 导出漫画

1. 点击顶部「导出漫画」，选择整章或指定页码。页码与底部页码一致，可输入 `1、3、5–8`。
2. 选择本次导出的译文来源。默认使用阅读器当前方式，切换只对本次导出生效。检查完成后，按页查看缺少识别结果、待核对的文字框和另一种方式里的手改。可以切换来源、返回阅读器核对该页，或继续使用所选来源。两份译文各自保存。
3. 若只有普通翻译结果，视觉辅助可沿用识别框和已保存的手改，普通机翻需要在视觉模式下重新翻译。若只有视觉结果，导出普通翻译需要先处理该页。
4. 设置文件夹名称和保存位置，再开始导出。确认前若译文发生变化，窗口会更新检查结果。新安装默认使用系统「文稿」目录，成功后应用会记住所选位置。

应用将增强图和已有中文排版合成为 PNG，沿用当前超分设置，前置增强关闭时使用 MetalFX。文件按章节原页码命名，例如 `001.png`、`003.png` 和 `005.png`。保留原框的气泡、缺少译文或暂无法回填的区域保留原文。导出在本机完成，遇到同名文件夹会自动加编号，完成后可点击「在访达显示」。

如果有文字未能回填，可在完成窗口或状态栏查看对应页码、文字框编号和原因，再到该页核对。

## 开发、数据与验证

Swift 的 `NativeCoreService.swift` 通过 JSONL 管道连接 `core/target/release/koma-core serve`。Rust 负责队列、缓存、翻译请求、页面分析及背景合成；`core/python/model_worker.py` 仅运行 CTD/Manga OCR/LaMa 推理；Swift 保留排版与绘制。历史差分检查从固定的 Git 提交读取旧 Python 实现，应用构建和运行只使用本仓 Mac 源码。

| 路径 | 用途 |
| --- | --- |
| `macos/.venv/`、`.models/` | Python 模型环境、已安装权重 |
| `.runtime/native-deps/`、`core/target/` | 原生 OpenCV、Rust 构建产物 |
| `macos/.runtime/ollama/` | 可选的项目内 Ollama |
| `~/Library/Application Support/KomaReaderRust/config.json` | 源码构建的连接配置 |
| 同目录 `pages/`、`pages/vision-v1/` | 普通/视觉结果与手工编辑 |
| 同目录 `reading-native-v1/`、`native-core.log` | 原生显示缓存、服务日志 |

首次可只读复制旧版 `KomaReader` 的配置和对应页面，后续编辑保存在 `KomaReaderRust`。普通和视觉模式的编辑各自保存。

公开检出可运行模型进程协议基础测试，无需真实模型权重或翻译服务。

```sh
macos/.venv/bin/python scripts/check_regressions.py
```

准备好原生依赖后，可用 `python3 tools/rust_migration/cargo.py test` 运行 Rust 单元测试。

2026-11-08 的迁移验收覆盖 35 页真实 OCR 与像素对照、模拟 HTTP 流程、控制器及实际窗口。数字与计时口径见[验收报告](../docs/rust-core-validation.md)，当前回归入口见[核心说明](../core/README.md)。私人漫画、缓存及 `.runtime/rust-migration/pages.json` 未提交，克隆仓库不附带这套 35 页测试数据。

## 翻译服务：Ollama / oMLX

在阅读器中打开接口/服务设置，选择服务，填写地址与可选 API Key，获取模型列表、选择模型后保存。oMLX 默认为 `http://127.0.0.1:8000/v1`，Ollama 默认为 `http://127.0.0.1:11439`。oMLX 需自行运行，应用不会启停它。

开发期间，服务、接口地址、模型和可选 API Key 保存在 `~/Library/Application Support/KomaReaderRust/config.json`，不放入仓库。配置是明文文件，权限为 `0600`，仅当前用户可读写；每次保存均原子替换。设置中的「将 API Key 保存在本地配置文件」不勾选时，密钥只用于本次运行，并从该服务的持久配置中清除。应用不会读取、写入或弹出系统钥匙串授权；钥匙串接入留待稳定后再处理。

首次没有 `KomaReaderRust` 配置时，可从旧版 `KomaReader` 配置只读导入独立副本；没有旧版配置则使用已有偏好中的服务、地址和模型，不读取旧钥匙串密钥。JSON 格式错误、版本不支持或权限异常会显示具体文件位置与修复提示，并阻止自动连接和覆盖原配置。手工修改前先退出应用；修复文件，或将它移走保留备份后，重新启动。

配置格式示例（不需要认证时 `apiKey` 填空字符串；`connections` 每个服务最多一项）：

```json
{
  "version": 1,
  "selectedProvider": "omlx",
  "connections": [
    {
      "provider": "omlx",
      "baseURL": "http://127.0.0.1:8000/v1",
      "model": "your-local-model",
      "apiKey": ""
    }
  ]
}
```

切换服务后重新生成机器译文，手改译文继续保留。操作、CLI 参数和真实样例记录见[接入与验证说明](../docs/omlx-integration-2026-11-07.md)；该历史记录中的钥匙串说明已由上述本地配置方案替代。

如果本地有 `macos/tests/ConnectionConfigTests.swift`，可直接检查连接配置，无需启动应用或模型。

```sh
mkdir -p macos/.build
xcrun swiftc -parse-as-library macos/Sources/TranslationLocalConfig.swift macos/tests/ConnectionConfigTests.swift -o macos/.build/connection-config-tests
macos/.build/connection-config-tests
```

## 鼠标拖动图片

在图片上按住鼠标左键并拖动，即可平移查看超出视窗的部分；从原图或译文区域开始拖动都可以。放大、缩小或换页后仍可继续拖动。短按文字框仍用于定位对白，滚轮和触控板也可继续滚动。

拖动会限制在图片边界内；缩小到整张图片都能显示时，图片保持原位。

## 视觉辅助翻译（oMLX）

顶部「处理设置」中的「翻译方式」可选择「普通翻译」或「视觉辅助」。视觉辅助将本页图像、文字坐标和 Manga OCR 识别出的日文发往已配置的 oMLX 服务。第 1、2 页只发送本页图像，第 3 页起会同时发送同章上一页原图作参考。页码按章节顺序计算，单页处理、整章处理和单句重译都遵循这一规则。翻译和 OCR 修正建议只针对本页。

每批最多处理 8 个文字框，关闭模型思考，强制按 JSON 结构返回译文和 OCR 修正建议，输出上限为 8192 token。请在模型菜单中选择支持多图输入的视觉模型，并确认 oMLX 服务及模型支持关闭思考和结构化输出。普通翻译继续使用原有文本流程。

选择「视觉辅助」后，点击「识别并翻译」，也可只识别、重译单句或批量处理。原文与中文仍可手动编辑；图片中发现的疑似 OCR 错误显示为「画面复核建议」，点击填入日文后，核对并保存才会修改原文。中日共用词的相同译文会保留并提示核对。

视觉结果保存到 `~/Library/Application Support/KomaReaderRust/pages/vision-v1/`，普通结果仍在 `pages/`。两种模式单独保存编辑；首次建立视觉结果时，可复用普通模式已有 OCR 和手动译文，后续修改不自动跨模式同步。图片长边最多 1775 像素；当前仍依赖 OCR 找框，漏检文字、拟声词不会自动补框。视觉模式不保证比普通翻译更准确，也不保证模型不会拒译。

视觉翻译实现位于 `core/src/vision_pipeline.rs`、`vision_image.rs` 和 `vision_decode.rs`，由 Rust 完成请求、编码及保存。[早期真实模型试用记录](../docs/macos-vision-1209806-2026-11-07.md)保留当时的 Python/钥匙串/白底方案，不代表当前实现。Rust 迁移使用确定的模拟回复做流程对照，没有重新进行真实语言模型质量评测。

## 中文气泡排版

「中文」模式在打开已有结果时，单独分析气泡和原文字范围，不调用翻译服务，也不改写漫画或译文缓存。同一气泡的碎片文字合并排版；有狭窄连接的双气泡会尝试分开。支持矩形旁白框、页底被截断的气泡；无封闭轮廓时，只在原文字范围内尝试排版。原图/文字框模式仍按原 OCR 框显示。

自动排版通常使用横排，遇到窄长的竖排区域时也会尝试竖排。可在「排版」中指定方向。横排时每行按气泡的实际轮廓寻找可用宽度，长句可以利用异形气泡的安全空间，不局限于单个内接矩形；不同译文保留段落分隔。自动字号按页面宽度计算，也可按原图像素手动设置。点击中文区域可定位对白，右侧可逐段编辑。

清字复用已安装的 Comic Text Detector 的逐像素文字蒙版，并限制在已翻译文字范围和气泡轮廓内。白底气泡清除笔画、标点和长划线；连续旁白按阅读顺序合并为横排段落，检测分镜线以避免跨栏合并。中文使用实际字宽换行、细描边增强对比，不铺长条纯白底。

复杂背景可使用本地 Anime LaMa 修补模型（约 197 MiB），只重建文字蒙版内的像素，保留蒙版外的画面。首次需要显式安装；阅读时不会联网下载，也不会启动 oMLX/Ollama：

```sh
python3 macos/scripts/setup_reading_model.py
```

权重保存于 `.models/anime-manga-big-lama.pt`，下载后核对发布方提供的校验值。来源：[IOPaint AnimeLaMa](https://github.com/Sanster/IOPaint/blob/main/iopaint/model/lama.py)。没有该模型时使用局部传统修补，复杂网点效果较弱。修补是在估计原字遮住的背景，仍可能留下模糊或纹理痕迹，不等于精确恢复原画。

显示结果和文字蒙版单独保存在 `~/Library/Application Support/KomaReaderRust/reading-native-v1/`；图片、译文、显示算法或模型变化后自动重建显示结果，已经翻译的旧页面无需重译。纯省略号、相同的数字保留原样，不算漏填；疑似页码误识别会保留原图并提示，手动核对保存后可覆盖。

旧缓存中的白色矩形不会直接作为回退覆盖；打开页面时重新检查背景和文字范围。译文不完整、排版空间不足或背景不可靠时保留原图，底部状态区提示译文暂未覆盖，可在右侧对白栏阅读完整译文。此项改善显示，不自动修正 OCR 或翻译语义，也不保证手写字、复杂背景、漏检文字和所有异形气泡都能覆盖。

显示分析入口为 `core/src/reading.rs`，几何、清字、合成分别位于 `geometry.rs`、`background.rs` 和 `texture.rs`；Swift 使用 `ReadingLayout.swift` / `ReadingOverlayView.swift` 排版绘制。历史基线中的 Python 排版代码提供对照行为，原生回归通过实际 Rust CLI 复用其合成输入断言。

已有本地测试文件时，可通过 `macos/.venv/bin/python scripts/check_regressions.py --local --native --swift` 运行共用、macOS Python、Rust 差分和 Swift 回归。各选项所需的用例见 [开发说明](../docs/development.md)。历史章节、模型与截图验收脚本已精简，旧结果保留在历史记录中。

翻译后，Koma 会保留模型供下一页复用。切换翻译模型或服务时，会向原服务请求卸载本次会话用过的旧模型。关闭最后一个阅读窗口或退出 Koma 时，会释放本次会话仍在使用的翻译模型。只想腾出内存时，在「处理设置」点击「释放当前模型」即可；所选模型会保留，下次需要翻译时自动加载。这个按钮也可用于释放旧版 Koma 留下的当前模型。

oMLX 与 Ollama 按模型释放内存。如果另一个客户端正在同一台 oMLX 服务上使用同一个模型，卸载也可能中断它的请求。Koma 退出时还会关闭自己的 OCR 工作进程，以及自己在 `127.0.0.1:11439` 启动的 Ollama 进程。
