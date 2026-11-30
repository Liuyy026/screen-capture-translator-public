//! Inspect a saved reader page. Acknowledgements are independent of the mutable
//! translation and OCR undo history, and name the exact evidence the reader saw.
use super::{
    PageRevisionChanged, Runtime, cache_source_digest, export_source, migrate_preserved_ids,
    read_page_image, review_ocr_bytes,
};
use crate::compat::{array, digest, keeps_original, truth};
use crate::page::mask::ocr_review;
use crate::store::persistence;
use crate::super_resolution::Settings;
use crate::translate::protocol;
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap},
    fs,
    io::ErrorKind,
    path::Path,
};

// Keep earlier evidence for a block ID so undo can reopen the exact review
// state even after the reader has acknowledged a newer, different version.
#[derive(Deserialize, Serialize)]
#[serde(untagged)]
enum Signatures {
    One(String), // existing sidecars
    Several(Vec<String>),
}

impl Signatures {
    fn contains(&self, signature: &str) -> bool {
        match self {
            Self::One(value) => value == signature,
            Self::Several(values) => values.iter().any(|value| value == signature),
        }
    }

    fn add(&mut self, signature: &str) {
        if self.contains(signature) {
            return;
        }
        match self {
            Self::One(previous) => {
                *self = Self::Several(vec![previous.clone(), signature.to_owned()])
            }
            Self::Several(values) => values.push(signature.to_owned()),
        }
    }
}

type Confirmations = BTreeMap<String, Signatures>;

/// A reconciled block can point back to an actual acknowledgment of the
/// same finding at its old coordinates. The alias and the OCR page publish
/// in a single rename. The separate reader-owned sidecar stays authoritative.
fn acknowledgement<'a>(
    confirmed: &Confirmations,
    block: &'a Value,
    id: &'a str,
    signature: &'a str,
) -> Option<(&'a str, &'a str)> {
    let accepted = |id, sig| confirmed.get(id).is_some_and(|known| known.contains(sig));
    if accepted(id, signature) {
        return Some((id, signature));
    }
    let alias = &block["ocr_refresh_confirmation"];
    let anchor = (
        alias["block_id"].as_str()?,
        alias["confirmed_signature"].as_str()?,
    );
    (alias["signature"] == signature && accepted(anchor.0, anchor.1)).then_some(anchor)
}

#[derive(Serialize)]
struct Item<'a> {
    block_id: &'a str,
    #[serde(skip)]
    block: &'a Value,
    #[serde(skip)]
    dialogue: Option<&'a Value>,
    source: &'a str,
    translation: &'a str,
    reasons: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    ocr_change: Option<&'a Value>,
    signature: String,
    confirmed: bool,
}

fn add(reasons: &mut Vec<String>, reason: &str) {
    if !reason.trim().is_empty() && !reasons.iter().any(|previous| previous == reason) {
        reasons.push(reason.to_owned());
    }
}

fn quality(row: &Value, translated: &Value) -> Vec<String> {
    let mut reasons = protocol::quality_warnings(&row["source"], translated);
    for warning in array(&row["quality_warnings"])
        .iter()
        .filter_map(Value::as_str)
    {
        add(&mut reasons, warning);
    }
    reasons
}

fn eligible(block: &Value) -> bool {
    !keeps_original(block)
        && !truth(&block["duplicate_of"])
        && (crate::page::layout::ocr_reconciliation::reason(block).is_some()
            || (block["overlay"] != "skip" && block["text_kind"] != "noise"))
}

