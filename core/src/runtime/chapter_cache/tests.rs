use super::*;
use crate::runtime::tests::isolated_runtime;
use opencv::core::{CV_8UC1, Mat, Scalar};
use std::os::unix::fs::symlink;

fn image(root: &Path, name: &str, pixel: u8) -> Result<PathBuf> {
    let path = root.join(name);
    fs::write(&path, [b"P5\n4 4\n255\n".as_slice(), &[pixel; 16]].concat())?;
    Ok(path)
}
fn page(label: &str) -> Vec<u8> {
    serde_json::to_vec_pretty(&json!({"version":2,"width":4,"height":4,"blocks":[],"note":label}))
        .unwrap()
}
fn weights(root: &Path) -> Result<()> {
    for model in ["comictextdetector.pt", "anime-manga-big-lama.pt"] {
        fs::write(root.join(model), b"model identity")?;
    }
    Ok(())
}
fn display_page(runtime: &Runtime, original: &[u8], page: &[u8]) -> Result<PathBuf> {
    let key = runtime.display.key(original, page)?;
    runtime
        .display
        .save(&key, &json!({"version":3,"regions":[],"preserved":{}}))?;
    Ok(runtime
        .display
        .root
        .join("pages")
        .join(format!("{key}.json")))
}

#[tokio::test]
async fn mode_scope_history_display_aliases_and_other_directories() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let runtime = isolated_runtime(root)?;
    weights(root)?;
    let source = image(root, "1.pgm", 1)?;
    let alias = image(root, "2.pgm", 1)?;
    let other = image(root, "other.pgm", 2)?;
    let pixels = fs::read(&source)?;
    let text = runtime.cache_for(&source, "text")?;
    let vision = runtime.cache_for(&source, "vision")?;
    let unrelated = runtime.cache_for(&other, "text")?;
    let active = page("manual");
    let backup = page("backup");
    let visual = page("vision");
    for (path, bytes) in [(&text, &active), (&vision, &visual), (&unrelated, &active)] {
        persistence::atomic_bytes(path, bytes)?;
    }
    let history = text.with_extension("ocr-history");
    let revision = format!("{:x}", Sha256::digest(&backup));
    persistence::atomic_bytes(&history.join(format!("{revision}.json")), &backup)?;
    persistence::atomic_json(
        &history.join("previous.json"),
        &json!({"revision":revision}),
    )?;
    let proof = text.with_extension("proofreading");
    fs::write(&proof, b"acknowledged")?;
    let sr = runtime.sr.root.join("effective.png");
    fs::write(&sr, b"sr")?;
    let glossary = root.join("glossary.json");
    fs::write(&glossary, b"glossary")?;
    let text_display = display_page(&runtime, &pixels, &active)?;
    let old_display = display_page(&runtime, &pixels, &backup)?;
    let visual_display = display_page(&runtime, &pixels, &visual)?;
    let unrelated_display = display_page(&runtime, &fs::read(&other)?, &active)?;
    let mask = Mat::new_rows_cols_with_default(4, 4, CV_8UC1, Scalar::all(0.0))?;
    runtime.display.save_mask(&pixels, &mask)?;
    runtime.display.save_mask(&fs::read(&other)?, &mask)?;
    let pages = json!([source, alias]);
    let summary = runtime
        .chapter_cache(&json!({"op":"inspect_chapter_cache","pages":pages}))
        .await?;
    assert_eq!(summary["errors"], json!([]));
    assert_eq!(summary["cached_pages"], json!({"text":2,"vision":2}));
    for row in summary["pages"].as_array().unwrap() {
        assert_eq!(row["text"]["cached"], true);
        assert_eq!(row["vision"]["cached"], true);
        assert_eq!(row["text"]["history"], true);
        assert_eq!(row["mask"], true);
    }
    let hashes = summary["pages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["source_hash"].clone())
        .collect::<Vec<_>>();
    let clear=runtime.chapter_cache(&json!({"op":"clear_chapter_cache","pages":pages,"expected_hashes":hashes,"modes":["text"],"clear_display":true})).await?;
    assert_eq!(clear["errors"], json!([]));
    assert_eq!(clear["removed_pages"], 2);
    assert_eq!(clear["removed_entries"], 6);
    assert_eq!(clear["affected_cache_paths"], json!([text]));
    assert!(!text.exists() && !history.exists() && !text_display.exists() && !old_display.exists());
    for p in [
        &vision,
        &visual_display,
        &unrelated,
        &unrelated_display,
        &sr,
        &glossary,
        &proof,
    ] {
        assert!(p.is_file(), "{p:?}");
    }
    assert_eq!(fs::read(&source)?, pixels);
    assert!(runtime.display.mask(&pixels, 4, 4).is_none());
    assert!(runtime.display.mask(&fs::read(&other)?, 4, 4).is_some());
    let again=runtime.chapter_cache(&json!({"op":"clear_chapter_cache","pages":pages,"modes":["text","vision"],"clear_display":true})).await?;
    assert_eq!(again["removed_entries"], 2);
    assert!(!vision.exists() && !visual_display.exists());
    assert_eq!(again["summary"]["pages"][0]["text"]["cached"], false);
    assert_eq!(again["summary"]["pages"][0]["vision"]["cached"], false);
    Ok(())
}

