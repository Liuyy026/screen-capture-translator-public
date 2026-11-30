use anyhow::Result;
use serde_json::json;
use std::path::PathBuf;

pub(crate) async fn vision_probe(requests: PathBuf) -> Result<()> {
    let requests: Vec<serde_json::Value> = serde_json::from_slice(&std::fs::read(requests)?)?;
    let mut replies = vec![];
    for request in requests {
        replies.push(crate::translate::vision::probe(&request).await?);
    }
    println!("{}", serde_json::to_string(&replies)?);
    Ok(())
}

pub(crate) fn vision_image(image: PathBuf) -> Result<()> {
    let encoded = crate::image::vision_input::encode(&image)?;
    println!(
        "{}",
        json!({"url":encoded.url,"width":encoded.width,"height":encoded.height})
    );
    Ok(())
}

pub(crate) async fn translation_probe(requests: PathBuf) -> Result<()> {
    let requests: Vec<serde_json::Value> = serde_json::from_slice(&std::fs::read(requests)?)?;
    let mut replies = vec![];
    for request in requests {
        replies.push(crate::translate::pipeline::probe(&request).await?);
    }
    println!("{}", serde_json::to_string(&replies)?);
    Ok(())
}

pub(crate) fn overlay_probe(image: Option<PathBuf>, cache: PathBuf, mode: String) -> Result<()> {
    let mut page: serde_json::Value = serde_json::from_slice(&std::fs::read(cache)?)?;
    if mode == "adjacent" {
        let gray = crate::image::codec::decode_gray(
            image
                .as_deref()
                .ok_or_else(|| anyhow::anyhow!("image required"))?,
        )?;
        let first = serde_json::from_value(page["first"].clone())?;
        let second = serde_json::from_value(page["second"].clone())?;
        println!(
            "{}",
            crate::page::layout::overlay::adjacent(
                &gray,
                first,
                second,
                crate::compat::truth(&page["vertical"])
            )?
        );
    } else {
        let changed = crate::page::layout::overlay::ensure(&mut page, image.as_deref())?;
        println!(
            "{}",
            serde_json::to_string(&json!({"changed":changed,"page":page}))?
        );
    }
    Ok(())
}

pub(crate) fn protocol_probe(requests: PathBuf) -> Result<()> {
    let requests: Vec<serde_json::Value> = serde_json::from_slice(&std::fs::read(requests)?)?;
    let replies: Vec<_> = requests
        .iter()
        .map(|r| match crate::translate::protocol::protocol_probe(r) {
            Ok(value) => json!({"ok":true,"value":value}),
            Err(e) => json!({"ok":false,"error":e.to_string()}),
        })
        .collect();
    println!("{}", serde_json::to_string(&replies)?);
    Ok(())
}

pub(crate) async fn service_probe(requests: PathBuf) -> Result<()> {
    let requests: Vec<serde_json::Value> = serde_json::from_slice(&std::fs::read(requests)?)?;
    let mut replies = vec![];
    for request in requests {
        replies.push(match crate::translate::client::probe(&request).await {
            Ok(value) => json!({"ok":true,"value":value}),
            Err(e) => json!({"ok":false,"error":e.to_string()}),
        });
    }
    println!("{}", serde_json::to_string(&replies)?);
    Ok(())
}

pub(crate) fn background_probe(
    image: PathBuf,
    requests: PathBuf,
    mask: Option<PathBuf>,
) -> Result<()> {
    let gray = crate::image::codec::display_gray(&image)?;
    let source = mask
        .as_deref()
        .map(crate::image::codec::decode_gray)
        .transpose()?;
    let requests: Vec<serde_json::Value> = serde_json::from_slice(&std::fs::read(requests)?)?;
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
        replies.push(
            crate::page::inpaint::background::prepare(
                &gray,
                &boxes,
                clip.as_ref().map(|m| (m, origin)),
                crate::compat::truth(&request["textured"]),
                source.as_ref(),
            )?
            .snapshot()?,
        );
    }
    println!("{}", serde_json::to_string(&replies)?);
    Ok(())
}