fn block_reasons(block: &Value, has_whole_translation: bool) -> Vec<String> {
    let mut reasons = Vec::new();
    if let Some(reason) = crate::page::layout::ocr_reconciliation::reason(block) {
        add(&mut reasons, reason);
    }
    if ocr_review::suppressed(block) {
        add(&mut reasons, ocr_review::reason(block));
        return reasons;
    }
    let source = block["source"].as_str().unwrap_or("");
    let translated = block["translation"].as_str().unwrap_or("");
    if source.trim().is_empty() {
        add(&mut reasons, "日文识别为空，请核对原图。");
    }
    if let Some(suggestion) = block["vision_source"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != source.trim())
    {
        add(
            &mut reasons,
            &format!("视觉识别建议将日文改为「{suggestion}」，请核对原图。"),
        );
    }
    if truth(&block["source_translation_pending"]) {
        add(&mut reasons, "日文已补充，请核对当前译文或重新翻译。");
    }
    if let Some(error) = block["retranslation_error"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
    {
        add(&mut reasons, &format!("重译未完成，已保留旧译文。{error}"));
    }
    if let Some(error) = block["error"].as_str().filter(|s| !s.trim().is_empty()) {
        add(&mut reasons, error);
    }
    if !translated.trim().is_empty() {
        for reason in quality(block, &block["translation"]) {
            add(&mut reasons, &reason);
        }
    // Whole-only dialogue mappings legitimately contain empty per-box text.
    } else if !has_whole_translation
        && !source.trim().is_empty()
        && !truth(&block["error"])
        && !truth(&block["source_translation_pending"])
    {
        add(&mut reasons, "缺少中文译文。");
    }
    reasons
}

fn items<'a>(
    page: &'a Value,
    image_digest: &str,
    mode: &str,
    confirmed: &Confirmations,
) -> Vec<Item<'a>> {
    let blocks = array(&page["blocks"]);
    let mut group_by_block = HashMap::new();
    let by_id: HashMap<_, _> = blocks
        .iter()
        .filter_map(|b| Some((b["id"].as_str()?, b)))
        .collect();
    for group in array(&page["dialogues"])
        .iter()
        .filter(|g| g["translation_mode"] == "dialogue")
    {
        let mut members = array(&group["block_ids"])
            .iter()
            .filter_map(Value::as_str)
            .filter(|id| {
                by_id
                    .get(*id)
                    .is_some_and(|b| eligible(b) && !ocr_review::suppressed(b))
            });
        if let Some(first) = members.next() {
            group_by_block.insert(first, (group, true));
            for id in members {
                group_by_block.insert(id, (group, false));
            }
        }
    }
    let mut results = Vec::new();
    for block in blocks.iter().filter(|b| eligible(b)) {
        let id = block["id"].as_str().expect("validated block id");
        let group = group_by_block.get(id).copied();
        let mut reasons = block_reasons(block, group.is_some());
        let mut group_evidence = Value::Null;
        if let Some((dialogue, true)) = group {
            let warnings = quality(dialogue, &dialogue["full_translation"]);
            if !warnings.is_empty() {
                group_evidence = json!([
                    dialogue["source"],
                    dialogue["full_translation"],
                    dialogue["block_ids"]
                ]);
                let display_context = array(&dialogue["block_ids"]).len() > 1;
                for warning in warnings {
                    if display_context {
                        add(
                            &mut reasons,
                            &format!(
                                "整段译文「{}」：{warning}",
                                dialogue["full_translation"].as_str().unwrap_or("")
                            ),
                        );
                    } else {
                        add(&mut reasons, &warning);
                    }
                }
            }
        }
        if reasons.is_empty() {
            continue;
        }
        let source = block["source"].as_str().unwrap_or("");
        let translated = block["translation"].as_str().unwrap_or("");
        let signature = digest(
            &json!([
                1,
                image_digest,
                mode,
                id,
                block["box"],
                block["source_boxes"],
                block["ocr_review"]["code"],
                source,
                translated,
                reasons,
                group_evidence
            ]),
            false,
        );
        // Keep existing receipts valid for bubbles without OCR change evidence.
        let change = block
            .get("ocr_change")
            .filter(|_| crate::page::layout::ocr_reconciliation::reason(block).is_some());
        let signature = match change {
            Some(change) => digest(&json!([signature, change]), false),
            None => signature,
        };
        results.push(Item {
            block_id: id,
            block,
            dialogue: group.map(|(g, _)| g),
            source,
            translation: translated,
            reasons,
            ocr_change: change,
            confirmed: acknowledgement(confirmed, block, id, &signature).is_some(),
            signature,
        });
    }
    results
}

fn confirmations(cache: &Path) -> Result<Confirmations> {
    match fs::read(cache.with_extension("proofreading")) {
        Ok(bytes) => serde_json::from_slice(&bytes).context("校对确认记录无法解析"),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(BTreeMap::new()),
        Err(error) => Err(error).context("读取校对确认记录失败"),
    }
}

