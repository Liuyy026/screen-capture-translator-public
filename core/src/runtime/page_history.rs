//! Explicit refresh and undo for one canonical page in one translation mode.
use super::{
    PageVersion, Runtime, export_source, migrate_preserved_ids, proofreading,
    read_page_image,
};
use crate::store::cache_policy::{hex_key, plain_dir};
use crate::store::persistence::{self, PageRevisionChanged};
use crate::super_resolution::Settings;
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};

#[derive(Serialize, Deserialize)]
struct Previous {
    revision: String,
    #[serde(default)]
    pending: bool,
    prior: Option<String>,
}

fn previous_revision(cache: &Path, current: &str) -> Result<Option<String>> {
    let dir = cache.with_extension("ocr-history");
    if !dir.try_exists()? {
        return Ok(None);
    }
    ensure!(plain_dir(&dir), "页面历史目录无效。");
    let index = dir.join("previous.json");
    let meta = match fs::symlink_metadata(&index) {
        Ok(meta) => meta,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    ensure!(meta.is_file() && meta.len() < 1024, "页面历史索引无效。");
    let state: Previous = serde_json::from_slice(&fs::read(index)?)?;
    ensure!(
        hex_key(&state.revision) && state.prior.as_deref().is_none_or(hex_key),
        "页面历史索引无效。"
    );
    // A process can stop between publishing the intent and replacing the page.
    // Readers of the still-active old revision must keep its earlier undo target.
    let selected = if state.pending && state.revision == current {
        state.prior
    } else {
        Some(state.revision)
    };
    Ok(selected.filter(|revision| revision != current))
}

fn backup_path(cache: &Path, revision: &str) -> PathBuf {
    cache
        .with_extension("ocr-history")
        .join(format!("{revision}.json"))
}

pub(super) fn can_restore(cache: &Path, current: &str) -> bool {
    previous_revision(cache, current)
        .ok()
        .flatten()
        .is_some_and(|revision| {
            fs::symlink_metadata(backup_path(cache, &revision)).is_ok_and(|meta| meta.is_file())
        })
}

fn read_backup(cache: &Path, revision: &str) -> Result<Vec<u8>> {
    let path = backup_path(cache, revision);
    ensure!(
        fs::symlink_metadata(&path)?.is_file(),
        "页面备份不是普通文件。"
    );
    let bytes = fs::read(path)?;
    ensure!(
        format!("{:x}", Sha256::digest(&bytes)) == revision,
        "页面备份校验失败，当前缓存已保留。"
    );
    Ok(bytes)
}

fn write_index(dir: &Path, state: &Previous) -> Result<()> {
    persistence::atomic_bytes(&dir.join("previous.json"), &serde_json::to_vec(state)?)
}

/// The caller holds the canonical page's writer lock. All fallible work on the
/// replacement and its response happens before the atomic publication.
fn replace(
    source: &Path,
    cache: &Path,
    version: PageVersion<'_>,
    incoming: &[u8],
) -> Result<Value> {
    let old = version.verified_bytes(cache)?;
    publish(source, cache, &old, incoming, false, || {
        version.verified_bytes(cache).map(|_| ())
    })
}

fn publish(
    source: &Path,
    cache: &Path,
    old: &[u8],
    incoming: &[u8],
    create: bool,
    verify: impl FnOnce() -> Result<()>,
) -> Result<Value> {
    let mut page = persistence::parse_page(incoming)?;
    export_source::audit_for_read(&mut page)?;
    let old_revision = format!("{:x}", Sha256::digest(old));
    let prior = previous_revision(cache, &old_revision)?;
    let changed = old != incoming;
    let revision = format!("{:x}", Sha256::digest(incoming));
    let write = || {
        if create {
            persistence::create_page_bytes(cache, incoming)
        } else {
            persistence::atomic_bytes(cache, incoming)
        }
    };
    let backup = if changed {
        let dir = cache.with_extension("ocr-history");
        match fs::create_dir(&dir) {
            Ok(()) => (),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                ensure!(plain_dir(&dir), "页面历史目录无效。")
            }
            Err(e) => return Err(e.into()),
        }
        let path = backup_path(cache, &old_revision);
        persistence::archive_bytes(&path, old)?;
        let mut state = Previous {
            revision: old_revision,
            pending: true,
            prior,
        };
        read_page_image(source, cache)?;
        verify()?;
        write_index(&dir, &state)?;
        if let Err(error) = write() {
            // The pending index already resolves to the prior undo target.
            // Settle it when possible so future ordinary edits keep that target.
            if let Some(revision) = state.prior {
                let _ = write_index(
                    &dir,
                    &Previous {
                        revision,
                        pending: false,
                        prior: None,
                    },
                );
            } else {
                let _ = fs::remove_file(dir.join("previous.json"));
            }
            return Err(error);
        }
        // The pending record already identifies the correct old bytes after a
        // successful rename, even when the final metadata write cannot finish.
        state.pending = false;
        state.prior = None;
        if let Err(error) = write_index(&dir, &state) {
            eprintln!("页面已更新，历史索引将在下次操作时继续使用：{error}");
        }
        Some(path)
    } else {
        read_page_image(source, cache)?;
        verify()?;
        if create {
            write()?;
        }
        prior.map(|revision| backup_path(cache, &revision))
    };
    Ok(
        json!({"cache":cache,"revision":revision,"page":page,"changed":changed,
        "can_restore":can_restore(cache,&revision),"backup":backup}),
    )
}