pub(crate) fn geometry_probe(image: PathBuf, cache: PathBuf, mask: Option<PathBuf>) -> Result<()> {
    let page: serde_json::Value = serde_json::from_slice(&std::fs::read(cache)?)?;
    let gray = crate::image::codec::display_gray(&image)?;
    let source = mask
        .as_deref()
        .map(crate::image::codec::decode_gray)
        .transpose()?;
    use opencv::prelude::*;
    let blocks = crate::compat::array(&page["blocks"]);
    let preserved = crate::page::mask::ink::preserved_markers(&page);
    let boxes: Vec<_> = blocks
        .iter()
        .map(|b| {
            if preserved.get(crate::compat::text(&b["id"])).is_some() {
                None
            } else {
                crate::page::mask::ink::clipped_box(b, gray.cols(), gray.rows())
            }
        })
        .collect();
    let (boxes, _) =
        crate::page::mask::ink::complete_vertical_strokes(&gray, &boxes, blocks, source.as_ref())?;
    let bubbles = crate::page::mask::geometry::bubbles(&gray, &boxes)?;
    let narrations =
        crate::page::mask::geometry::narration_groups(&gray, blocks, &boxes, &bubbles)?;
    let results: Result<Vec<_>> = bubbles.iter().map(|c| c.snapshot(&boxes)).collect();
    let narration_results: Result<Vec<_>> = narrations.iter().map(|c| c.snapshot(&boxes)).collect();
    let cached: Result<Vec<_>> = crate::compat::array(&page["overlay_regions"]).iter().map(|r| {
        let candidate = crate::page::mask::geometry::cached_shape(r, gray.cols(), gray.rows())?;
        use sha2::{Digest, Sha256};
        candidate.map(|c| Ok(json!({"origin": c.origin, "area": c.area,
            "mask_shape": [c.mask.rows(), c.mask.cols()], "mask_sha256": format!("{:x}", Sha256::digest(c.mask.data_bytes()?))}))).transpose()
    }).collect();
    println!(
        "{}",
        json!({"bubbles": results?, "narrations": narration_results?, "cached": cached?})
    );
    Ok(())
}

pub(crate) fn ink_probe(image: PathBuf, cache: PathBuf, mask: Option<PathBuf>) -> Result<()> {
    let page = serde_json::from_slice(&std::fs::read(cache)?)?;
    let gray = crate::image::codec::display_gray(&image)?;
    let source = mask
        .as_deref()
        .map(crate::image::codec::decode_gray)
        .transpose()?;
    println!(
        "{}",
        crate::page::mask::ink::probe(&page, &gray, source.as_ref())?
    );
    Ok(())
}

pub(crate) fn structure_probe(image: Option<PathBuf>, cache: PathBuf, mode: String) -> Result<()> {
    let mut page = serde_json::from_slice(&std::fs::read(cache)?)?;
    match mode.as_str() {
        "build" => crate::page::layout::structure::build(&mut page)?,
        "sync" => crate::page::layout::structure::sync(&mut page)?,
        _ => crate::page::layout::structure::ensure(&mut page, image.as_deref())?,
    }
    println!("{}", serde_json::to_string(&page)?);
    Ok(())
}

pub(crate) fn panel_probe(image: Option<PathBuf>, cache: PathBuf) -> Result<()> {
    let mut page = serde_json::from_slice(&std::fs::read(cache)?)?;
    crate::page::layout::panels::ensure(&mut page, image.as_deref())?;
    println!("{}", serde_json::to_string(&page)?);
    Ok(())
}

pub(crate) fn image_probe(images: Vec<PathBuf>) -> Result<()> {
    let results: Result<Vec<_>> = images
        .iter()
        .map(|path| crate::image::codec::image_probe(path))
        .collect();
    println!("{}", serde_json::to_string(&results?)?);
    Ok(())
}