fn review_evidence(page: &mut Value, original: &[u8], cache: &Path) -> Result<Vec<String>> {
    let mut notes = Vec::new();
    if let Err(error) = review_ocr_bytes(page, original, cache) {
        // The saved OCR receipt is stale. Text-only checks remain possible,
        // but cached pixel findings cannot be attributed to this image.
        for block in page["blocks"].as_array_mut().expect("validated page") {
            block
                .as_object_mut()
                .expect("validated block")
                .remove("ocr_review");
        }
        notes.push(format!("仅核对了缓存文字，无法根据原图复核 OCR。{error}"));
    }
    if page["manual_ocr_partial_page"] == true {
        notes.push("本页仅核对已框选的文字，其他区域尚未识别。".into());
    }
    export_source::audit_for_read(page)?;
    // A derived page or manual edit may have invalidated a previous whole-dialogue mapping.
    if !array(&page["dialogues"]).is_empty() {
        crate::page::layout::structure::sync(page)?;
    }
    Ok(notes)
}

// A whole-dialogue warning can remain word-for-word identical under two
// different translations. Verify the full text and each remapped member.
fn same_dialogue(old: Option<&Value>, new: Option<&Value>, mapping: &HashMap<&str, &str>) -> bool {
    match (old, new) {
        (None, None) => true,
        (Some(a), Some(b)) => {
            let before = array(&a["block_ids"]);
            let after = array(&b["block_ids"]);
            a["source"] == b["source"]
                && a["full_translation"] == b["full_translation"]
                && before.len() == after.len()
                && before.iter().zip(after).all(|(x, y)| {
                    x.as_str()
                        .and_then(|id| mapping.get(id).copied())
                        .is_some_and(|id| y == id)
                })
        }
        _ => false,
    }
}

// This digest is embedded only for a translated one-to-one match whose old
// review was actually acknowledged. Explicit retries and edits can replace
// it. A subsequent automatic batch checks the evidence in its current block.
fn translation_evidence(block: &Value) -> String {
    digest(
        &json!([
            block["id"],
            block["source"],
            block["translation"],
            block["box"],
            block["source_boxes"],
            block["ocr_review"]["code"],
            block["ocr_change"],
            block["vision_source"],
            block["source_translation_pending"],
            block["retranslation_error"],
            block["error"],
            block["quality_warnings"],
            block["dialogue_translation"],
            block["dialogue_member_ids"]
        ]),
        false,
    )
}

const BATCH_PROTECTION: &str = "_koma_batch_confirmation";

pub(crate) fn refresh_confirmed_translation(block: &Value) -> bool {
    block["translation"]
        .as_str()
        .is_some_and(|s| !s.trim().is_empty())
        && block[BATCH_PROTECTION]
            .as_str()
            .or_else(|| block["ocr_refresh_confirmation"]["translation_evidence"].as_str())
            .is_some_and(|saved| saved == translation_evidence(block))
}

/// A direct chapter acknowledgment lives in the sidecar. Resolve it for the
/// batch that needs it, so confirming text never requires a new OCR revision.
pub(super) fn protect_batch(
    page: &mut Value,
    original: &[u8],
    cache: &Path,
    mode: &str,
) -> Result<bool> {
    let confirmed = confirmations(cache)?;
    if confirmed.is_empty() {
        return Ok(false);
    }
    let mut reviewed = page.clone();
    review_evidence(&mut reviewed, original, cache)?;
    let accepted: HashMap<_, _> = items(&reviewed, cache_source_digest(cache)?, mode, &confirmed)
        .into_iter()
        .filter(|i| i.confirmed && !i.translation.trim().is_empty())
        .map(|i| (i.block_id, translation_evidence(i.block)))
        .collect();
    let mut protected = false;
    for block in page["blocks"].as_array_mut().expect("validated page") {
        if !truth(&block["edited"])
            && !refresh_confirmed_translation(block)
            && let Some(signature) = block["id"].as_str().and_then(|id| accepted.get(id))
        {
            block[BATCH_PROTECTION] = json!(signature);
            protected = true;
        }
    }
    Ok(protected)
}

pub(super) fn persisted_batch(page: &Value) -> Value {
    let mut saved = page.clone();
    for block in saved["blocks"].as_array_mut().expect("validated page") {
        block
            .as_object_mut()
            .expect("validated block")
            .remove(BATCH_PROTECTION);
    }
    saved
}