// Compare the recognizer's output and its original-pixel evidence before
// reconciliation adds manual crops or rebinds the saved layout.
fn same_ocr_evidence(previous: &Value, fresh: &Value) -> bool {
    let old = crate::compat::array(&previous["blocks"]);
    let new = crate::compat::array(&fresh["blocks"]);
    previous["manual_ocr_partial_page"] != true
        && previous["layout_provenance"].is_null()
        && previous["ocr"].is_string()
        && previous["ocr_review_cache"].is_object()
        && [
            "version",
            "ocr",
            "width",
            "height",
            "ocr_review_signature",
            "ocr_review_cache",
        ]
        .iter()
        .all(|&f| previous[f] == fresh[f])
        && old.len() == new.len()
        && old.iter().zip(new).all(|(a, b)| {
            [
                "id",
                "source",
                "box",
                "vertical",
                "ocr_review",
                "duplicate_of",
                "text_kind",
            ]
            .iter()
            .all(|&f| a[f] == b[f])
                && (a["source_boxes"] == b["source_boxes"]
                    || (b["source_boxes"].is_null() && a["manual_ocr_boxes"].is_array()))
        })
}

/// Reconcile in memory, preserving the original serialization for a genuine
/// no-op. The approved findings travel inside the same page as their new boxes.
fn reconciliation(
    original: &[u8],
    cache: &Path,
    mode: &str,
    old: &[u8],
    viewed: Value,
    mut detected: Value,
) -> Result<(Vec<u8>, Value)> {
    let mut previous = viewed.clone();
    let legacy = crate::page::mask::preserved_bubbles::legacy_ids(&previous);
    if !legacy.is_empty() {
        migrate_preserved_ids(&mut previous, original, legacy)?;
    }
    let same_evidence = previous == viewed && same_ocr_evidence(&previous, &detected);
    let matches = crate::page::layout::ocr_reconciliation::reconcile(&previous, &mut detected)?;
    // Once translated, the saved layout can differ from a fresh OCR-only
    // layout. Keep it when each uniquely matched detection recurs exactly.
    let identical = same_evidence
        && matches.len() == crate::compat::array(&detected["blocks"]).len()
        && matches.iter().all(|(old_id, new_id)| old_id == new_id)
        && can_restore(cache, &format!("{:x}", Sha256::digest(old)));
    let needs_review = if identical {
        detected = previous;
        let mut evidence = detected.clone();
        proofreading::pending_changes(original, cache, mode, &mut evidence)?
    } else {
        super::review_ocr_bytes(&mut detected, original, cache)?;
        proofreading::carry_confirmations(
            original,
            cache,
            mode,
            &previous,
            &mut detected,
            &matches,
        )?
    };
    let matched_ids: std::collections::HashSet<_> =
        matches.iter().map(|(_, id)| id.as_str()).collect();
    let retained = crate::compat::array(&detected["blocks"])
        .iter()
        .filter(|b| {
            let nonempty = |v: &Value| v.as_str().is_some_and(|s| !s.trim().is_empty());
            (nonempty(&b["translation"])
                || (b["dialogue_translation_complete"] == true
                    && nonempty(&b["dialogue_translation"])
                    && !crate::compat::keeps_original(b)
                    && !crate::page::mask::ocr_review::suppressed(b)
                    && b["overlay"] != "skip"
                    && b["text_kind"] != "noise"))
                && b["id"].as_str().is_some_and(|id| matched_ids.contains(id))
        })
        .count();
    let incoming = if detected == viewed {
        old.to_vec()
    } else {
        serde_json::to_vec_pretty(&detected)?
    };
    Ok((
        incoming,
        json!({"retained":retained,"needs_review":needs_review}),
    ))
}