#[tokio::test]
async fn retained_displays_and_older_revisions_are_found_after_page_removal() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let runtime = isolated_runtime(root)?;
    weights(root)?;
    let source = image(root, "page", 9)?;
    let pixels = fs::read(&source)?;
    let cache = runtime.cache_for(&source, "text")?;
    let before = page("first");
    let after = page("edit");
    let previous = display_page(&runtime, &pixels, &before)?;
    runtime
        .display
        .remember_page(previous.file_stem().unwrap().to_str().unwrap(), &cache);
    let current = display_page(&runtime, &pixels, &after)?;
    persistence::atomic_bytes(&cache, &after)?;
    let clear = |display| json!({"op":"clear_chapter_cache","pages":[source],"modes":["text"],"clear_display":display});
    let first = runtime.chapter_cache(&clear(false)).await?;
    assert_eq!(first["errors"], json!([]));
    assert_eq!(first["removed_entries"], 1);
    assert!(previous.is_file() && current.is_file());
    assert_eq!(first["summary"]["pages"][0]["text"]["display"], true);
    let second = runtime.chapter_cache(&clear(true)).await?;
    assert_eq!(second["removed_entries"], 2);
    assert!(!previous.exists() && !current.exists());
    Ok(())
}

#[tokio::test]
async fn explicit_clear_suppresses_stable_and_derived_imports_across_reopen() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let mut runtime = isolated_runtime(root)?;
    let stable = root.join("stable");
    fs::create_dir(&stable)?;
    runtime.seed_root = Some(stable.clone());
    let source = image(root, "page", 5)?;
    let text = runtime.cache_for(&source, "text")?;
    let seed = stable.join(text.file_name().unwrap());
    let original = page("seed");
    fs::write(&seed, &original)?;
    persistence::atomic_bytes(&text, &original)?;
    let inspect = json!({"op":"inspect_chapter_cache","pages":[source]});
    let row = runtime.chapter_cache(&inspect).await?["pages"][0].clone();
    assert_eq!(row["text"]["cached"], true);
    assert_eq!(row["vision"]["cached"], false);
    assert!(
        !runtime.cache_root.join("vision-v1").exists(),
        "inspection created cache paths"
    );
    let clear = json!({"op":"clear_chapter_cache","pages":[source],"modes":["vision"],"clear_display":false});
    let result = runtime.chapter_cache(&clear).await?;
    assert_eq!(result["errors"], json!([]));
    assert_eq!(result["removed_pages"], 1);
    assert_eq!(result["removed_entries"], 0);
    assert!(runtime.load_page(&source, &source, "vision").await?["page"].is_null());
    let clear =
        json!({"op":"clear_chapter_cache","pages":[source],"modes":["text"],"clear_display":true});
    runtime.chapter_cache(&clear).await?;
    let mut reopened = isolated_runtime(root)?;
    reopened.seed_root = Some(stable);
    assert!(reopened.load_page(&source, &source, "text").await?["page"].is_null());
    assert_eq!(
        reopened.export_preflight(&source, "text", &Default::default())?["status"],
        "missing"
    );
    assert_eq!(fs::read(&seed)?, original);
    Ok(())
}