pub(super) fn pending_changes(
    original: &[u8],
    cache: &Path,
    mode: &str,
    page: &mut Value,
) -> Result<usize> {
    let confirmed = confirmations(cache)?;
    review_evidence(page, original, cache)?;
    Ok(items(page, cache_source_digest(cache)?, mode, &confirmed)
        .iter()
        .filter(|item| !item.confirmed && item.ocr_change.is_some())
        .count())
}

/// Compute aliases from the very same evidence used by the chapter scanner.
/// Only one-to-one matches with unchanged findings inherit an acknowledgment.
/// A new warning, a new translation, or a changed/split OCR marker must be seen.
pub(super) fn carry_confirmations(
    original: &[u8],
    cache: &Path,
    mode: &str,
    previous: &Value,
    detected: &mut Value,
    matched: &[(String, String)],
) -> Result<usize> {
    let confirmed = confirmations(cache)?;
    let digest = cache_source_digest(cache)?;
    let mut fresh = detected.clone();
    review_evidence(&mut fresh, original, cache)?;
    let fresh_items = items(&fresh, digest, mode, &confirmed);
    let mut pending = fresh_items
        .iter()
        .filter(|i| !i.confirmed && i.ocr_change.is_some())
        .count();
    if confirmed.is_empty() || matched.is_empty() {
        return Ok(pending);
    }
    let fresh_items: HashMap<_, _> = fresh_items.into_iter().map(|i| (i.block_id, i)).collect();
    let mut prior = previous.clone();
    review_evidence(&mut prior, original, cache)?;
    let prior_items: HashMap<_, _> = items(&prior, digest, mode, &confirmed)
        .into_iter()
        .filter(|i| i.confirmed)
        .map(|i| (i.block_id, i))
        .collect();
    let new_indices: HashMap<_, _> = array(&detected["blocks"])
        .iter()
        .enumerate()
        .map(|(n, b)| (b["id"].as_str().expect("validated block").to_owned(), n))
        .collect();
    let mapping = matched
        .iter()
        .map(|(a, b)| (a.as_str(), b.as_str()))
        .collect();
    for (old_id, new_id) in matched {
        let (Some(before), Some(after)) = (
            prior_items.get(old_id.as_str()),
            fresh_items.get(new_id.as_str()),
        ) else {
            continue;
        };
        if before.reasons != after.reasons
            || before.translation != after.translation
            || !same_dialogue(before.dialogue, after.dialogue, &mapping)
            || before.block["ocr_review"]["code"] != after.block["ocr_review"]["code"]
            || before.ocr_change != after.ocr_change
        {
            continue;
        }
        let Some((anchor_id, anchor_signature)) =
            acknowledgement(&confirmed, before.block, old_id, &before.signature)
        else {
            continue;
        };
        let translated = !after.translation.trim().is_empty();
        // A direct sidecar signature already acknowledges the new evidence.
        // A batch will resolve it itself. Keep an existing durable receipt
        // when present so an identical repeated detection is byte-stable.
        if after.confirmed
            && (!translated || before.block.get("ocr_refresh_confirmation").is_none())
        {
            continue;
        }
        let target = &mut detected["blocks"][new_indices[new_id]];
        let mut receipt = json!({
            "signature":after.signature,"block_id":anchor_id,"confirmed_signature":anchor_signature
        });
        if translated {
            receipt["translation_evidence"] = json!(translation_evidence(target));
        }
        target["ocr_refresh_confirmation"] = receipt;
        if !after.confirmed && after.ocr_change.is_some() {
            pending -= 1;
        }
    }
    Ok(pending)
}

impl Runtime {
    fn proofread_snapshot(
        &self,
        image: &Path,
        mode: &str,
        settings: &Settings,
        original: &[u8],
        cache: &Path,
        confirmed: &Confirmations,
    ) -> Result<Value> {
        let Some((mut page, revision)) = self.proofread_record(original, cache, mode, settings)?
        else {
            return Ok(
                json!({"image":image,"mode":mode,"status":"missing","note":"当前流程没有可读取的页面缓存。",
                "revision":null,"items":[]}),
            );
        };
        // Match load_page on a private copy. The same original/legacy canvas
        // determines ink evidence and which members belong to a preserved bubble.
        let legacy_ids = crate::page::mask::preserved_bubbles::legacy_ids(&page);
        if !legacy_ids.is_empty()
            && let Err(error) = migrate_preserved_ids(&mut page, original, legacy_ids)
        {
            // Without bubble membership, a candidate could be inside an
            // explicitly preserved region. Leave it out until it can be verified.
            return Ok(
                json!({"image":image,"mode":mode,"status":"partial","revision":revision,
                "note":format!("无法核实旧版保留原图的范围，本页疑点尚未检查。{error}"),"items":[]}),
            );
        }
        let notes = review_evidence(&mut page, original, cache)?;
        let items = items(&page, cache_source_digest(cache)?, mode, confirmed);
        let status = if notes.is_empty() { "ready" } else { "partial" };
        Ok(
            json!({"image":image,"mode":mode,"status":status,"revision":revision,"note":notes.join(" "),"items":items}),
        )
    }

