pub(crate) mod cli;
pub(crate) mod compat;
pub(crate) mod image;
pub(crate) mod jsonl;
pub(crate) mod models;
pub(crate) mod page;
pub(crate) mod runtime;
pub(crate) mod server;
pub(crate) mod store;
pub(crate) mod super_resolution;
pub(crate) mod translate;

use anyhow::Result;
use clap::{Parser, Subcommand};
use std::path::PathBuf;

#[derive(Parser)]
#[command(about = "Koma native processing core")]
struct Cli {
    #[command(subcommand)]
    command: Operation,
}

#[derive(Subcommand)]
enum Operation {
    /// Serve Koma over bounded JSONL on stdin/stdout.
    Serve(ServeArgs),
    /// Recognize pages with a persistent model adapter and native page assembly.
    Recognize {
        #[arg(required=true)] images:Vec<PathBuf>,
        #[arg(long)] output:PathBuf,
        #[arg(long)] python:PathBuf,
        #[arg(long)] worker:PathBuf,
        #[arg(long)] weights:PathBuf,
        #[arg(long)] release_between_pages:bool,
    },
    /// Encode exactly the visual-model image input, without sending it.
    VisionImage {
        #[arg(long)]
        image: PathBuf,
    },
    /// Translate an existing OCR page and checkpoint each batch atomically.
    Translate(TranslateArgs),
    /// Validate full native translation orchestration against fake services.
    TranslationProbe {
        #[arg(long)]
        requests: PathBuf,
    },
    /// Validate visual translation/cache seeding against controlled fixtures.
    VisionProbe {
        #[arg(long)]
        requests: PathBuf,
    },
    /// Rebuild OCR-side region metadata without mutating the input file.
    OverlayProbe {
        #[arg(long)]
        image: Option<PathBuf>,
        #[arg(long)]
        cache: PathBuf,
        #[arg(long,default_value="ensure",value_parser=["ensure","adjacent"])]
        mode: String,
    },
    /// Exercise response validation and prompt construction against fixtures.
    ProtocolProbe {
        #[arg(long)]
        requests: PathBuf,
    },
    /// Exercise transport/provider behavior against controlled test endpoints.
    ServiceProbe {
        #[arg(long)]
        requests: PathBuf,
    },
    /// List existing local translation models, without loading a model.
    ListModels {
        #[arg(long, default_value = "omlx")]
        provider: String,
        #[arg(long)]
        base_url: Option<String>,
    },
    /// Generate final display regions from immutable OCR/translation inputs.
    Display(DisplayArgs),
    /// Render local repair requests; optional model paths enable local LaMa.
    BackgroundRender {
        #[arg(long)]
        image: PathBuf,
        #[arg(long)]
        requests: PathBuf,
        #[arg(long)]
        mask: Option<PathBuf>,
        #[arg(long,requires_all=["worker","weights"])]
        python: Option<PathBuf>,
        #[arg(long,requires_all=["python","weights"])]
        worker: Option<PathBuf>,
        #[arg(long,requires_all=["python","worker"])]
        weights: Option<PathBuf>,
    },
    /// Inspect local restoration masks without running an image model.
    BackgroundProbe {
        #[arg(long)]
        image: PathBuf,
        #[arg(long)]
        requests: PathBuf,
        #[arg(long)]
        mask: Option<PathBuf>,
    },
    /// Inspect native balloon contours and source-bounded erasure geometry.
    GeometryProbe {
        #[arg(long)]
        image: PathBuf,
        #[arg(long)]
        cache: PathBuf,
        #[arg(long)]
        mask: Option<PathBuf>,
    },
    /// Inspect native display boxes and completed detached-stroke masks.
    InkProbe {
        #[arg(long)]
        image: PathBuf,
        #[arg(long)]
        cache: PathBuf,
        #[arg(long)]
        mask: Option<PathBuf>,
    },
    /// Run native grouping/synchronization without changing the input file.
    StructureProbe {
        #[arg(long)]
        image: Option<PathBuf>,
        #[arg(long)]
        cache: PathBuf,
        #[arg(long, default_value = "ensure", value_parser = ["ensure", "build", "sync"])]
        mode: String,
    },
    /// Rebuild panel metadata without mutating the source cache.
    PanelProbe {
        #[arg(long)]
        image: Option<PathBuf>,
        #[arg(long)]
        cache: PathBuf,
    },
    /// Decode images in native OpenCV and report exact BGR pixel hashes.
    ImageProbe {
        #[arg(required = true)]
        images: Vec<PathBuf>,
    },
    /// Validate the persistent model-process protocol without loading weights.
    ModelHealth {
        #[arg(long)]
        python: PathBuf,
        #[arg(long)]
        worker: PathBuf,
        #[arg(long)]
        weights: PathBuf,
    },
    /// Execute a model-only validation batch in a single persistent process.
    ModelRun {
        #[arg(long)]
        python: PathBuf,
        #[arg(long)]
        worker: PathBuf,
        #[arg(long)]
        weights: PathBuf,
        #[arg(long)]
        workspace: PathBuf,
        #[arg(long)]
        requests: PathBuf,
    },
}

