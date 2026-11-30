# Koma 的目录与依赖规则

日常启动入口是仓库根目录的 `启动 Koma.command`。阅读器使用 SwiftUI，Rust 核心通过 JSONL 接收任务，检测、OCR 和修补由核心启动的 Python 模型进程执行。构建命令见[开发说明](../development.md)。

```text
启动 Koma.command
core/
  Cargo.toml · Cargo.lock · build.rs
  src/                         Rust 引擎
  python/                      模型进程与单元测试
  native/ · resources/ · LICENSES/
macos/
  Sources/                     Swift 阅读器
  Helpers/                     MetalFX、RealCUGAN 辅助程序源码
  Resources/ · patches/ · release/ · scripts/
scripts/                       安装、迁移、发布和回归检查入口
tools/core/                    Cargo 封装、OpenCV 构建、原生差分回归
docs/
  development.md · development.en.md
  architecture/                架构与实现说明
  records/                     评审、实测与交接记录
  history/进度汇总/            日期归档
  licenses/
samples/                       内置样页
```

## Rust 核心

生产代码可以依赖本包和更低层的包。同层的不同包各自独立。模块使用同名父文件和子目录组织，例如 `translate/client.rs` 和 `translate/client/unload.rs`。父模块用 `pub(crate) mod` 声明子模块，跨包引用写出真实的 `crate::` 路径。

| 层 | `core/src/` 中的包或入口 | 职责 |
|---|---|---|
| L6 | `main.rs`、`cli/` | Clap 参数与分发。处理函数分在 serve、translate、display、recognize、probes。 |
| L5 | `server.rs`、`server/` | 常驻 JSONL 服务、任务分发、跨页调度与章节 OCR。 |
| L4 | `runtime.rs`、`runtime/` | 页面会话、编辑与历史、校对、译名复核、导出与显示缓存。 |
| L3 | `translate/` | 服务客户端、会话管理、翻译协议、普通与视觉翻译、作品译名。 |
| L2 | `page/`、`super_resolution.rs` | 页面文字块、蒙版、结构、修补与显示区域，以及独立的超分模块。 |
| L1 | `image/`、`store/`、`models/` | 图像编解码，原子写入与缓存配额，模型子进程与图像交换。 |
| L0 | `compat.rs`、`jsonl.rs` | 兼容既有页面 JSON 和受限 JSONL 读行。 |

`page/block.rs` 保存基于文字块字段的纯判定。页内依赖方向如下，箭头从调用方指向依赖方。

```text
layout ──┐
         ├──→ mask ──→ block
inpaint ─┘
```

`layout` 和 `inpaint` 也可以直接使用 `block`，两者之间保持独立。页面版本冲突由 `store/persistence.rs` 定义。翻译的文件观察器和已确认译文的凭据判断由 `translate/pipeline.rs` 实现，页面会话直接调用这些接口。

从仓库根目录运行下列命令检查 Rust 层次。检查器扫描生产代码的绝对引用和分组导入，跳过测试专用项。每条违规会显示源文件与目标路径，检查失败时返回非零状态。原生回归也会执行这项检查。

```sh
python3 tools/core/check_layers.py
python3 tools/core/cargo.py build --release
KOMA_TEST_CORE="$PWD/core/target/release/koma-core" macos/.venv/bin/python scripts/check_regressions.py --native
```

## Swift 阅读器

`macos/scripts/build.sh` 递归收集 `macos/Sources/` 下的 Swift 源码，并编译成一个模块。目录约定了职责。

| 目录 | 内容 |
|---|---|
| `App/` | `KomaApp.swift` 包含应用入口和委托。 |
| `Reader/` | `Reader.swift` 保存状态、初始化与页面加载。扩展分别处理模型、排版、编辑、框选、章节处理、导出与生命周期。`ReaderWorkspaceState.swift` 保存工作区交互状态。 |
| `Features/` | Workspace、Inspector、Crop、Glossary、ChapterReview、Export、Settings、Diagnostics、Shared。界面在这里读取 Reader，共用组件放在 Shared。 |
| `Domain/` | `PageModel.swift` 定义页面数据，`ReadingLayout.swift` 负责排版。此外包括框选、作品译名、页面缓存编辑，以及 `Export/` 下的导出和排版复核。 |
| `Core/` | Rust 服务通信、原生回复数据结构与本地连接配置。 |

Core 和 Domain 保持独立于 Reader 和视图。Domain 可以使用 AppKit、CoreText 和 ImageIO 处理图像及排版。Reader 管理状态和操作，视图由 Features 组织。

## 本地运行目录

| 路径 | 用途 |
|---|---|
| `.models/` | 已安装的模型权重。 |
| `.runtime/` | 本地构建依赖、验证资料与任务临时文件。 |
| `macos/.venv/` | Python 模型运行环境。 |
| `macos/.runtime/ollama/` | 项目管理的本地 Ollama。 |
| `macos/.build/` | 编译好的 MetalFX 与 RealCUGAN 辅助程序。 |
| `macos/dist/Koma.app` | 源码构建的日常阅读器，其 Info.plist 记录仓库位置。 |
| `core/target/` | Cargo 构建目录，日常应用使用 `release/koma-core`。 |
| `dist/` | 本地发行包。 |

显示缓存的身份包含实现源码。迁移模块和抽取文字块判定会改变身份，升级后的首次读取会重新生成显示结果，需要修补的页面会重新调用模型。识别、译文和手改使用各自的持久化数据。身份计算仍覆盖原有实现，包括从翻译协议移入 `page/block.rs` 的文字块判定。