#[tokio::test]
async fn missing_or_changed_inputs_and_unsafe_history_do_not_escape_the_target() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let runtime = isolated_runtime(root)?;
    let changed = image(root, "changed", 1)?;
    let valid = image(root, "valid", 2)?;
    let unsafe_page = image(root, "link", 3)?;
    let missing = root.join("missing");
    let cache = runtime.cache_for(&valid, "text")?;
    persistence::atomic_bytes(&cache, &page("valid"))?;
    let unsafe_cache = runtime.cache_for(&unsafe_page, "text")?;
    persistence::atomic_bytes(&unsafe_cache, &page("unsafe"))?;
    symlink(root, unsafe_cache.with_extension("ocr-history"))?;
    let hash = |p: &Path| -> Result<String> { Ok(format!("{:x}", Sha256::digest(fs::read(p)?))) };
    let old = hash(&changed)?;
    image(root, "changed", 4)?;
    let changed_cache = runtime.cache_for(&changed, "text")?;
    persistence::atomic_bytes(&changed_cache, &page("new"))?;
    let result=runtime.chapter_cache(&json!({"op":"clear_chapter_cache","pages":[changed,missing,unsafe_page,valid],
        "expected_hashes":[old,null,hash(&unsafe_page)?,hash(&valid)?],"modes":["text"],"clear_display":true})).await?;
    assert_eq!(result["removed_pages"], 1);
    assert_eq!(result["errors"].as_array().unwrap().len(), 3);
    assert!(!cache.exists());
    assert!(unsafe_cache.is_file() && changed_cache.is_file() && unsafe_page.is_file());
    assert!(
        runtime
            .chapter_cache(&json!({"op":"clear_chapter_cache","pages":[valid],"modes":["../../"]}))
            .await
            .is_err()
    );
    Ok(())
}

#[tokio::test]
async fn shared_render_is_retained_and_missing_weights_leave_unidentified_displays() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let runtime = isolated_runtime(root)?;
    weights(root)?;
    let source = image(root, "page", 42)?;
    let bytes = page("same");
    let text = runtime.cache_for(&source, "text")?;
    let vision = runtime.cache_for(&source, "vision")?;
    persistence::atomic_bytes(&text, &bytes)?;
    persistence::atomic_bytes(&vision, &bytes)?;
    let shared = display_page(&runtime, &fs::read(&source)?, &bytes)?;
    let clear = |mode: &str| json!({"op":"clear_chapter_cache","pages":[source],"modes":[mode],"clear_display":true});
    let first = runtime.chapter_cache(&clear("text")).await?;
    assert_eq!(first["errors"], json!([]));
    assert!(shared.is_file());
    assert_eq!(first["summary"]["pages"][0]["text"]["display"], false);
    // A digest-looking legacy file cannot be attributed once its model identity is lost.
    let unknown = display_page(&runtime, b"other image", &bytes)?;
    fs::remove_file(root.join("comictextdetector.pt"))?;
    let result = runtime.chapter_cache(&clear("vision")).await?;
    assert_eq!(result["errors"], json!([]));
    assert_eq!(result["removed_entries"], 2);
    assert!(unknown.is_file() && !shared.exists());
    Ok(())
}

#[tokio::test]
async fn empty_history_and_missing_pages_are_idempotent_and_respect_in_flight_work() -> Result<()> {
    let temp = tempfile::tempdir()?;
    let root = temp.path();
    let runtime = isolated_runtime(root)?;
    let source = image(root, "empty", 0)?;
    let cache = runtime.cache_for(&source, "text")?;
    let history = cache.with_extension("ocr-history");
    fs::create_dir(&history)?;
    let inspect = runtime
        .chapter_cache(&json!({"op":"inspect_chapter_cache","pages":[source]}))
        .await?;
    assert_eq!(inspect["pages"][0]["text"]["history"], true);
    let request =
        json!({"op":"clear_chapter_cache","pages":[source],"modes":["text"],"clear_display":true});
    let other = isolated_runtime(root)?;
    let activity = other.cache_policy.activity().await?;
    let pending = runtime.chapter_cache(&request);
    tokio::pin!(pending);
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(50), &mut pending)
            .await
            .is_err()
    );
    assert!(history.is_dir());
    drop(activity);
    let cleared = pending.await?;
    assert_eq!(cleared["removed_pages"], 1);
    assert!(!history.exists());
    let again = runtime.chapter_cache(&request).await?;
    assert_eq!(again["removed_pages"], 0);
    assert_eq!(again["removed_entries"], 0);
    Ok(())
}