impl Runtime {
    async fn recognize_replacement(
        &self,
        input: &Path,
        cache: &Path,
        settings: &Settings,
    ) -> Result<(Value, PathBuf, Option<String>)> {
        let (effective, warning) = match self.prepare_image(input, settings).await {
            Ok(path) => (path, None),
            Err(error) => (input.to_owned(), Some(error.to_string())),
        };
        let page = self.new_ocr_page(input, &effective, cache).await?;
        Ok((page, effective, warning))
    }

    pub async fn refresh_page_ocr(
        &self,
        source: &Path,
        mode: &str,
        version: PageVersion<'_>,
        settings: &Settings,
    ) -> Result<Value> {
        let cache = self.cache_for(source, mode)?;
        ensure!(cache == version.cache, PageRevisionChanged);
        let _writer = self.cache_policy.lock_page(&cache).await?;
        let old = version.verified_bytes(&cache)?;
        let viewed = persistence::parse_page(&old)?;
        let snapshot = super::snapshot_image(source, &cache)?;
        let input = snapshot.path();
        let (detected, _, warning) = self.recognize_replacement(input, &cache, settings).await?;
        let (incoming, summary) =
            reconciliation(&fs::read(input)?, &cache, mode, &old, viewed, detected)?;
        let mut reply = replace(source, &cache, version, &incoming)?;
        reply["reconciliation"] = summary;
        if let Some(warning) = warning {
            reply["enhancement_warning"] = json!(warning);
        }
        Ok(reply)
    }

    pub async fn refresh_seeded_ocr(
        &self,
        source: &Path,
        cache: &Path,
        mode: &str,
        settings: &Settings,
        expected_seed: &str,
    ) -> Result<Value> {
        ensure!(self.cache_for(source, mode)? == cache, PageRevisionChanged);
        let _writer = self.cache_policy.lock_page(cache).await?;
        let _text_writer = if mode == "vision" {
            // Vision may derive its seed from the text cache. Hold both locks
            // in the same order as chapter confirmations while verifying it.
            let text_cache = self
                .cache_root
                .join(cache.file_name().context("缺少缓存文件名")?);
            Some(self.cache_policy.lock_page(&text_cache).await?)
        } else {
            None
        };
        let snapshot = super::snapshot_image(source, cache)?;
        let input = snapshot.path();
        let lookup = |effective: Option<&Path>| -> Result<Vec<u8>> {
            let (fingerprint, bytes) = self
                .chapter_ocr_seed(input, cache, mode, settings, effective)?
                .ok_or(PageRevisionChanged)?;
            ensure!(fingerprint == expected_seed, PageRevisionChanged);
            Ok(bytes)
        };
        lookup(None)?;
        let (detected, effective, warning) =
            self.recognize_replacement(input, cache, settings).await?;
        let old = lookup(Some(&effective))?;
        let (incoming, summary) = reconciliation(
            &fs::read(input)?,
            cache,
            mode,
            &old,
            persistence::parse_page(&old)?,
            detected,
        )?;
        let mut reply = publish(source, cache, &old, &incoming, true, || {
            ensure!(lookup(Some(&effective))? == old, PageRevisionChanged);
            Ok(())
        })?;
        reply["reconciliation"] = summary;
        if let Some(warning) = warning {
            reply["enhancement_warning"] = json!(warning);
        }
        Ok(reply)
    }

