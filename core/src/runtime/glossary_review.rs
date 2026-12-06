//! Compare a single selected reader page without materializing or editing its
//! cache. An explicit edit must match the image, mode, page and term evidence.
use super::{PageVersion, Runtime, export_source, page_source::Original};
use crate::compat::{array, keeps_original, truth, valid_box};
use crate::translate::glossary::{self, Entry};
use crate::page::mask::ocr_review;
use crate::store::persistence;
use crate::page::mask::preserved_bubbles;
use crate::super_resolution::Settings;
use anyhow::{Context, Result, ensure};
use serde::Serialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{collections::HashMap, fs, path::Path};

#[derive(Serialize)]
struct Finding<'a> {
    block_id: &'a str,
    source: String,
    translation: &'a str,
    terms: Vec<&'a Entry>,
    anchors: Vec<Anchor<'a>>,
}

#[derive(Serialize)]
struct Anchor<'a> {
    id: &'a str,
    source: &'a str,
    #[serde(rename = "box")]
    bounds: Option<[f64; 4]>,
}

impl<'a> Anchor<'a> {
    fn from_block(block: &'a Value) -> Option<Self> {
        Some(Self {
            id: block["id"].as_str()?,
            source: block["source"].as_str().filter(|s| !s.trim().is_empty())?,
            bounds: valid_box(&block["box"]),
        })
    }
}

#[derive(Default)]
struct Comparison<'a> {
    compared: bool,
    rows: Vec<Finding<'a>>,
}

fn comparable(block: &Value) -> bool {
    !keeps_original(block)
        && !truth(&block["duplicate_of"])
        && !ocr_review::suppressed(block)
        && block["overlay"] != "skip"
        && block["text_kind"] != "noise"
        && !truth(&block["error"])
        && !truth(&block["source_translation_pending"])
}

// An intact whole-only dialogue has one translation and no per-box mapping.
// Compare against that whole sentence and present it as a read-only clue.
fn whole_findings<'a>(page: &'a Value, entries: &'a [Entry]) -> Comparison<'a> {
    let by_id: HashMap<_, _> = array(&page["blocks"])
        .iter()
        .filter_map(|b| Some((b["id"].as_str()?, b)))
        .collect();
    let mut results = Comparison::default();
    for group in array(&page["dialogues"])
        .iter()
        .filter(|g| g["translation_mode"] == "dialogue" && g["mapping_status"] == "whole_only")
    {
        let Some(full) = group["full_translation"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
        else {
            continue;
        };
        let mut first_hit = None;
        let mut anchors = vec![];
        let mut missing = vec![];
        for block in array(&group["block_ids"])
            .iter()
            .filter_map(|id| by_id.get(id.as_str()?))
            .filter(|b| comparable(b))
        {
            let Some(anchor) = Anchor::from_block(block) else {
                continue;
            };
            results.compared = true;
            for term in glossary::matching(entries, anchor.source) {
                if !glossary::contains_target(full, term) && !missing.contains(&term) {
                    first_hit.get_or_insert(anchor.id);
                    missing.push(term);
                }
            }
            anchors.push(anchor);
        }
        if let Some(block_id) = first_hit {
            let source = group["source"]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| {
                    anchors
                        .iter()
                        .map(|a| a.source)
                        .collect::<Vec<_>>()
                        .join("\n")
                });
            results.rows.push(Finding {
                block_id,
                source,
                translation: full,
                terms: missing,
                anchors,
            });
        }
    }
    results
}