    pub fn proofread_page(&self, image: &Path, mode: &str, settings: &Settings) -> Value {
        let scan = || -> Result<Value> {
            let original = fs::read(image).context("读取漫画原图失败")?;
            let cache = self
                .cache_directory(mode)?
                .join(format!("{:x}.json", Sha256::digest(&original)));
            self.proofread_snapshot(
                image,
                mode,
                settings,
                &original,
                &cache,
                &confirmations(&cache)?,
            )
        };
        scan().unwrap_or_else(|error| {
            json!({"image":image,"mode":mode,"status":"error",
            "note":format!("{error:#}"),"revision":null,"items":[]})
        })
    }

    pub async fn confirm_proofread_item(
        &self,
        image: &Path,
        mode: &str,
        settings: &Settings,
        id: &str,
        signature: &str,
        expected_revision: Option<&str>,
    ) -> Result<Value> {
        let cache = self.cache_for(image, mode)?;
        let _activity = self.cache_policy.activity().await?;
        let _writer = self.cache_policy.lock_page(&cache).await?;
        // An unmaterialized vision page can inherit the text page. Hold both
        // in this order so a concurrent text edit cannot change its basis
        // between verification and acknowledgment. Text writers take one lock.
        let _derived_text = if mode == "vision" && !cache.try_exists()? {
            let text_cache = self
                .cache_root
                .join(cache.file_name().context("缺少缓存文件名")?);
            Some(self.cache_policy.lock_page(&text_cache).await?)
        } else {
            None
        };
        let original = read_page_image(image, &cache)?;
        let mut confirmed = confirmations(&cache)?;
        let mut page =
            self.proofread_snapshot(image, mode, settings, &original, &cache, &confirmed)?;
        ensure!(
            matches!(page["status"].as_str(), Some("ready" | "partial"))
                && expected_revision.is_none_or(|r| page["revision"] == r),
            PageRevisionChanged
        );
        let item = page["items"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|item| item["block_id"] == id && item["signature"] == signature)
            .ok_or(PageRevisionChanged)?;
        if item["confirmed"] != true {
            confirmed
                .entry(id.to_owned())
                .and_modify(|values| values.add(signature))
                .or_insert_with(|| Signatures::One(signature.to_owned()));
            persistence::atomic_json(&cache.with_extension("proofreading"), &json!(confirmed))?;
            item["confirmed"] = json!(true);
        }
        Ok(page)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn white_png(path: &Path, width: i32, height: i32) -> Result<()> {
        let image = crate::image::raster::blank(width, height, 255)?;
        ensure!(opencv::imgcodecs::imwrite(
            path.to_str().unwrap(),
            &image,
            &opencv::core::Vector::new()
        )?);
        Ok(())
    }

    #[tokio::test]
    async fn unopened_legacy_page_reproduces_reader_ink_and_preserved_bubble_evidence() -> Result<()>
    {
        let temp = tempfile::tempdir()?;
        let runtime = super::super::tests::isolated_runtime(temp.path())?;
        let image = temp.path().join("blank.png");
        white_png(&image, 100, 200)?;
        let cache = runtime.cache_for(&image, "text")?;
        let page = json!({"width":100,"height":200,
            "blocks":[
                {"id":"keep","box":[5,8,12,20],"source":"絵","translation":"","keep_original":true},
                {"id":"same-bubble","box":[15,8,24,20],"source":"丸","translation":""},
                {"id":"blank","box":[48,85,65,120],"source":"本当です","translation":"是真的"}],
            "overlay_regions":[{"overlay":"balloon","block_ids":["keep","same-bubble"],"points":[[3,4],[26,4],[26,24],[3,24]]}]
        });
        persistence::atomic_json(&cache, &page)?;
        let untouched = fs::read(&cache)?;
        let scan = runtime.proofread_page(&image, "text", &Settings::default());
        assert_eq!(fs::read(&cache)?, untouched);
        assert_eq!(scan["status"], "ready");
        assert_eq!(array(&scan["items"]).len(), 1);
        assert_eq!(scan["items"][0]["block_id"], "blank");
        let loaded = runtime.load_page(&image, &image, "text").await?;
        let blocks = &loaded["page"]["blocks"];
        assert!(blocks[1]["keep_original"] == true && ocr_review::suppressed(&blocks[2]));
        assert_eq!(
            scan["items"][0]["reasons"],
            json!([ocr_review::reason(&blocks[2])])
        );
        let current = runtime.proofread_page(&image, "text", &Settings::default());
        assert_eq!(current["items"], scan["items"]);
        assert_eq!(current["revision"], loaded["revision"]);
        Ok(())
    }

    #[tokio::test]
    async fn unreadable_legacy_canvas_reports_partial_and_omits_unverified_pixel_evidence()
    -> Result<()> {
        let temp = tempfile::tempdir()?;
        let runtime = super::super::tests::isolated_runtime(temp.path())?;
        let image = temp.path().join("original.png");
        white_png(&image, 12, 30)?;
        let cache = runtime.cache_for(&image, "text")?;
        let mut page = json!({"width":100,"height":200,"blocks":[
            {"id":"1","box":[5,8,20,25],"source":"猫","translation":"小猫","ocr_review":{"status":"suspect","reason":"过期证据"}},
            {"id":"2","box":[25,8,50,25],"source":"行かない","translation":"去"}]});
        persistence::atomic_json(&cache, &page)?;
        let before = fs::read(&cache)?;
        let scan = runtime.proofread_page(&image, "text", &Settings::default());
        assert_eq!(scan["status"], "partial");
        assert_eq!(array(&scan["items"]).len(), 1);
        assert_eq!(scan["items"][0]["block_id"], "2");
        assert!(scan["note"].as_str().unwrap().contains("原图"));
        let signature = scan["items"][0]["signature"].as_str().unwrap();
        assert_eq!(
            runtime
                .confirm_proofread_item(&image, "text", &Settings::default(), "2", signature, None)
                .await?["items"][0]["confirmed"],
            true
        );
        assert_eq!(fs::read(&cache)?, before);
        page["blocks"][0]["keep_original"] = json!(true);
        persistence::atomic_json(&cache, &page)?;
        let preserved = runtime.proofread_page(&image, "text", &Settings::default());
        assert_eq!(preserved["status"], "partial");
        assert_eq!(preserved["items"], json!([]));
        assert!(preserved["note"].as_str().unwrap().contains("保留原图"));
        Ok(())
    }

    #[test]
    fn lists_actionable_language_and_ocr_evidence_once_per_block() {
        let page = json!({"blocks":[
            {"id":"a","source":"より危険はない","translation":"安全","quality_warnings":["原文含否定标记，但译文未检测到对应否定词"]},
            {"id":"b","source":"水","translation":"水杯","vision_source":"水色","source_translation_pending":true,"retranslation_error":"断开"},
            {"id":"c","source":"網点","translation":"","ocr_review":{"status":"suspect","reason":"疑似网点"}},
            {"id":"normal","source":"明日","translation":"明天"},
            {"id":"keep","source":"危険はない","translation":"危险","keep_original":true},
            {"id":"skip","source":"まだ","translation":"","overlay":"skip"},
            {"id":"noise","source":"…","translation":"","text_kind":"noise"},
            {"id":"duplicate","source":"まだ","translation":"","duplicate_of":"a"},
            {"id":"corrected","source":"猫","translation":"小猫","edited":true,"ocr_review":{"status":"suspect"}}
        ]});
        let rows = items(&page, "source digest", "text", &BTreeMap::new());
        assert_eq!(
            rows.iter().map(|i| i.block_id).collect::<Vec<_>>(),
            ["a", "b", "c"]
        );
        assert_eq!(rows[0].reasons.len(), 2);
        assert_eq!(rows[1].reasons.len(), 3);
        assert_eq!(rows[2].reasons, ["疑似网点"]);
        assert!(rows[0].reasons.iter().any(|s| s.contains("否定")));
        assert!(rows[0].reasons.iter().any(|s| s.contains("比较")));
    }

    #[tokio::test]
    async fn scans_seeds_and_derived_aliases_without_materializing_and_reports_errors() -> Result<()>
    {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut runtime = super::super::tests::isolated_runtime(root)?;
        let seed = root.join("stable");
        fs::create_dir(&seed)?;
        runtime.seed_root = Some(seed.clone());
        let image = root.join("image1.png");
        let alias = root.join("image2.png");
        white_png(&image, 100, 200)?;
        fs::copy(&image, &alias)?;
        let settings = Settings::default();
        let text = runtime.cache_for(&image, "text")?;
        let vision = runtime.cache_for(&image, "vision")?;
        let stable = seed.join(text.file_name().unwrap());
        let scan = |image: &Path, mode| runtime.proofread_page(image, mode, &settings);
        assert_eq!(scan(&image, "text")["status"], "missing");
        assert_eq!(scan(&root.join("absent.png"), "text")["status"], "error");
        let page = json!({"width":100,"height":200,"blocks":[
            {"id":"1","source":"やらない","translation":"做","edited":true},
            {"id":"2","source":"春","translation":"春天","edited":false}]});
        persistence::atomic_json(&stable, &page)?;
        let old = fs::read(&stable)?;
        let text_page = scan(&image, "text");
        assert_eq!(text_page["status"], "ready");
        assert!(text_page["revision"].is_null());
        assert_eq!(text_page["items"].as_array().unwrap().len(), 1);
        let vision_page = scan(&alias, "vision");
        assert_eq!(vision_page["items"].as_array().unwrap().len(), 2);
        assert_ne!(
            text_page["items"][0]["signature"],
            vision_page["items"][0]["signature"]
        );
        assert!(!text.exists() && !vision.exists() && !vision.parent().unwrap().exists());
        let signature = text_page["items"][0]["signature"].as_str().unwrap();
        assert!(
            runtime
                .confirm_proofread_item(&image, "vision", &settings, "1", signature, None)
                .await
                .is_err()
        );
        runtime
            .confirm_proofread_item(&alias, "text", &settings, "1", signature, None)
            .await?;
        assert_eq!(scan(&image, "text")["items"][0]["confirmed"], true);
        assert_eq!(scan(&image, "vision")["items"][0]["confirmed"], false);
        assert!(!text.exists() && !vision.exists());
        assert_eq!(fs::read(&stable)?, old);
        fs::write(&text, b"{bad page")?;
        assert_eq!(scan(&image, "text")["status"], "error");
        assert_eq!(scan(&image, "vision")["status"], "error");
        assert_eq!(fs::read(&text)?, b"{bad page");
        Ok(())
    }

    #[tokio::test]
    async fn confirmations_survive_restart_and_parallel_updates_and_expire_with_evidence()
    -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let runtime = super::super::tests::isolated_runtime(root)?;
        let image = root.join("first.png");
        white_png(&image, 100, 200)?;
        let cache = runtime.cache_for(&image, "text")?;
        let mut page = json!({"width":100,"height":200,"blocks":[
            {"id":"a","box":[0,0,10,10],"source":"許せない","translation":"原谅","ocr_confirmed":true},
            {"id":"b","box":[0,10,10,20],"source":"何","translation":"","error":"断开","ocr_confirmed":true}]});
        persistence::atomic_json(&cache, &page)?;
        let before = fs::read(&cache)?;
        let settings = Settings::default();
        let scan = runtime.proofread_page(&image, "text", &settings);
        let revision = format!("{:x}", Sha256::digest(&before));
        assert_eq!(scan["revision"], revision);
        let sa = scan["items"][0]["signature"].as_str().unwrap();
        let sb = scan["items"][1]["signature"].as_str().unwrap();
        let (a, b) = tokio::join!(
            runtime.confirm_proofread_item(&image, "text", &settings, "a", sa, Some(&revision)),
            runtime.confirm_proofread_item(&image, "text", &settings, "b", sb, Some(&revision))
        );
        a?;
        b?;
        assert_eq!(fs::read(&cache)?, before);
        drop(runtime);
        let runtime = super::super::tests::isolated_runtime(root)?;
        assert!(
            array(&runtime.proofread_page(&image, "text", &settings)["items"])
                .iter()
                .all(|i| i["confirmed"] == true)
        );
        let mut changed = page.clone();
        changed["blocks"][0]["translation"] = json!("原谅他");
        persistence::atomic_json(&cache, &changed)?;
        let fresh = runtime.proofread_page(&image, "text", &settings);
        assert_eq!(fresh["items"][0]["confirmed"], false);
        assert_eq!(fresh["items"][1]["confirmed"], true);
        assert!(
            runtime
                .confirm_proofread_item(&image, "text", &settings, "a", sa, None)
                .await
                .unwrap_err()
                .is::<PageRevisionChanged>()
        );
        assert!(
            runtime
                .confirm_proofread_item(&image, "text", &settings, "b", sb, Some(&revision))
                .await
                .unwrap_err()
                .is::<PageRevisionChanged>()
        );
        page["blocks"][0]["source"] = json!("任せない");
        page["blocks"][1]["error"] = json!("超时");
        persistence::atomic_json(&cache, &page)?;
        assert!(
            array(&runtime.proofread_page(&image, "text", &settings)["items"])
                .iter()
                .all(|i| i["confirmed"] == false)
        );
        Ok(())
    }

