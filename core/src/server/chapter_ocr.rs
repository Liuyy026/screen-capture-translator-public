//! Snapshot chapter revisions before starting inference. Each unique cached
//! page commits independently and keeps the single-page undo contract.
use super::{Job, required};
use crate::runtime::{PageVersion, Runtime};
use crate::store::persistence::PageRevisionChanged;
use crate::super_resolution::Settings;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};
use tokio::sync::mpsc;

enum Target {
    Existing(PathBuf, String),
    Seed(PathBuf, String),
    Skip(PathBuf, &'static str),
    Duplicate(PathBuf),
}

fn plan_page(
    runtime: &Runtime,
    image: &Path,
    mode: &str,
    settings: &Settings,
    seen: &mut HashSet<PathBuf>,
    protected: &HashSet<PathBuf>,
) -> Result<Target> {
    let cache = runtime.cache_for(image, mode)?;
    if !seen.insert(cache.clone()) {
        return Ok(Target::Duplicate(cache));
    }
    if protected.contains(&cache) {
        return Ok(Target::Skip(cache, "unsaved_draft"));
    }
    match fs::read(&cache) {
        Ok(bytes) => Ok(Target::Existing(
            cache,
            format!("{:x}", Sha256::digest(bytes)),
        )),
        Err(error) if error.kind() == ErrorKind::NotFound => {
            match runtime.chapter_ocr_seed(image, &cache, mode, settings, None)? {
                Some((fingerprint, _)) => Ok(Target::Seed(cache, fingerprint)),
                None => Ok(Target::Skip(cache, "no_cache")),
            }
        }
        Err(error) => Err(error.into()),
    }
}

async fn refresh(
    runtime: &Runtime,
    image: &Path,
    mode: &str,
    settings: &Settings,
    plan: Result<Target>,
) -> Result<Value> {
    let (cache, updated) = match plan? {
        Target::Duplicate(cache) => {
            return Ok(json!({"cache":cache,"status":"duplicate","reason":"duplicate_content"}));
        }
        Target::Skip(cache, reason) => {
            return Ok(json!({"cache":cache,"status":"skipped","reason":reason}));
        }
        Target::Existing(cache, revision) => {
            let version = PageVersion {
                cache: &cache,
                revision: &revision,
            };
            let _activity = runtime.cache_policy.activity().await?;
            let reply = runtime
                .refresh_page_ocr(image, mode, version, settings)
                .await?;
            (cache, reply)
        }
        Target::Seed(cache, fingerprint) => {
            let _activity = runtime.cache_policy.activity().await?;
            let reply = runtime
                .refresh_seeded_ocr(image, &cache, mode, settings, &fingerprint)
                .await?;
            (cache, reply)
        }
    };
    let status = if updated["changed"] == true {
        "changed"
    } else {
        "unchanged"
    };
    let mut row = json!({"cache":cache,"status":status});
    if let Some(counts) = updated.get("reconciliation") {
        row["reconciliation"] = counts.clone();
    }
    if let Some(warning) = updated.get("enhancement_warning") {
        row["enhancement_warning"] = warning.clone();
    }
    Ok(row)
}

pub(super) async fn execute(
    runtime: &Runtime,
    job: &Job,
    output: &mpsc::Sender<Value>,
) -> Result<Value> {
    let request = &job.request;
    let images: Vec<PathBuf> =
        serde_json::from_value(request["images"].clone()).context("缺少本章页面列表。")?;
    ensure!(
        !images.is_empty() && images.len() <= 4096,
        "无效的整章页面数量。"
    );
    let directory = images[0].parent().context("缺少漫画文件夹。")?;
    ensure!(
        images
            .iter()
            .all(|p| p.is_absolute() && p.parent() == Some(directory)),
        "整章操作只接受当前文件夹的页面。"
    );
    let mode = required(request, "mode")?;
    ensure!(matches!(mode, "text" | "vision"), "未知翻译方式。");
    let settings: Settings = serde_json::from_value(
        request
            .get("super_resolution")
            .cloned()
            .unwrap_or(json!({})),
    )?;
    let protected: HashSet<PathBuf> = match request.get("protected_caches").filter(|v| !v.is_null())
    {
        Some(paths) => serde_json::from_value(paths.clone()).context("无效的草稿缓存列表。")?,
        None => HashSet::new(),
    };
    let mut cancel = job.cancel.clone();
    let mut seen = HashSet::new();
    let mut plan = Vec::with_capacity(images.len());
    {
        let _activity = runtime.cache_policy.activity().await?;
        for image in &images {
            if *cancel.borrow() {
                break;
            }
            plan.push(plan_page(
                runtime, image, mode, &settings, &mut seen, &protected,
            ));
            tokio::task::yield_now().await;
        }
    }
    let mut summary = json!({"changed":0,"unchanged":0,"skipped":0,"duplicate":0,"failed":0});
    let mut pages = Vec::with_capacity(plan.len());
    for (index, (image, target)) in images.iter().zip(plan).enumerate() {
        if *cancel.borrow() {
            break;
        }
        output.send(json!({"id":job.id,"event":"page_started","image":image,"index":index,"total":images.len()})).await?;
        let outcome = tokio::select! { biased;
            _ = cancel.changed() => break,
            result = refresh(runtime,image,mode,&settings,target) => result,
        };
        let mut row = match outcome {
            Ok(row) => row,
            Err(error) => {
                let mut row = json!({"status":"failed","error":error.to_string()});
                if error.is::<PageRevisionChanged>() {
                    row["code"] = json!("page_revision_changed");
                }
                row
            }
        };
        let status = row["status"].as_str().unwrap();
        summary[status] = json!(summary[status].as_u64().unwrap() + 1);
        let (ok, changed, skipped) = (
            status != "failed",
            status == "changed",
            matches!(status, "skipped" | "duplicate"),
        );
        row["ok"] = json!(ok);
        row["changed"] = json!(changed);
        row["skipped"] = json!(skipped);
        row["image"] = json!(image);
        output.send(json!({"id":job.id,"event":"page_finished","done":index+1,"total":images.len(),"page":row})).await?;
        pages.push(row);
    }
    summary["pages"] = Value::Array(pages);
    Ok(summary)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use tokio::{sync::watch, time::timeout};

    fn fixture(root: &Path) -> Result<Runtime> {
        let script = root.join("core/python/model_worker.py");
        fs::create_dir_all(script.parent().unwrap())?;
        fs::write(
            &script,
            r#"
import json, sys, pathlib
log=pathlib.Path(sys.argv[sys.argv.index('--weights')+1])/'calls'
for line in sys.stdin:
    r=json.loads(line)
    result={'protocol':1}
    if r['op']=='ocr':
        with log.open('a') as f: print(1,file=f)
        result={'img_width':32,'img_height':32,'blocks':[{'box':[5,5,16,22],'lines':['新規'],'vertical':True}]}
    print(json.dumps({'id':r['id'],'result':result,'ok':True}),flush=True)
    if r['op']=='shutdown': break
"#,
        )?;
        let seed = root.join("seed");
        fs::create_dir_all(&seed)?;
        Runtime::new(
            &root.join("pages"),
            &root.join("display"),
            Some(&seed),
            Path::new("python3"),
            &script,
            root,
            None,
        )
    }

    fn images(root: &Path, count: usize) -> Result<Vec<PathBuf>> {
        (0..count)
            .map(|i| {
                let path = root.join(format!("{i}.pgm"));
                fs::write(
                    &path,
                    [b"P5\n32 32\n255\n".as_slice(), &[i as u8; 1024]].concat(),
                )?;
                Ok(path)
            })
            .collect()
    }

    fn old() -> Vec<u8> {
        serde_json::to_vec_pretty(&json!({"version":2,"width":32,"height":32,"blocks":[
            {"id":"9","source":"手改","translation":"旧译","box":[2,3,18,28],"edited":true}]}))
        .unwrap()
    }

    #[tokio::test]
    async fn verified_legacy_enhancement_is_backed_up_and_cannot_reseed_the_refreshed_page()
    -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path().canonicalize()?;
        let runtime = fixture(&root)?;
        let image = images(&root, 1)?.remove(0);
        let cache = runtime.cache_for(&image, "text")?;
        let sha = cache.file_stem().unwrap().to_str().unwrap();
        let identity = json!({"schema":1,"source_sha256":sha,"width":1440,"height":1440,
            "settings":Settings {engine:"realcugan".into(),..Settings::default()}});
        let key = format!("{:x}", Sha256::digest(serde_json::to_vec(&identity)?));
        let output_sha = format!("{:x}", Sha256::digest(b"legacy pixels"));
        crate::store::persistence::atomic_json(
            &runtime.sr.root.join(&key).join("identity.json"),
            &json!({
            "identity":identity,"output_sha256":output_sha}),
        )?;
        let legacy = runtime
            .cache_root
            .join("enhanced-v1")
            .join(key)
            .join(format!("{output_sha}.json"));
        let mut page: Value = serde_json::from_slice(&old())?;
        page["width"] = json!(1440);
        page["height"] = json!(1440);
        crate::store::persistence::atomic_json(&legacy, &page)?;
        let settings = Settings::default();
        let plan = plan_page(
            &runtime,
            &image,
            "text",
            &settings,
            &mut HashSet::new(),
            &HashSet::new(),
        );
        assert!(matches!(&plan, Ok(Target::Seed(..))));
        assert!(!cache.exists());
        assert_eq!(
            refresh(&runtime, &image, "text", &settings, plan).await?["status"],
            "changed"
        );
        let loaded = runtime.load_page(&image, &image, "text").await?;
        assert_eq!(loaded["page"]["width"], 32);
        assert_eq!(loaded["page"]["blocks"][0]["source"], "新規");
        let version = PageVersion {
            cache: &cache,
            revision: loaded["revision"].as_str().unwrap(),
        };
        let restored = runtime.restore_page_cache(&image, "text", version).await?;
        assert_eq!(restored["page"]["width"], 1440);
        assert_eq!(restored["page"]["blocks"][0]["translation"], "旧译");
        assert_eq!(restored["page"]["layout_provenance"]["source_sha256"], sha);
        assert_eq!(serde_json::from_slice::<Value>(&fs::read(legacy)?)?, page);
        runtime.close().await
    }