    pub async fn restore_page_cache(
        &self,
        source: &Path,
        mode: &str,
        version: PageVersion<'_>,
    ) -> Result<Value> {
        let cache = self.cache_for(source, mode)?;
        ensure!(cache == version.cache, PageRevisionChanged);
        let _writer = self.cache_policy.lock_page(&cache).await?;
        version.verified_bytes(&cache)?;
        let revision = previous_revision(&cache, version.revision)?
            .context("本页当前模式没有可恢复的历史缓存。")?;
        let incoming = read_backup(&cache, &revision)?;
        replace(source, &cache, version, &incoming)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::tests::isolated_runtime;
    use tokio::time::{Duration, sleep, timeout};

    fn fixture(root: &Path) -> Result<(Runtime, PathBuf, PathBuf, Vec<u8>)> {
        let runtime = isolated_runtime(root)?;
        fs::write(
            root.join("core/python/model_worker.py"),
            r#"
import json, pathlib, sys, time
root = pathlib.Path(sys.argv[sys.argv.index('--weights') + 1])
for line in sys.stdin:
    r = json.loads(line)
    result = {'protocol': 1}
    if r['op'] == 'ocr':
        with (root / 'ocr_calls').open('a') as f:
            print('ocr', file=f)
        while (root / 'wait').exists():
            time.sleep(.01)
        result = {'img_width': 32, 'img_height': 32, 'blocks': [
            {'lines': ['新規'], 'box': [4, 4, 15, 25], 'vertical': True}]}
        if (root / 'detected.json').exists():
            result = json.loads((root / 'detected.json').read_text())
    ok = r['op'] != 'ocr' or not (root / 'fail').exists()
    print(json.dumps({'id':r['id'], 'ok':ok, 'result':result, 'error':'forced failure'}), flush=True)
    if r['op'] == 'shutdown': break
"#,
        )?;
        let source = root.join("page.pgm");
        fs::write(
            &source,
            [b"P5\n32 32\n255\n".as_slice(), &[255; 1024]].concat(),
        )?;
        let cache = runtime.cache_for(&source, "vision")?;
        let mut original = serde_json::to_vec_pretty(
            &json!({"version":2,"width":32,"height":32,"blocks":[
            {"id":"9","source":"手改","translation":"保留的手工翻译","edited":true,"box":[3,5,18,22]}]}),
        )?;
        original.extend_from_slice(b" \n"); // Recover these exact bytes, including formatting.
        persistence::atomic_bytes(&cache, &original)?;
        Ok((runtime, source, cache, original))
    }

    fn digest(bytes: &[u8]) -> String {
        format!("{:x}", Sha256::digest(bytes))
    }

    #[tokio::test]
    async fn refresh_ignores_seeds_and_undo_preserves_exact_revisions_across_edits() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let (runtime, source, cache, original) = fixture(root)?;
        let text = runtime.cache_for(&source, "text")?;
        persistence::atomic_bytes(&text, &original)?;
        let rev_a = digest(&original);
        let a = PageVersion {
            cache: &cache,
            revision: &rev_a,
        };
        let settings = Settings::default();
        assert!(
            runtime
                .refresh_page_ocr(&source, "text", a, &settings)
                .await
                .unwrap_err()
                .is::<PageRevisionChanged>()
        );
        fs::write(root.join("fail"), "")?;
        assert!(
            runtime
                .refresh_page_ocr(&source, "vision", a, &settings)
                .await
                .is_err()
        );
        assert_eq!(fs::read(&cache)?, original);
        assert!(!can_restore(&cache, &rev_a));
        fs::remove_file(root.join("fail"))?;

        let first = runtime
            .refresh_page_ocr(&source, "vision", a, &settings)
            .await?;
        assert_eq!(first["page"]["blocks"][0]["source"], "新規");
        assert_eq!(first["page"]["blocks"][0]["translation"], "");
        assert_eq!(first["can_restore"], true);
        assert_eq!(fs::read(first["backup"].as_str().unwrap())?, original);
        let rev_b = first["revision"].as_str().unwrap();
        let b = PageVersion {
            cache: &cache,
            revision: rev_b,
        };
        let repeat = runtime
            .refresh_page_ocr(&source, "vision", b, &settings)
            .await?;
        assert_eq!(repeat["changed"], false);
        assert_eq!(repeat["backup"], first["backup"]);
        assert_eq!(
            fs::read_to_string(root.join("ocr_calls"))?.lines().count(),
            3
        );
        assert!(
            runtime
                .restore_page_cache(&source, "vision", a)
                .await
                .unwrap_err()
                .is::<PageRevisionChanged>()
        );
        assert_eq!(
            runtime.load_page(&source, &source, "vision").await?["can_restore"],
            true
        );
        runtime.restore_page_cache(&source, "vision", b).await?;
        assert_eq!(fs::read(&cache)?, original);
        runtime.restore_page_cache(&source, "vision", a).await?;
        let edited = runtime
            .edit(
                &cache,
                "1",
                &json!({"translation":"第二次手改","edited":true}),
                Some(rev_b),
                Some(&source),
            )
            .await?;
        let edited_bytes = fs::read(&cache)?;
        let edited_version = PageVersion {
            cache: &cache,
            revision: edited["revision"].as_str().unwrap(),
        };
        // The second refresh really changes the OCR. A stable edited block
        // now retains its translation without consuming another undo slot.
        persistence::atomic_json(
            &root.join("detected.json"),
            &json!({
                "img_width":32,"img_height":32,
                "blocks":[{"lines":["別の言葉"],"box":[4,4,15,25],"vertical":true}]
            }),
        )?;
        let refreshed = runtime
            .refresh_page_ocr(&source, "vision", edited_version, &settings)
            .await?;
        assert_eq!(
            fs::read(refreshed["backup"].as_str().unwrap())?,
            edited_bytes
        );
        assert_eq!(fs::read(first["backup"].as_str().unwrap())?, original);
        let new_bytes = fs::read(&cache)?;
        let restored = runtime
            .restore_page_cache(
                &source,
                "vision",
                PageVersion {
                    cache: &cache,
                    revision: refreshed["revision"].as_str().unwrap(),
                },
            )
            .await?;
        assert_eq!(fs::read(&cache)?, edited_bytes);
        assert_eq!(restored["page"]["blocks"][0]["translation"], "第二次手改");
        assert_eq!(fs::read(restored["backup"].as_str().unwrap())?, new_bytes);
        assert_eq!(restored["can_restore"], true);
        runtime
            .restore_page_cache(&source, "vision", edited_version)
            .await?;
        assert_eq!(fs::read(&cache)?, new_bytes);
        assert_eq!(fs::read(&text)?, original);
        assert!(!can_restore(&text, &rev_a));
        // Quota and age sweeps cannot sever this page from its undo history.
        let store = crate::store::translation_cache::Store {
            root: runtime.cache_root.clone(),
        };
        store.sweep(std::time::SystemTime::now(), 0, 0)?;
        assert_eq!(fs::read(&cache)?, new_bytes);
        assert_eq!(fs::read(first["backup"].as_str().unwrap())?, original);
        runtime.close().await
    }