    #[tokio::test]
    async fn derived_confirmation_waits_for_text_edit_and_rejects_its_stale_signature() -> Result<()>
    {
        use tokio::time::{Duration, timeout};
        let temp = tempfile::tempdir()?;
        let runtime = super::super::tests::isolated_runtime(temp.path())?;
        let image = temp.path().join("page.png");
        white_png(&image, 10, 10)?;
        let text = runtime.cache_for(&image, "text")?;
        let vision = runtime.cache_for(&image, "vision")?;
        let settings = Settings::default();
        let mut page = json!({"width":10,"height":10,"blocks":[{"id":"a","source":"許せない","translation":"原谅","edited":true}]});
        persistence::atomic_json(&text, &page)?;
        let signature =
            runtime.proofread_page(&image, "vision", &settings)["items"][0]["signature"]
                .as_str()
                .unwrap()
                .to_owned();
        let _activity = runtime.cache_policy.activity().await?;
        let text_writer = runtime.cache_policy.lock_page(&text).await?;
        let confirm =
            runtime.confirm_proofread_item(&image, "vision", &settings, "a", &signature, None);
        tokio::pin!(confirm);
        assert!(
            timeout(Duration::from_millis(60), &mut confirm)
                .await
                .is_err()
        );
        page["blocks"][0]["translation"] = json!("饶恕");
        persistence::atomic_json(&text, &page)?;
        drop(text_writer);
        assert!(
            timeout(Duration::from_secs(2), confirm)
                .await?
                .unwrap_err()
                .is::<PageRevisionChanged>()
        );
        assert!(!vision.exists() && !vision.with_extension("proofreading").exists());
        Ok(())
    }

