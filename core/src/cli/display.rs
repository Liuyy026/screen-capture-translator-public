use anyhow::Result;
use serde_json::json;
use std::path::PathBuf;

pub(crate) async fn display(args: crate::DisplayArgs) -> Result<()> {
    let crate::DisplayArgs {
        image,
        cache,
        assets_dir,
        text_mask,
        python,
        worker,
        weights,
    } = args;
    let image_bytes = std::fs::read(&image)?;
    let cache_bytes = std::fs::read(&cache)?;
    let page: serde_json::Value = serde_json::from_slice(&cache_bytes)?;
    let store = assets_dir.map(|root| crate::runtime::display_cache::Store {
        root,
        weights: weights.as_ref().expect("required model weights").clone(),
    });
    let key = store
        .as_ref()
        .map(|store| store.key(&image_bytes, &cache_bytes))
        .transpose()?;
    if let Some(reply) = store
        .as_ref()
        .and_then(|store| store.load(key.as_deref().unwrap()))
    {
        println!("{}", serde_json::to_string(&reply)?);
        return Ok(());
    }
    let mut models = if let (Some(python), Some(worker), Some(weights)) = (python, worker, weights)
    {
        Some(crate::models::images::ImageModels::new(
            &python, &worker, &weights,
        )?)
    } else {
        None
    };
    let source = text_mask
        .as_deref()
        .map(crate::image::codec::decode_gray)
        .transpose()?;
    let reply = crate::runtime::display_cache::generate(
        &image_bytes,
        &page,
        source,
        models.as_mut(),
        store.as_ref(),
    )
    .await?;
    if let Some(store) = &store {
        store.save(key.as_deref().unwrap(), &reply)?;
    }
    if let Some(models) = models {
        models.shutdown().await?;
    }
    println!("{}", serde_json::to_string(&reply)?);
    Ok(())
}

pub(crate) async fn background_render(
    image: PathBuf,
    requests: PathBuf,
    mask: Option<PathBuf>,
    python: Option<PathBuf>,
    worker: Option<PathBuf>,
    weights: Option<PathBuf>,
) -> Result<()> {
    let color = crate::image::codec::decode_color(&image)?;
    let gray = crate::image::codec::display_gray(&image)?;
    let source = mask
        .as_deref()
        .map(crate::image::codec::decode_gray)
        .transpose()?;
    let requests: Vec<serde_json::Value> = serde_json::from_slice(&std::fs::read(requests)?)?;
    let mut models = if let (Some(python), Some(worker), Some(weights)) = (python, worker, weights)
    {
        Some(crate::models::images::ImageModels::new(
            &python, &worker, &weights,
        )?)
    } else {
        None
    };
    let mut replies = vec![];
    for request in requests {
        let boxes: Vec<crate::page::mask::ink::Box4> =
            serde_json::from_value(request["boxes"].clone())?;
        let clip = request["clip_path"]
            .as_str()
            .map(|path| crate::image::codec::decode_gray(std::path::Path::new(path)))
            .transpose()?;
        let origin: [i32; 2] =
            serde_json::from_value(request.get("clip_origin").cloned().unwrap_or(json!([0, 0])))?;
        let plan = crate::page::inpaint::background::prepare(
            &gray,
            &boxes,
            clip.as_ref().map(|m| (m, origin)),
            crate::compat::truth(&request["textured"]),
            source.as_ref(),
        )?;
        replies.push(
            plan.render(
                if crate::compat::truth(&request["color"]) {
                    Some(&color)
                } else {
                    None
                },
                models.as_mut(),
            )
            .await?,
        );
    }
    if let Some(models) = models {
        models.shutdown().await?;
    }
    println!("{}", serde_json::to_string(&replies)?);
    Ok(())
}