fn findings<'a>(page: &'a Value, entries: &'a [Entry]) -> Comparison<'a> {
    let mut whole = HashMap::new();
    for group in array(&page["dialogues"])
        .iter()
        .filter(|g| g["translation_mode"] == "dialogue")
    {
        for id in array(&group["block_ids"]).iter().filter_map(Value::as_str) {
            whole.insert(id, group);
        }
    }
    let mut results = Comparison::default();
    for block in array(&page["blocks"]) {
        if !comparable(block) {
            continue;
        }
        let Some(anchor) = Anchor::from_block(block) else {
            continue;
        };
        let Some(translation) = block["translation"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
        else {
            continue;
        };
        let (id, source) = (anchor.id, anchor.source);
        let group = whole.get(id);
        if group.is_some_and(|g| g["mapping_status"] == "whole_only") {
            continue;
        }
        results.compared = true;
        // Line mapping is approximate. A name already present in another line
        // of the same displayed full translation is not evidence of a mismatch.
        let full = group.and_then(|g| g["full_translation"].as_str());
        let terms: Vec<_> = glossary::matching(entries, source)
            .into_iter()
            .filter(|term| {
                !glossary::contains_target(translation, term)
                    && !full.is_some_and(|text| glossary::contains_target(text, term))
            })
            .collect();
        if !terms.is_empty() {
            results.rows.push(Finding {
                block_id: id,
                source: source.to_string(),
                translation,
                terms,
                anchors: vec![anchor],
            });
        }
    }
    results
}

fn review_copy(page: &mut Value, original: Original<'_>, cache: &Path) -> Result<()> {
    let ids = preserved_bubbles::legacy_ids(page);
    if !ids.is_empty() {
        let bytes;
        let pixels = match original {
            Original::Bytes(pixels) => pixels,
            Original::Path(image) => {
                bytes = super::read_page_image(image, cache)?;
                &bytes
            }
        };
        super::migrate_preserved_ids(page, pixels, ids)?;
    }
    export_source::audit_for_read(page)?;
    // Older manual edits may have invalidated a full dialogue without updating
    // its derived display fields on disk. Only inspect the current grouping.
    if !array(&page["dialogues"]).is_empty() {
        crate::page::layout::structure::sync(page)?;
    }
    Ok(())
}

impl Runtime {
    pub fn glossary_scan_page(
        &self,
        image: &Path,
        mode: &str,
        settings: &Settings,
    ) -> Result<Value> {
        let scope = glossary::list(glossary::chapter_for(image)?)?;
        let original = Original::Path(image);
        let cache = self.read_only_cache_for(image, mode)?;
        let mut result = json!({"work":scope.work,"cache":cache,"revision":null,"compared":false,"items":[],"whole_items":[],"note":null});
        let Some((mut page, revision)) =
            self.proofread_record(original, &cache, mode, settings)?
        else {
            result["note"] = json!("此页尚无译文缓存。");
            return Ok(result);
        };
        review_copy(&mut page, original, &cache)?;
        ensure!(self.read_only_cache_for(image, mode)? == cache, persistence::PageRevisionChanged);
        let blocks = findings(&page, &scope.entries);
        let whole = whole_findings(&page, &scope.entries);
        let compared = blocks.compared || whole.compared;
        result["compared"] = json!(compared);
        result["items"] = serde_json::to_value(blocks.rows)?;
        result["whole_items"] = serde_json::to_value(whole.rows)?;
        if !compared {
            result["note"] = json!("此页尚无可核对的已译对白。");
        } else if revision.is_none() && !array(&result["items"]).is_empty() {
            result["note"] = json!("旧版或派生缓存仅供检查，请先打开此页，再重新检查并保存修改。");
        }
        result["revision"] = json!(revision);
        Ok(result)
    }

    pub async fn glossary_apply(&self, request: &Value) -> Result<Value> {
        let string = |key: &str| {
            request[key]
                .as_str()
                .with_context(|| format!("缺少译名核对参数 {key}"))
        };
        let image = Path::new(string("image")?);
        let mode = string("mode")?;
        let id = string("block_id")?;
        let source = string("source")?;
        let translated = string("translation")?;
        let replacement = string("replacement")?;
        ensure!(
            !replacement.trim().is_empty() && replacement != translated,
            "请先修改该框的中文译文再保存。"
        );
        let preview_terms: Vec<Entry> =
            serde_json::from_value(request["terms"].clone()).context("待核对词条无效。")?;
        let original = fs::read(image)?;
        let cache = self
            .cache_directory(mode)?
            .join(format!("{:x}.json", Sha256::digest(&original)));
        let version = PageVersion {
            cache: Path::new(string("cache")?),
            revision: string("revision")?,
        };
        let work = Path::new(string("work")?);
        let chapter = glossary::chapter_for(image)?.canonicalize()?;

        // A machine translation can hold the page lock while waiting for a
        // model. Do not block readers from updating the glossary during that wait.
        let _writer = self.cache_policy.lock_page(&cache).await?;
        let _scopes = glossary::scope_locks(&chapter, work).await?;
        let scope = glossary::list(&chapter)?;
        ensure!(
            scope.exists && scope.work == work,
            "此页所属译名表已改变，请重新检查。"
        );
        let page_bytes = version.verified_bytes(&cache)?;
        let mut page = persistence::parse_page(&page_bytes)?;
        review_copy(&mut page, Original::Bytes(&original), &cache)?;
        let evidence = findings(&page, &scope.entries)
            .rows
            .into_iter()
            .find(|row| row.block_id == id)
            .context("这处译名已更新，请重新检查。")?;
        ensure!(
            evidence.source == source
                && evidence.translation == translated
                && evidence.terms.into_iter().eq(&preview_terms),
            "这处译名已更新，请重新检查。"
        );
        let values =
            json!({"translation":replacement, "edited":true, "error":"", "quality_warnings":[]});
        self.edit_locked(&cache, id, &values, &page_bytes, Some(image))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::tests::isolated_runtime;
    use std::path::PathBuf;

    fn block(id: &str) -> Value {
        json!({"id":id, "source":"ハルさんが来た", "translation":"阿春来了", "edited":false,"box":[4,5,20,30]})
    }

    #[test]
    fn findings_only_include_translated_visible_boxes_and_coherent_terms() {
        let terms = vec![
            Entry {
                source: "ハル".into(),
                target: "小春".into(),
            },
            Entry {
                source: "ハルさん".into(),
                target: "春小姐".into(),
            },
        ];
        let mut previously_translated = block("wanted");
        // A retry failure keeps the last usable translation on screen.
        previously_translated["retranslation_error"] = json!("重试未完成");
        let mut blocks = vec![previously_translated];
        for (key, value) in [
            ("source", json!("")),
            ("translation", json!("  ")),
            ("translation", json!("春小姐来了")),
            ("keep_original", json!(true)),
            ("duplicate_of", json!("wanted")),
            ("error", json!("待译")),
            ("source_translation_pending", json!(true)),
            ("overlay", json!("skip")),
            ("text_kind", json!("noise")),
            ("ocr_review", json!({"status":"suspect"})),
        ] {
            let mut b = block(key);
            b[key] = value;
            blocks.push(b);
        }
        for id in ["merged", "mapped"] {
            blocks.push(block(id));
        }
        let page = json!({"blocks":blocks,"dialogues":[
            {"block_ids":["merged"],"translation_mode":"dialogue","mapping_status":"whole_only","full_translation":"春来了"},
            {"block_ids":["mapped"],"translation_mode":"dialogue","mapping_status":"lines_unreviewed","full_translation":"春小姐来了"}
        ]});
        let found = findings(&page, &terms).rows;
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].block_id, "wanted");
        assert_eq!(found[0].terms, [&terms[1]]);
    }

    #[tokio::test]
    async fn unmapped_dialogue_reports_only_a_read_only_full_translation() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path().canonicalize()?;
        let runtime = isolated_runtime(&root)?;
        let image = root.join("unmapped.png");
        fs::write(&image, b"unmapped dialogue fixture")?;
        let cache = runtime.cache_for(&image, "text")?;
        let term = json!({"chapter":root,"work":root,"source":"ハル","target":"小春","expected_target":null});
        glossary::change(&term, false).await?;
        let mut first = block("b1");
        first["translation"] = json!("");
        first["box"] = json!([10, 15, 24, 30]);
        let mut second = block("b2");
        second["source"] = json!("待って！");
        second["translation"] = json!("");
        let mut page = json!({"width":100,"height":100,"blocks":[first,second],"dialogues":[{
            "source":"ハルさんが来た、待って！","block_ids":["b1","b2"],"full_translation":"阿春来了，等等。",
            "mapping":{"b1":"","b2":""},"mapping_status":"whole_only"
        }]});
        persistence::atomic_json(&cache, &page)?;
        let before = fs::read(&cache)?;
        let scan = runtime.glossary_scan_page(&image, "text", &Settings::default())?;
        assert!(array(&scan["items"]).is_empty());
        assert_eq!(
            scan["whole_items"],
            json!([{"block_id":"b1","source":"ハルさんが来た、待って！",
            "translation":"阿春来了，等等。","terms":[{"source":"ハル","target":"小春"}],
            "anchors":[{"id":"b1","source":"ハルさんが来た","box":[10.,15.,24.,30.]},
            {"id":"b2","source":"待って！","box":[4.,5.,20.,30.]}]}])
        );
        assert!(scan["note"].is_null() && scan["compared"] == true);
        let mut attempt = scan["whole_items"][0].clone();
        for key in ["work", "cache", "revision"] {
            attempt[key] = scan[key].clone();
        }
        attempt["image"] = json!(image);
        attempt["mode"] = json!("text");
        attempt["replacement"] = json!("小春来了，等等。");
        assert!(runtime.glossary_apply(&attempt).await.is_err());
        assert_eq!(fs::read(&cache)?, before);
        page["dialogues"][0]["full_translation"] = json!("小春已经来了，等等。");
        persistence::atomic_json(&cache, &page)?;
        let matched = runtime.glossary_scan_page(&image, "text", &Settings::default())?;
        assert!(
            array(&matched["items"]).is_empty()
                && array(&matched["whole_items"]).is_empty()
                && matched["note"].is_null()
                && matched["compared"] == true
        );
        Ok(())
    }

    #[tokio::test]
    async fn counts_translated_pages_independently_of_findings() -> Result<()> {
        let root = tempfile::tempdir()?;
        let runtime = isolated_runtime(root.path())?;
        let image = root.path().join("ocr-only.png");
        fs::write(&image, b"selective scan fixture")?;
        let scan = || runtime.glossary_scan_page(&image, "text", &Settings::default());
        let cache = runtime.cache_for(&image, "text")?;
        assert_eq!(scan()?["compared"], false);
        let mut page = json!({"width":100,"height":100,"blocks":[block("old")],"dialogues":[]});
        page["blocks"][0]["translation"] = json!("");
        persistence::atomic_json(&cache, &page)?;
        let untranslated = scan()?;
        assert!(untranslated["compared"] == false && untranslated["note"].is_string());
        page["blocks"][0]["translation"] = json!("已翻译");
        persistence::atomic_json(&cache, &page)?;
        assert!(
            scan()?["compared"] == true,
            "no glossary yet, but translated text exists"
        );
        glossary::change(
            &json!({"chapter":root.path(),"work":root.path(),"source":"ユキ",
            "target":"小雪","expected_target":null}),
            false,
        )
        .await?;
        let unmatched = scan()?;
        assert!(unmatched["compared"] == true && array(&unmatched["items"]).is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn editing_a_mapped_line_invalidates_its_display_mapping() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path().canonicalize()?;
        let runtime = isolated_runtime(&root)?;
        let image = root.join("mapped.png");
        fs::write(&image, b"mapped dialogue fixture")?;
        let cache = runtime.cache_for(&image, "text")?;
        let term = json!({"chapter":root,"work":root,"source":"ハル","target":"小春","expected_target":null});
        glossary::change(&term, false).await?;
        let mut second = block("b2");
        second["source"] = json!("待って！");
        second["translation"] = json!("等等。");
        let mut page = json!({"width":100,"height":100,"blocks":[block("b1"),second],"dialogues":[{
            "source":"ハルさんが来た、待って！","block_ids":["b1","b2"],"full_translation":"阿春来了\n等等。",
            "mapping":{"b1":"阿春来了","b2":"等等。"},"mapping_status":"lines_unreviewed"
        }]});
        crate::page::layout::structure::sync(&mut page)?;
        assert_eq!(page["dialogues"][0]["translation_mode"], "dialogue");
        persistence::atomic_json(&cache, &page)?;
        let scan = runtime.glossary_scan_page(&image, "text", &Settings::default())?;
        assert_eq!(
            scan["items"][0]["anchors"],
            json!([{"id":"b1","source":"ハルさんが来た","box":[4.,5.,20.,30.]}])
        );
        let mut req = scan["items"][0].clone();
        for key in ["work", "cache", "revision"] {
            req[key] = scan[key].clone();
        }
        req["image"] = json!(image);
        req["mode"] = json!("text");
        req["replacement"] = json!("小春来了。");
        runtime.glossary_apply(&req).await?;
        let saved = persistence::parse_page(&fs::read(&cache)?)?;
        assert_eq!(saved["dialogues"][0]["translation_mode"], "blocks");
        assert_eq!(saved["dialogues"][0]["translation"], "小春来了。\n等等。");
        assert_eq!(saved["blocks"][1]["translation"], "等等。");
        Ok(())
    }

    #[tokio::test]
    async fn scan_is_read_only_edit_requires_exact_evidence_and_preserves_neighbors() -> Result<()>
    {
        let temp = tempfile::tempdir()?;
        let root = temp.path().canonicalize()?;
        let runtime = isolated_runtime(&root)?;
        let chapter = root.join("manga");
        fs::create_dir(&chapter)?;
        let image = chapter.join("1.png");
        fs::write(&image, b"opaque fixture image one")?;
        let term = json!({"chapter":chapter,"work":chapter,"source":"ハル","target":"小春","expected_target":null});
        glossary::change(&term, false).await?;
        let cache = runtime.cache_for(&image, "text")?;
        let mut neighbor = block("untouched");
        neighbor["edited"] = json!(true);
        neighbor["translation"] = json!("手工改过的那一句");
        let page = json!({"version":2,"width":100,"height":100,"blocks":[block("b1"),neighbor],"dialogues":[]});
        persistence::atomic_json(&cache, &page)?;
        let before = fs::read(&cache)?;
        let scan = runtime.glossary_scan_page(&image, "text", &Settings::default())?;
        assert_eq!(fs::read(&cache)?, before);
        assert_eq!(array(&scan["items"]).len(), 2);
        assert_eq!(
            scan["items"][0]["anchors"],
            json!([{"id":"b1","source":"ハルさんが来た","box":[4.,5.,20.,30.]}])
        );
        let mut req = scan["items"][0].clone();
        for key in ["work", "cache", "revision"] {
            req[key] = scan[key].clone();
        }
        req["image"] = json!(image);
        req["mode"] = json!("text");
        req["replacement"] = json!("小春来了。");
        for (key, value) in [
            ("source", json!("错")),
            ("translation", json!("错")),
            ("terms", json!([])),
            ("revision", json!("wrong")),
            ("work", json!(root)),
            ("mode", json!("vision")),
        ] {
            let mut wrong = req.clone();
            wrong[key] = value;
            assert!(runtime.glossary_apply(&wrong).await.is_err(), "{key}");
            assert_eq!(fs::read(&cache)?, before);
        }
        let mut rename = term.clone();
        rename["expected_target"] = term["target"].clone();
        rename["target"] = json!("春");
        glossary::change(&rename, false).await?;
        assert!(runtime.glossary_apply(&req).await.is_err());
        assert_eq!(fs::read(&cache)?, before);
        let mut undo = term.clone();
        undo["expected_target"] = json!("春");
        glossary::change(&undo, false).await?;

        // Different image bytes with a byte-identical OCR cache cannot reuse this preview.
        let other_image = chapter.join("other.png");
        fs::write(&other_image, b"second image")?;
        let other_cache = runtime.cache_for(&other_image, "text")?;
        fs::write(&other_cache, &before)?;
        let mut moved = req.clone();
        moved["image"] = json!(other_image);
        assert!(runtime.glossary_apply(&moved).await.is_err());
        assert_eq!(fs::read(&other_cache)?, before);
        // Replace the image pathname while this confirmed edit is queued behind
        // another writer. The digest must be rechecked after the await.
        let writer = runtime.cache_policy.lock_page(&cache).await?;
        let applying = runtime.glossary_apply(&req);
        tokio::pin!(applying);
        assert!(
            tokio::time::timeout(std::time::Duration::from_millis(50), &mut applying)
                .await
                .is_err()
        );
        fs::write(&image, b"image replaced during the wait")?;
        drop(writer);
        let error = applying.await.unwrap_err();
        assert!(error.is::<crate::store::persistence::PageRevisionChanged>());
        assert_eq!(fs::read(&cache)?, before);
        fs::write(&image, b"opaque fixture image one")?;

        let result = runtime.glossary_apply(&req).await?;
        assert_ne!(result["revision"], scan["revision"]);
        assert_eq!(result["page"]["blocks"][0]["edited"], true);
        assert_eq!(
            result["page"]["blocks"][0]["source"],
            page["blocks"][0]["source"]
        );
        assert_eq!(result["page"]["blocks"][1], neighbor);
        assert!(
            runtime.glossary_apply(&req).await.is_err(),
            "stale page revision"
        );
        assert_eq!(
            array(&runtime.glossary_scan_page(&image, "text", &Settings::default())?["items"])
                .len(),
            1
        );

        // A stable cache can be inspected without creating its canonical page.
        let mut reader = isolated_runtime(&root.join("other-reader"))?;
        reader.seed_root = Some(runtime.cache_root.clone());
        let legacy = reader.glossary_scan_page(&image, "text", &Settings::default())?;
        assert!(legacy["revision"].is_null() && legacy["note"].is_string());
        assert_eq!(legacy["items"][0]["block_id"], "untouched");
        assert!(!PathBuf::from(legacy["cache"].as_str().unwrap()).exists());
        Ok(())
    }
}