    #[tokio::test]
    async fn whole_dialogue_with_empty_mappings_is_reviewed_once_with_context() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let runtime = super::super::tests::isolated_runtime(root)?;
        let image = root.join("page.png");
        white_png(&image, 100, 200)?;
        let cache = runtime.cache_for(&image, "text")?;
        let mut page = json!({"width":100,"height":200,"blocks":[
            {"id":"1","source":"そこには","translation":""},
            {"id":"2","source":"いません","translation":"","quality_warnings":["原文含否定标记，但译文未检测到对应否定词"]}],
            "dialogues":[{"id":"d1","source":"そこには\nいません","block_ids":["1","2"],
                "full_translation":"在那里","mapping":{"1":"","2":""},"mapping_status":"whole_only"}]});
        let settings = Settings::default();
        persistence::atomic_json(&cache, &page)?;
        let result = runtime.proofread_page(&image, "text", &settings);
        assert_eq!(result["items"].as_array().unwrap().len(), 1);
        assert_eq!(result["items"][0]["block_id"], "1");
        assert!(
            result["items"][0]["reasons"][0]
                .as_str()
                .unwrap()
                .contains("在那里")
        );
        page["dialogues"][0]["full_translation"] = json!("不在那里");
        persistence::atomic_json(&cache, &page)?;
        assert_eq!(
            runtime.proofread_page(&image, "text", &settings)["items"],
            json!([])
        );
        Ok(())
    }
}