#[derive(clap::Args)]
struct ServeArgs {
    #[arg(long)] ollama:Option<PathBuf>,
    #[arg(long)] cache_root:PathBuf,
    #[arg(long)] assets_root:PathBuf,
    #[arg(long)] seed_root:Option<PathBuf>,
    #[arg(long)] python:PathBuf,
    #[arg(long)] worker:PathBuf,
    #[arg(long)] weights:PathBuf,
}

#[derive(clap::Args)]
struct TranslateArgs {
    #[arg(long, requires = "image")]
    vision: bool,
    #[arg(long)]
    cache: PathBuf,
    #[arg(long)]
    destination: PathBuf,
    #[arg(long)]
    image: Option<PathBuf>,
    /// Original preceding page from this chapter, used only as visual context.
    #[arg(long, requires = "vision")]
    previous_image: Option<PathBuf>,
    #[arg(long)]
    status: Option<PathBuf>,
    #[arg(long)]
    metrics: Option<PathBuf>,
    #[arg(long)]
    model: String,
    #[arg(long, default_value = "omlx")]
    provider: String,
    #[arg(long)]
    base_url: Option<String>,
    #[arg(long,default_value="blocks",value_parser=["blocks","dialogues"])]
    unit: String,
    #[arg(long, default_value_t = 8)]
    batch_size: usize,
    #[arg(long)]
    block_id: Option<String>,
}

#[derive(clap::Args)]
struct DisplayArgs {
    #[arg(long)]
    image: PathBuf,
    #[arg(long)]
    cache: PathBuf,
    #[arg(long,requires="weights",conflicts_with="text_mask")]
    assets_dir:Option<PathBuf>,
    #[arg(long)]
    text_mask: Option<PathBuf>,
    #[arg(long,requires_all=["worker","weights"])]
    python: Option<PathBuf>,
    #[arg(long,requires_all=["python","weights"])]
    worker: Option<PathBuf>,
    #[arg(long,requires_all=["python","worker"])]
    weights: Option<PathBuf>,
}

#[tokio::main]
async fn main() -> Result<()> {
    match Cli::parse().command {
        Operation::Serve(args) => cli::serve::serve(args).await,
        Operation::Recognize {
            images,
            output,
            python,
            worker,
            weights,
            release_between_pages,
        } => {
            cli::recognize::recognize(
                images,
                output,
                python,
                worker,
                weights,
                release_between_pages,
            )
            .await
        }
        Operation::VisionProbe { requests } => cli::probes::vision_probe(requests).await,
        Operation::VisionImage { image } => cli::probes::vision_image(image),
        Operation::TranslationProbe { requests } => cli::probes::translation_probe(requests).await,
        Operation::Translate(args) => cli::translate::translate(args).await,
        Operation::OverlayProbe { image, cache, mode } => {
            cli::probes::overlay_probe(image, cache, mode)
        }
        Operation::ProtocolProbe { requests } => cli::probes::protocol_probe(requests),
        Operation::ServiceProbe { requests } => cli::probes::service_probe(requests).await,
        Operation::ListModels { provider, base_url } => {
            cli::translate::list_models(provider, base_url).await
        }
        Operation::Display(args) => cli::display::display(args).await,
        Operation::BackgroundRender {
            image,
            requests,
            mask,
            python,
            worker,
            weights,
        } => cli::display::background_render(image, requests, mask, python, worker, weights).await,
        Operation::BackgroundProbe {
            image,
            requests,
            mask,
        } => cli::probes::background_probe(image, requests, mask),
        Operation::GeometryProbe { image, cache, mask } => {
            cli::probes::geometry_probe(image, cache, mask)
        }
        Operation::InkProbe { image, cache, mask } => cli::probes::ink_probe(image, cache, mask),
        Operation::StructureProbe { image, cache, mode } => {
            cli::probes::structure_probe(image, cache, mode)
        }
        Operation::PanelProbe { image, cache } => cli::probes::panel_probe(image, cache),
        Operation::ImageProbe { images } => cli::probes::image_probe(images),
        Operation::ModelHealth {
            python,
            worker,
            weights,
        } => cli::recognize::model_health(python, worker, weights).await,
        Operation::ModelRun {
            python,
            worker,
            weights,
            workspace,
            requests,
        } => cli::recognize::model_run(python, worker, weights, workspace, requests).await,
    }
}