#[tokio::test]
async fn owned_displays_and_ordinary_page_seeds_skip_original_bytes() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let runtime = isolated_runtime(root)?;
    weights(root)?;
    let source = image(root, "page", 7)?;
    let pixels = fs::read(&source)?;
    let digest = persistence::read_only_digest(&source)?;
    for mode in MODES {
        let cache = runtime.cache_for(&source, mode)?;
        let revision = page(mode);
        persistence::atomic_bytes(&cache, &revision)?;
        let display = display_page(&runtime, &pixels, &revision)?;
        runtime
            .display
            .remember_page(display.file_stem().unwrap().to_str().unwrap(), &cache);
    }
    let request = json!({"op":"inspect_chapter_cache","pages":[source]});
    for both_active in [true, false] {
        if !both_active {
            fs::remove_file(runtime.cache_for(&source, "vision")?)?;
        }
        let index = display::Index::read(&runtime.display, display::Search::Presence)?;
        let mut original = PageImage::new(Original::Path(&source), &digest);
        let files = runtime.inspect_files(&mut original, &index)?;
        assert!(original.loaded.is_none());
        assert!(
            files
                .modes
                .iter()
                .all(|mode| !mode.display.pages.is_empty())
        );
        assert_eq!(files.modes[1].seeded, !both_active);
        let first = runtime.chapter_cache(&request).await?;
        let again = runtime.chapter_cache(&request).await?;
        assert_eq!(first["errors"], json!([]));
        assert_eq!(first, again);
        assert_eq!(
            first["pages"][0],
            files.payload(source.to_str().unwrap(), &digest)
        );
    }
    Ok(())
}

#[tokio::test]
async fn legacy_display_reads_original_once_and_rejects_changed_bytes() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let runtime = isolated_runtime(root)?;
    weights(root)?;
    let source = image(root, "page", 42)?;
    let digest = persistence::read_only_digest(&source)?;
    let pixels = fs::read(&source)?;
    let revision = page("shared");
    for mode in MODES {
        persistence::atomic_bytes(&runtime.cache_for(&source, mode)?, &revision)?;
    }
    let render = display_page(&runtime, &pixels, &revision)?;
    let index = display::Index::read(&runtime.display, display::Search::Presence)?;
    let mut original = PageImage::new(Original::Path(&source), &digest);
    let files = runtime.inspect_files(&mut original, &index)?;
    assert_eq!(original.loaded.as_deref(), Some(pixels.as_slice()));
    assert!(
        files
            .modes
            .iter()
            .all(|mode| mode.display.pages.contains(&render))
    );
    image(root, "page", 43)?;
    let mut changed = PageImage::new(Original::Path(&source), &digest);
    let result = runtime.inspect_files(&mut changed, &index);
    assert!(result.err().unwrap().to_string().contains("原图已变更"));
    Ok(())
}

#[tokio::test]
async fn clear_keeps_shared_render_even_if_both_modes_already_have_owned_displays() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let runtime = isolated_runtime(root)?;
    weights(root)?;
    let source = image(root, "page", 9)?;
    let pixels = fs::read(&source)?;
    let text = runtime.cache_for(&source, "text")?;
    let vision = runtime.cache_for(&source, "vision")?;
    let shared = page("shared");
    persistence::atomic_bytes(&text, &shared)?;
    persistence::atomic_bytes(&vision, &shared)?;
    let rendered = display_page(&runtime, &pixels, &shared)?;
    let earlier = display_page(&runtime, &pixels, &page("old vision"))?;
    for (display, cache) in [(&rendered, &text), (&earlier, &vision)] {
        runtime
            .display
            .remember_page(display.file_stem().unwrap().to_str().unwrap(), cache);
    }
    let clear =
        json!({"op":"clear_chapter_cache","pages":[source],"modes":["text"],"clear_display":true});
    let result = runtime.chapter_cache(&clear).await?;
    assert_eq!(result["errors"], json!([]));
    assert_eq!(result["removed_entries"], 1);
    assert!(rendered.is_file() && earlier.is_file() && vision.is_file());
    assert!(!text.exists());
    assert_eq!(result["summary"]["pages"][0]["text"]["display"], false);
    assert_eq!(result["summary"]["pages"][0]["vision"]["display"], true);
    Ok(())
}