    #[tokio::test]
    async fn chapter_deduplicates_skips_drafts_and_binds_all_versions_before_inference()
    -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path().canonicalize()?;
        let runtime = fixture(&root)?;
        let images = images(&root, 8)?;
        fs::copy(&images[0], &images[1])?;
        let caches: Vec<_> = images
            .iter()
            .map(|p| runtime.cache_for(p, "vision"))
            .collect::<Result<_>>()?;
        for i in [0, 2, 4] {
            crate::store::persistence::atomic_bytes(&caches[i], &old())?;
        }
        // 3 has no cache; 5 only has a stable vision seed; 6 derives its old
        // visual page from the text mode; 7 has an unreadable current record.
        let stable = root
            .join("seed/vision-v1")
            .join(caches[5].file_name().unwrap());
        crate::store::persistence::atomic_bytes(&stable, &old())?;
        let text = runtime.cache_for(&images[6], "text")?;
        crate::store::persistence::atomic_bytes(&text, &old())?;
        crate::store::persistence::atomic_bytes(&caches[7], b"broken")?;
        let (_cancel, receiver) = watch::channel(false);
        let job = Job {
            id: "chapter".into(),
            request: json!({"images":images,"mode":"vision","protected_caches":[caches[2]]}),
            cancel: receiver,
        };
        let (tx, mut rx) = mpsc::channel(32);
        let concurrent_edit = [old().as_slice(), b" \n"].concat();
        let (reply, checked) = tokio::join!(execute(&runtime, &job, &tx), async {
            let first = timeout(Duration::from_secs(5), rx.recv())
                .await?
                .context("missing first event")?;
            assert_eq!(first["event"], "page_started");
            crate::store::persistence::atomic_bytes(&caches[4], &concurrent_edit)?;
            Ok::<_, anyhow::Error>(())
        });
        checked?;
        let reply = reply?;
        assert_eq!(
            (
                reply["changed"].as_u64(),
                reply["duplicate"].as_u64(),
                reply["skipped"].as_u64(),
                reply["failed"].as_u64()
            ),
            (Some(3), Some(1), Some(2), Some(2))
        );
        let rows = reply["pages"].as_array().unwrap();
        assert_eq!(rows[1]["reason"], "duplicate_content");
        assert_eq!(rows[2]["reason"], "unsaved_draft");
        assert_eq!(rows[3]["reason"], "no_cache");
        assert_eq!(rows[4]["code"], "page_revision_changed");
        for i in [0, 5, 6] {
            let page: Value = serde_json::from_slice(&fs::read(&caches[i])?)?;
            assert_eq!(page["blocks"][0]["source"], "新規");
            assert_eq!(
                runtime.load_page(&images[i], &images[i], "vision").await?["can_restore"],
                true
            );
        }
        assert_eq!(fs::read(&caches[2])?, old());
        assert!(!caches[3].exists());
        assert_eq!(fs::read(&caches[4])?, concurrent_edit);
        assert_eq!(fs::read(&caches[7])?, b"broken");
        assert_eq!(fs::read(&stable)?, old());
        assert_eq!(fs::read(&text)?, old());
        assert_eq!(fs::read_to_string(root.join("calls"))?.lines().count(), 3);
        runtime.close().await
    }

    #[tokio::test]
    async fn seed_changes_require_a_new_snapshot_and_cancel_keeps_completed_pages() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path().canonicalize()?;
        let runtime = fixture(&root)?;
        let images = images(&root, 4)?;
        let caches: Vec<_> = images
            .iter()
            .map(|p| runtime.cache_for(p, "text"))
            .collect::<Result<_>>()?;
        let settings = Settings::default();
        let seed = root.join("seed").join(caches[3].file_name().unwrap());
        crate::store::persistence::atomic_bytes(&seed, &old())?;
        let plan = plan_page(
            &runtime,
            &images[3],
            "text",
            &settings,
            &mut HashSet::new(),
            &HashSet::new(),
        );
        fs::write(&seed, [old().as_slice(), b"\n"].concat())?;
        assert!(
            refresh(&runtime, &images[3], "text", &settings, plan)
                .await
                .unwrap_err()
                .is::<PageRevisionChanged>()
        );
        assert!(!caches[3].exists());
        assert!(!root.join("calls").exists());
        for cache in &caches[..3] {
            crate::store::persistence::atomic_bytes(cache, &old())?;
        }
        let (cancel, receiver) = watch::channel(false);
        let job = Job {
            id: "chapter".into(),
            request: json!({"images":&images[..3],"mode":"text"}),
            cancel: receiver,
        };
        let (tx, mut rx) = mpsc::channel(1);
        let (reply, saw_first) = tokio::join!(execute(&runtime, &job, &tx), async {
            while let Some(msg) = rx.recv().await {
                if msg["event"] == "page_finished" {
                    assert_eq!(msg["page"]["status"], "changed");
                    cancel.send(true)?;
                    return Ok::<_, anyhow::Error>(());
                }
            }
            anyhow::bail!("missing committed page event")
        });
        saw_first?;
        assert_eq!(reply?["changed"], 1);
        assert_ne!(fs::read(&caches[0])?, old());
        assert_eq!(fs::read(&caches[1])?, old());
        assert_eq!(fs::read(&caches[2])?, old());
        runtime.close().await
    }
}