    #[tokio::test]
    async fn changed_ids_carry_acknowledgements_and_undo_restores_each_review() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let root = tmp.path();
        let (runtime, source, cache, _) = fixture(root)?;
        let settings = Settings::default();
        let old = json!({"width":32,"height":32,"blocks":[
            {"id":"old","box":[4,4,15,25],"source":"消えない","translation":"消失了","ocr_confirmed":true},
            {"id":"2","box":[18,4,29,25],"source":"見えない","translation":"看清了","ocr_confirmed":true}]});
        persistence::atomic_json(&cache, &old)?;
        let revision_a = digest(&fs::read(&cache)?);
        let initial = runtime.proofread_page(&source, "vision", &settings);
        for row in initial["items"].as_array().unwrap() {
            runtime
                .confirm_proofread_item(
                    &source,
                    "vision",
                    &settings,
                    row["block_id"].as_str().unwrap(),
                    row["signature"].as_str().unwrap(),
                    Some(&revision_a),
                )
                .await?;
        }
        assert_eq!(initial["items"].as_array().unwrap().len(), 2);
        let old_ack = fs::read(cache.with_extension("proofreading"))?;
        let detected = json!({"img_width":32,"img_height":32,"blocks":[
            {"lines":["消えない"],"box":[5,4,16,25],"vertical":true},
            {"lines":["ここです"],"box":[18,4,29,25],"vertical":true}]});
        persistence::atomic_json(&root.join("detected.json"), &detected)?;
        let a = PageVersion {
            cache: &cache,
            revision: &revision_a,
        };
        let refreshed = runtime
            .refresh_page_ocr(&source, "vision", a, &settings)
            .await?;
        let stable = &refreshed["page"]["blocks"][0];
        assert_eq!(stable["translation"], "消失了");
        assert_eq!(
            refreshed["reconciliation"],
            json!({"retained":1,"needs_review":1})
        );
        assert!(!crate::translate::pipeline::allowed(stable, None));
        assert!(crate::translate::pipeline::allowed(stable, Some("1")));
        let mut modified = stable.clone();
        modified["translation"] = json!("最新译文");
        assert!(crate::translate::pipeline::allowed(&modified, None));
        assert_eq!(fs::read(cache.with_extension("proofreading"))?, old_ack);
        let b = PageVersion {
            cache: &cache,
            revision: refreshed["revision"].as_str().unwrap(),
        };
        let updated = runtime.proofread_page(&source, "vision", &settings);
        let findings = updated["items"].as_array().unwrap();
        assert_eq!(findings.len(), 2);
        assert_eq!(findings[0]["confirmed"], true);
        assert_eq!(findings[1]["confirmed"], false);
        assert_eq!(findings[1]["ocr_change"]["kind"], "changed");
        assert_eq!(
            findings[1]["ocr_change"]["previous"][0]["translation"],
            "看清了"
        );
        let repeat = runtime
            .refresh_page_ocr(&source, "vision", b, &settings)
            .await?;
        assert_eq!(repeat["changed"], false);
        assert_eq!(repeat["revision"], refreshed["revision"]);
        runtime
            .confirm_proofread_item(
                &source,
                "vision",
                &settings,
                "2",
                findings[1]["signature"].as_str().unwrap(),
                Some(b.revision),
            )
            .await?;
        let confirmed = runtime
            .refresh_page_ocr(&source, "vision", b, &settings)
            .await?;
        assert_eq!(confirmed["changed"], false);
        assert_eq!(confirmed["reconciliation"]["needs_review"], 0);
        runtime.restore_page_cache(&source, "vision", b).await?;
        let back = runtime.proofread_page(&source, "vision", &settings);
        assert_eq!(back["revision"], revision_a);
        assert!(
            back["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|x| x["confirmed"] == true)
        );
        runtime.restore_page_cache(&source, "vision", a).await?;
        let forward = runtime.proofread_page(&source, "vision", &settings);
        assert_eq!(forward["revision"], b.revision);
        assert!(
            forward["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|x| x["confirmed"] == true)
        );
        runtime.close().await
    }

    #[tokio::test]
    async fn directly_confirmed_translation_keeps_revision_history_and_survives_a_batch()
    -> Result<()> {
        for (mode, provider) in [("text", "ollama"), ("vision", "omlx")] {
            let tmp = tempfile::tempdir()?;
            let (runtime, source, _, original) = fixture(tmp.path())?;
            let cache = runtime.cache_for(&source, mode)?;
            persistence::atomic_bytes(&cache, &original)?;
            let settings = Settings::default();
            let original_revision = digest(&original);
            let first = runtime
                .refresh_page_ocr(
                    &source,
                    mode,
                    PageVersion {
                        cache: &cache,
                        revision: &original_revision,
                    },
                    &settings,
                )
                .await?;
            assert!(first["page"]["blocks"][0]["ocr_change"].is_object());
            let mut translated = persistence::parse_page(&fs::read(&cache)?)?;
            // Model output was saved before the reader checked this changed
            // block. The test image is blank, so mark the OCR itself as real.
            translated["blocks"][0]["translation"] = json!("刚出现");
            translated["blocks"][0]["ocr_confirmed"] = json!(true);
            crate::store::translation_cache::mark_manual(&mut translated);
            crate::page::layout::structure::sync(&mut translated)?;
            persistence::atomic_json(&cache, &translated)?;
            let before = fs::read(&cache)?;
            let revision = digest(&before);
            let version = PageVersion {
                cache: &cache,
                revision: &revision,
            };
            let item = &runtime.proofread_page(&source, mode, &settings)["items"][0];
            runtime
                .confirm_proofread_item(
                    &source,
                    mode,
                    &settings,
                    "1",
                    item["signature"].as_str().unwrap(),
                    Some(&revision),
                )
                .await?;
            assert!(crate::translate::pipeline::allowed(
                &translated["blocks"][0],
                None
            ));
            let same = runtime
                .refresh_page_ocr(&source, mode, version, &settings)
                .await?;
            assert_eq!(
                same["reconciliation"],
                json!({"retained":1,"needs_review":0})
            );
            assert_eq!(same["changed"], false);
            assert_eq!(same["revision"], revision);
            assert_eq!(same["backup"], first["backup"]);
            assert_eq!(fs::read(&cache)?, before);
            // A different unavailable model forces all eligible blocks to be
            // retranslated. Success verifies the confirmed block was skipped.
            let service = crate::translate::client::TranslationService::new(
                provider,
                Some("http://127.0.0.1:1"),
                None,
            )?;
            let options = crate::runtime::ProcessOptions {
                operation: "translate",
                mode,
                model: "absent",
                block_id: None,
                previous_image: None,
                expected_page: None,
                unit: "dialogues",
                batch_size: 1,
                retry: false,
                interactive_remote: false, reuse_ocr: false,
            };
            let mut writer = crate::translate::pipeline::FileObserver {
                destination: &cache,
                status: None,
                metrics: None,
            };
            runtime
                .process_page(&source, &settings, &cache, &options, &service, &mut writer)
                .await?;
            let after_batch = fs::read(&cache)?;
            let batch_page = persistence::parse_page(&after_batch)?;
            assert_eq!(batch_page["blocks"][0]["translation"], "刚出现");
            assert!(
                batch_page["blocks"][0]
                    .get("_koma_batch_confirmation")
                    .is_none()
            );
            assert!(
                batch_page["blocks"][0]
                    .get("ocr_refresh_confirmation")
                    .is_none()
            );
            let batch_revision = digest(&after_batch);
            let batch_version = PageVersion {
                cache: &cache,
                revision: &batch_revision,
            };
            let same = runtime
                .refresh_page_ocr(&source, mode, batch_version, &settings)
                .await?;
            assert_eq!(
                same["changed"], false,
                "repeat after batch layout normalization"
            );
            assert_eq!(same["revision"], batch_revision);
            assert_eq!(same["backup"], first["backup"]);
            runtime
                .restore_page_cache(&source, mode, batch_version)
                .await?;
            assert_eq!(fs::read(&cache)?, original);
            runtime.close().await?;
        }
        Ok(())
    }

    #[test]
    fn retained_counts_matched_members_of_a_preserved_whole_translation() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let (_, source, cache, _) = fixture(tmp.path())?;
        let previous = json!({"width":32,"height":32,
            "blocks":[{"id":"a","box":[1,2,9,15],"source":"本当に","translation":"","ocr_confirmed":true},
                {"id":"b","box":[18,2,28,15],"source":"いいの","translation":"","ocr_confirmed":true}],
            "dialogues":[{"source":"本当に\nいいの","block_ids":["a","b"],"full_translation":"真的可以吗？",
                "mapping":{"a":"","b":""},"mapping_status":"whole_only"}]});
        let detected = json!({"width":32,"height":32,
            "blocks":[{"id":"1","box":[1,2,9,15],"source":"本当に","translation":""},
                {"id":"2","box":[18,2,28,15],"source":"いいの","translation":""}],
            "dialogues":[{"source":"本当に\nいいの","block_ids":["1","2"]}]});
        let (bytes, stats) = reconciliation(
            &fs::read(&source)?,
            &cache,
            "text",
            &serde_json::to_vec(&previous)?,
            previous,
            detected,
        )?;
        let page = persistence::parse_page(&bytes)?;
        assert!(
            crate::compat::array(&page["blocks"])
                .iter()
                .all(|b| b["translation"] == "" && b["dialogue_translation"] == "真的可以吗？")
        );
        assert_eq!(stats["retained"], 2);
        Ok(())
    }

