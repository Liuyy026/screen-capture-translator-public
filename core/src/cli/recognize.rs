use anyhow::Result;
use serde_json::json;
use std::path::PathBuf;

pub(crate) async fn recognize(
    images: Vec<PathBuf>,
    output: PathBuf,
    python: PathBuf,
    worker: PathBuf,
    weights: PathBuf,
    release_between_pages: bool,
) -> Result<()> {
    // This development batch entrypoint never replaces prior output.
    std::fs::create_dir(&output)?;
    let mut models = crate::models::images::ImageModels::new(&python, &worker, &weights)?;
    let mut replies = vec![];
    for image in images {
        let started = std::time::Instant::now();
        let page = crate::page::layout::ocr::recognize(&image, &mut models).await?;
        let target = crate::store::persistence::cache_path(&image, &output)?;
        crate::store::persistence::atomic_json(&target, &page)?;
        replies
            .push(json!({"image":image,"cache":target,"seconds":started.elapsed().as_secs_f64()}));
        if release_between_pages {
            models.release_ocr().await?;
        }
    }
    models.shutdown().await?;
    println!("{}", serde_json::to_string(&replies)?);
    Ok(())
}

pub(crate) async fn model_health(python: PathBuf, worker: PathBuf, weights: PathBuf) -> Result<()> {
    let directory = tempfile::tempdir()?;
    let worker =
        crate::models::worker::ModelWorker::spawn(&python, &worker, directory.path(), &weights)
            .await?;
    worker.shutdown().await?;
    println!(
        "{}",
        json!({"ok": true, "protocol": 1, "models_loaded": false})
    );
    Ok(())
}

pub(crate) async fn model_run(
    python: PathBuf,
    worker: PathBuf,
    weights: PathBuf,
    workspace: PathBuf,
    requests: PathBuf,
) -> Result<()> {
    let jobs: Vec<serde_json::Value> = serde_json::from_slice(&std::fs::read(requests)?)?;
    let mut worker =
        crate::models::worker::ModelWorker::spawn(&python, &worker, &workspace, &weights).await?;
    let mut replies = Vec::with_capacity(jobs.len());
    for job in jobs {
        replies.push(
            worker
                .request(job, std::time::Duration::from_secs(300))
                .await?,
        );
    }
    worker.shutdown().await?;
    println!("{}", serde_json::to_string(&replies)?);
    Ok(())
}