    #[tokio::test]
    async fn unchanged_text_and_geometry_still_publish_new_pixel_evidence() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let (runtime, source, cache, original) = fixture(tmp.path())?;
        let settings = Settings::default();
        let initial = PageVersion {
            cache: &cache,
            revision: &digest(&original),
        };
        runtime
            .refresh_page_ocr(&source, "vision", initial, &settings)
            .await?;
        let mut page = persistence::parse_page(&fs::read(&cache)?)?;
        // An older checker recorded no suspicion for exactly this detection.
        page["blocks"][0]
            .as_object_mut()
            .unwrap()
            .remove("ocr_review");
        persistence::atomic_json(&cache, &page)?;
        let old = fs::read(&cache)?;
        let next = runtime
            .refresh_page_ocr(
                &source,
                "vision",
                PageVersion {
                    cache: &cache,
                    revision: &digest(&old),
                },
                &settings,
            )
            .await?;
        assert_eq!(next["changed"], true);
        assert_eq!(next["page"]["blocks"][0]["ocr_review"]["code"], "no_ink");
        assert_eq!(fs::read(next["backup"].as_str().unwrap())?, old);
        runtime.close().await
    }

    #[tokio::test]
    async fn seeded_refresh_preserves_mode_specific_reviews_without_mutating_its_seed() -> Result<()>
    {
        let tmp = tempfile::tempdir()?;
        let root = tmp.path();
        let (mut runtime, source, vision, _) = fixture(root)?;
        fs::remove_file(&vision)?;
        let seed = root.join("stable");
        fs::create_dir(&seed)?;
        runtime.seed_root = Some(seed.clone());
        let text = runtime.cache_for(&source, "text")?;
        let stable = seed.join(text.file_name().unwrap());
        let old = json!({"width":32,"height":32,"blocks":[
            {"id":"old","source":"消えない","box":[4,4,15,25],"translation":"消失了","edited":true}]});
        persistence::atomic_json(&stable, &old)?;
        let bytes = fs::read(&stable)?;
        let settings = Settings::default();
        persistence::atomic_json(
            &root.join("detected.json"),
            &json!({
                "img_width":32,"img_height":32,"blocks":[{"lines":["消えない"],"box":[5,4,16,25],"vertical":true}]
            }),
        )?;
        let initial = runtime.proofread_page(&source, "text", &settings);
        let signature = initial["items"][0]["signature"].as_str().unwrap();
        runtime
            .confirm_proofread_item(&source, "text", &settings, "old", signature, None)
            .await?;
        let get_seed = |mode, cache: &Path| {
            runtime
                .chapter_ocr_seed(&source, cache, mode, &settings, None)
                .map(|s| s.expect("fixture seed").0)
        };
        let visual_seed = get_seed("vision", &vision)?;
        let result = runtime
            .refresh_seeded_ocr(&source, &vision, "vision", &settings, &visual_seed)
            .await?;
        assert_eq!(result["page"]["blocks"][0]["translation"], "消失了");
        assert_eq!(
            runtime.proofread_page(&source, "vision", &settings)["items"][0]["confirmed"],
            false
        );
        assert!(!text.exists());
        let text_seed = get_seed("text", &text)?;
        let acknowledged = fs::read(text.with_extension("proofreading"))?;
        fs::write(text.with_extension("proofreading"), b"invalid sidecar")?;
        assert!(
            runtime
                .refresh_seeded_ocr(&source, &text, "text", &settings, &text_seed)
                .await
                .is_err()
        );
        assert!(!text.exists() && !text.with_extension("ocr-history").exists());
        assert_eq!(fs::read(&stable)?, bytes);
        fs::write(text.with_extension("proofreading"), &acknowledged)?;
        let result = runtime
            .refresh_seeded_ocr(&source, &text, "text", &settings, &text_seed)
            .await?;
        assert_eq!(
            result["reconciliation"],
            json!({"retained":1,"needs_review":0})
        );
        assert_eq!(
            runtime.proofread_page(&source, "text", &settings)["items"][0]["confirmed"],
            true
        );
        runtime
            .restore_page_cache(
                &source,
                "text",
                PageVersion {
                    cache: &text,
                    revision: result["revision"].as_str().unwrap(),
                },
            )
            .await?;
        assert_eq!(fs::read(&text)?, bytes);
        assert_eq!(fs::read(&stable)?, bytes);
        assert_eq!(fs::read(text.with_extension("proofreading"))?, acknowledged);
        assert_eq!(
            runtime.proofread_page(&source, "text", &settings)["items"][0]["confirmed"],
            true
        );
        runtime.close().await
    }

    #[tokio::test]
    async fn an_unwritable_or_damaged_backup_never_replaces_the_page() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let (runtime, source, cache, original) = fixture(temp.path())?;
        let revision = digest(&original);
        let current = PageVersion {
            cache: &cache,
            revision: &revision,
        };
        let blocked = backup_path(&cache, &revision);
        fs::create_dir_all(&blocked)?;
        assert!(
            runtime
                .refresh_page_ocr(&source, "vision", current, &Settings::default())
                .await
                .is_err()
        );
        assert_eq!(fs::read(&cache)?, original);
        fs::remove_dir(&blocked)?;
        let refresh = runtime
            .refresh_page_ocr(&source, "vision", current, &Settings::default())
            .await?;
        let bytes = fs::read(&cache)?;
        fs::write(blocked, "corrupt backup")?;
        let active = PageVersion {
            cache: &cache,
            revision: refresh["revision"].as_str().unwrap(),
        };
        assert!(
            runtime
                .restore_page_cache(&source, "vision", active)
                .await
                .is_err()
        );
        assert_eq!(fs::read(&cache)?, bytes);
        runtime.close().await
    }

    #[tokio::test]
    async fn cancellation_and_source_or_page_replacement_keep_the_active_snapshot() -> Result<()> {
        for scenario in ["cancel", "source", "cache"] {
            let temp = tempfile::tempdir()?;
            let root = temp.path();
            let (runtime, source, cache, original) = fixture(root)?;
            let revision = digest(&original);
            let version = PageVersion {
                cache: &cache,
                revision: &revision,
            };
            let settings = Settings::default();
            fs::write(root.join("wait"), "")?;
            let mut active = original.clone();
            {
                let work = runtime.refresh_page_ocr(&source, "vision", version, &settings);
                tokio::pin!(work);
                tokio::select! {
                    result = &mut work => anyhow::bail!("unexpected early result: {result:?}"),
                    started = timeout(Duration::from_secs(8), async {
                        while !root.join("ocr_calls").exists() { sleep(Duration::from_millis(10)).await; }
                    }) => started?,
                }
                if scenario == "source" {
                    fs::write(&source, "another source")?;
                }
                if scenario == "cache" {
                    active.extend_from_slice(b" \n");
                    persistence::atomic_bytes(&cache, &active)?;
                }
                if scenario != "cancel" {
                    fs::remove_file(root.join("wait"))?;
                    assert!(work.await.unwrap_err().is::<PageRevisionChanged>());
                }
            }
            runtime.release_ocr().await?;
            assert_eq!(fs::read(&cache)?, active);
            assert!(!can_restore(&cache, &digest(&active)));
            runtime.close().await?;
        }
        Ok(())
    }
}
