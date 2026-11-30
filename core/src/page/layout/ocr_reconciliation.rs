//! Reconcile a fresh detection with a saved OCR page of the same verified image.
use crate::compat::{array, keeps_original, truth, valid_box};
use crate::store::persistence;
use crate::page::layout::structure;
use anyhow::{Context, Result, ensure};
use serde_json::{Map, Value, json};
use std::collections::{BTreeSet, HashMap, HashSet};
use unicode_normalization::UnicodeNormalization;

type Rect = [f64; 4];

pub fn reason(block: &Value) -> Option<&'static str> {
    Some(match block["ocr_change"]["kind"].as_str()? {
        "added" => "重新识别新增了文字框，请核对原文和译文。",
        "split" => "重新识别将原文字框拆成了多个框，请核对各框的原文和译文。",
        "merged" => "重新识别将多个旧框合并为一个框，请核对整句原文和译文。",
        "changed" => "重新识别后原文有变化，请根据原图核对译文。",
        "ambiguous" => "重新识别后文字框的位置或对应关系不明确，请核对原图和译文。",
        _ => return None,
    })
}

// Canonical Unicode equivalents and CJK line wrapping do not change the words.
// Keep punctuation, digits, and word boundaries in alphabetic scripts intact.
fn source(block: &Value) -> Option<String> {
    fn word(c: char) -> bool {
        c.is_alphanumeric()
            && !matches!(c as u32,
            0x2e80..=0x9fff | 0xf900..=0xfaff | 0xff66..=0xff9f | 0x20000..=0x323af)
    }
    let mut result = String::new();
    let mut gap = false;
    let mut last_word = false;
    for c in block["source"].as_str()?.nfc() {
        if c.is_whitespace() {
            gap = true;
        } else {
            if gap && last_word && word(c) {
                result.push(' ');
            }
            result.push(c);
            last_word = word(c);
            gap = false;
        }
    }
    (!result.is_empty()).then_some(result)
}

fn scaled([l, t, r, b]: Rect, [x, y]: [f64; 2]) -> Rect {
    [l * x, t * y, r * x, b * y]
}
fn area([l, t, r, b]: Rect) -> f64 {
    (r - l) * (b - t)
}
fn overlap(a: Rect, b: Rect) -> f64 {
    (a[2].min(b[2]) - a[0].max(b[0])).max(0.) * (a[3].min(b[3]) - a[1].max(b[1])).max(0.)
}
fn enclosing(a: Rect, b: Rect) -> Rect {
    [
        a[0].min(b[0]),
        a[1].min(b[1]),
        a[2].max(b[2]),
        a[3].max(b[3]),
    ]
}
fn canvas(page: &Value) -> [f64; 2] {
    [
        page["width"].as_f64().unwrap(),
        page["height"].as_f64().unwrap(),
    ]
}
fn bounds(value: &Value, [w, h]: [f64; 2]) -> Option<Rect> {
    valid_box(value).filter(|[l, t, r, b]| *l >= 0. && *t >= 0. && *r <= w && *b <= h)
}

fn copy_fields(from: &Value, to: &mut Value, keys: &[&str]) {
    for &key in keys {
        if let Some(value) = from.get(key) {
            to[key] = value.clone();
        }
    }
}
fn scaled_value(value: &Value, scale: [f64; 2]) -> Result<Value> {
    let rect = valid_box(value).context("旧版页面保存的选区坐标无效")?;
    Ok(if scale == [1., 1.] {
        value.clone()
    } else {
        json!(scaled(rect, scale))
    })
}

fn carry_block(old: &Value, new: &mut Value, scale: [f64; 2]) -> Result<()> {
    copy_fields(
        old,
        new,
        &[
            "ocr_confirmed",
            "vision_source",
            "source_translation_pending",
            "retranslation_error",
            "quality_warnings",
            "glossary_verbatim",
            "translation_config_override",
            "ocr_change",
            "dialogue_group",
            "text_kind_override",
        ],
    );
    for key in ["translation", "error"] {
        if old[key].is_string() {
            new[key] = old[key].clone();
        }
    }
    if old["edited"].is_boolean() {
        new["edited"] = old["edited"].clone();
    }
    // Manual crop geometry authorizes erasure only on the explicitly selected pixels.
    for key in ["source_boxes", "manual_ocr_boxes"] {
        if let Some(boxes) = old.get(key).filter(|v| !v.is_null()) {
            let boxes = boxes.as_array().context("旧版页面保存的选区列表无效")?;
            new[key] = Value::Array(
                boxes
                    .iter()
                    .map(|v| scaled_value(v, scale))
                    .collect::<Result<_>>()?,
            );
        }
    }
    let anchor = old
        .get("typography_anchor")
        .filter(|v| !v.is_null())
        .unwrap_or(&old["box"]);
    let anchor_id = old["typography_anchor_id"]
        .as_str()
        .unwrap_or_else(|| old["id"].as_str().unwrap());
    if new["id"] != anchor_id
        || old.get("typography_anchor").is_some()
        || valid_box(anchor).map(|r| scaled(r, scale)) != valid_box(&new["box"])
    {
        new["typography_anchor"] = scaled_value(anchor, scale)?;
    }
    if new["id"] != anchor_id {
        new["typography_anchor_id"] = json!(anchor_id);
    }
    Ok(())
}

struct Bubble {
    members: BTreeSet<usize>,
    bounds: Option<Rect>,
}

fn carry_originals(
    previous: &Value,
    detected: &mut Value,
    scale: [f64; 2],
    near: &[Vec<usize>],
    matched: &[Option<usize>],
) -> Result<()> {
    let old = array(&previous["blocks"]);
    let old_by_id: HashMap<_, _> = old
        .iter()
        .enumerate()
        .map(|(i, b)| (b["id"].as_str().unwrap(), i))
        .collect();
    let mut assigned = HashSet::new();
    let mut groups = vec![];
    for group in array(&previous["preserved_bubbles"]) {
        let members: BTreeSet<_> = array(&group["block_ids"])
            .iter()
            .filter_map(|id| old_by_id.get(id.as_str()?))
            .copied()
            .collect();
        assigned.extend(members.iter().copied());
        groups.push(Bubble {
            members,
            bounds: valid_box(&group["bounds"]),
        });
    }
    for (i, b) in old
        .iter()
        .enumerate()
        .filter(|(i, b)| keeps_original(b) && !assigned.contains(i))
    {
        groups.push(Bubble {
            members: BTreeSet::from([i]),
            bounds: valid_box(&b["box"]),
        });
    }
    if groups.is_empty() {
        return Ok(());
    }
    let size = canvas(detected);
    let mut mapped: Vec<Bubble> = vec![];
    for group in groups {
        let rect = group.bounds.or_else(|| {
            group
                .members
                .iter()
                .filter_map(|i| valid_box(&old[*i]["box"]))
                .reduce(enclosing)
        });
        let Some(rect) = rect else {
            ensure!(group.members.is_empty(), "无法核实旧版保留原图的坐标");
            continue;
        };
        let rect = scaled(rect, scale);
        let members = array(&detected["blocks"])
            .iter()
            .enumerate()
            .filter(|(i, b)| {
                if let Some(old) = matched[*i] {
                    return group.members.contains(&old);
                }
                near[*i].iter().any(|old| group.members.contains(old))
                    || (near[*i].is_empty()
                        && bounds(&b["box"], size)
                            .is_some_and(|b| overlap(rect, b) >= 0.95 * area(b)))
            })
            .map(|(i, _)| i)
            .collect();
        let mut bubble = Bubble {
            members,
            bounds: Some(rect),
        };
        // If a merged detection spans two kept balloons, a later restore must
        // be able to clear their linked membership in a single operation.
        mapped.retain(|previous| {
            if bubble.members.is_disjoint(&previous.members) {
                return true;
            }
            bubble.members.extend(&previous.members);
            bubble.bounds = Some(enclosing(bubble.bounds.unwrap(), previous.bounds.unwrap()));
            false
        });
        mapped.push(bubble);
    }
    let mut saved = vec![];
    for group in mapped {
        let mut ids = vec![];
        for i in group.members {
            detected["blocks"][i]["keep_original"] = json!(true);
            ids.push(detected["blocks"][i]["id"].clone());
        }
        let [l, t, r, b] = group.bounds.unwrap();
        saved.push(json!({"block_ids":ids,"bounds":[l.floor() as i64,t.floor() as i64,r.ceil() as i64,b.ceil() as i64]}));
    }
    detected["preserved_bubbles"] = json!(saved);
    Ok(())
}

fn carry_dialogues(old: &Value, new: &mut Value, pairs: &HashMap<&str, &str>) {
    let remap = |ids: &Value| -> Option<Vec<String>> {
        ids.as_array()?
            .iter()
            .map(|id| Some(pairs.get(id.as_str()?)?.to_string()))
            .collect()
    };
    let Some(dialogues) = new["dialogues"].as_array_mut() else {
        return;
    };
    for prior in array(&old["dialogues"]) {
        if prior["translation_mode"] != "dialogue"
            || prior["full_translation"]
                .as_str()
                .is_none_or(|s| s.trim().is_empty())
            || truth(&prior["translation_error"])
        {
            continue;
        }
        let (Some(members), Some(sources), Some(mapping)) = (
            remap(&prior["block_ids"]),
            remap(prior.get("source_block_ids").unwrap_or(&prior["block_ids"])),
            prior["mapping"].as_object(),
        ) else {
            continue;
        };
        let remapped: Option<Map<_, _>> = mapping
            .iter()
            .map(|(id, text)| Some((pairs.get(id.as_str())?.to_string(), text.clone())))
            .collect();
        let Some(remapped) = remapped.filter(|m| {
            !m.is_empty() && m.len() == sources.len() && sources.iter().all(|id| m.contains_key(id))
        }) else {
            continue;
        };
        let members = json!(members);
        let sources = json!(sources);
        if let Some(group) = dialogues.iter_mut().find(|d| {
            d["block_ids"] == members
                && d.get("source_block_ids").unwrap_or(&d["block_ids"]) == &sources
        }) {
            copy_fields(
                prior,
                group,
                &[
                    "full_translation",
                    "translation_error",
                    "mapping_status",
                    "translation_config",
                    "quality_warnings",
                    "glossary_verbatim",
                ],
            );
            group["mapping"] = Value::Object(remapped);
        }
    }
}

fn rebind_configs(old: &Value, new: &mut Value) {
    let old_ocr = structure::ocr_signature(old);
    let new_ocr = structure::ocr_signature(new);
    let new_structure = new["structure"]["signature"].clone();
    let update = |config: &mut Value| {
        // An intentionally stale or unknown override must still request translation.
        if config["ocr"] != old_ocr {
            return;
        }
        config["ocr"] = json!(new_ocr);
        if config["structure"].is_string()
            && config["structure"] == old["structure"]["signature"]
            && new_structure.is_string()
        {
            config["structure"] = new_structure.clone();
        }
    };
    if let Some(config) = new.get_mut("translation_config") {
        update(config);
    }
    for (rows, key) in [
        ("blocks", "translation_config_override"),
        ("dialogues", "translation_config"),
    ] {
        if let Some(rows) = new[rows].as_array_mut() {
            for row in rows {
                if let Some(config) = row.get_mut(key) {
                    update(config);
                }
            }
        }
    }
}

/// Return old/new IDs only for unambiguous, mutual position-and-text matches. The caller
/// may use them to compare proofreading evidence before migrating an acknowledgement.
pub fn reconcile(previous: &Value, detected: &mut Value) -> Result<Vec<(String, String)>> {
    persistence::validate_page(previous)?;
    persistence::validate_page(detected)?;
    // Some legacy caches persist only the whole-dialogue text and its mapping.
    // Derive the same active dialogue state the reader sees before collecting evidence.
    let mut synced;
    let previous = if array(&previous["dialogues"])
        .iter()
        .any(|d| truth(&d["full_translation"]))
    {
        synced = previous.clone();
        structure::sync(&mut synced)?;
        &synced
    } else {
        previous
    };
    let (old_size, new_size) = (canvas(previous), canvas(detected));
    let scale = [new_size[0] / old_size[0], new_size[1] / old_size[1]];
    let old = array(&previous["blocks"]);
    let new = array(&detected["blocks"]);
    let old_bounds: Vec<_> = old
        .iter()
        .map(|b| bounds(&b["box"], old_size).map(|r| scaled(r, scale)))
        .collect();
    let new_bounds: Vec<_> = new.iter().map(|b| bounds(&b["box"], new_size)).collect();
    let mut predecessors = vec![vec![]; new.len()];
    let mut successors = vec![vec![]; old.len()];
    for (j, b) in new_bounds.iter().enumerate() {
        let Some(b) = *b else {
            continue;
        };
        for (i, a) in old_bounds.iter().enumerate() {
            let Some(a) = *a else {
                continue;
            };
            // Smaller-box coverage detects a split even where the small fragment
            // hardly changes the IoU of the larger, text-identical fragment.
            if overlap(a, b) >= 0.35 * area(a).min(area(b)) {
                predecessors[j].push(i);
                successors[i].push(j);
            }
        }
    }
    // Intersecting neighbours still identify individual rows when the entire
    // overlap component is reproduced and every text/position pair is unique.
    let old_text: Vec<_> = old.iter().map(source).collect();
    let new_text: Vec<_> = new.iter().map(source).collect();
    let same_text = |i: usize, j: usize| old_text[i].is_some() && old_text[i] == new_text[j];
    let exact = |i: usize, j: usize| {
        same_text(i, j)
            && old_bounds[i]
                .zip(new_bounds[j])
                .is_some_and(|(a, b)| a.iter().zip(b).all(|(x, y)| (x - y).abs() <= 1e-6))
    };
    fn only(mut matches: impl Iterator<Item = usize>) -> Option<usize> {
        let first = matches.next()?;
        matches.next().is_none().then_some(first)
    }
    let old_exact: Vec<_> = successors
        .iter()
        .enumerate()
        .map(|(i, near)| only(near.iter().copied().filter(|&j| exact(i, j))))
        .collect();
    let new_exact: Vec<_> = predecessors
        .iter()
        .enumerate()
        .map(|(j, near)| only(near.iter().copied().filter(|&i| exact(i, j))))
        .collect();
    let mut intact = new_exact.clone();
    let mut changed = vec![];
    for (j, near) in predecessors.iter().enumerate() {
        if new_exact[j].is_none()
            || near
                .iter()
                .any(|&i| old_exact[i].is_none_or(|s| new_exact[s] != Some(i)))
        {
            intact[j] = None;
            changed.push(j);
        }
    }
    // Propagate a split, merge or missing neighbour across this component only.
    let mut visited_old = vec![false; old.len()];
    while let Some(j) = changed.pop() {
        for &i in &predecessors[j] {
            if std::mem::replace(&mut visited_old[i], true) {
                continue;
            }
            for &neighbor in &successors[i] {
                if intact[neighbor].take().is_some() {
                    changed.push(neighbor);
                }
            }
        }
    }
    // Completely coincident duplicates can share the previous comparison as a group.
    // They never receive an active translation or an ID mapping by this route.
    let only_coincident: Vec<_> = successors
        .iter()
        .enumerate()
        .map(|(i, near)| near.iter().all(|&j| exact(i, j)))
        .collect();
    let duplicate_evidence: Vec<_> = predecessors
        .iter()
        .enumerate()
        .map(|(j, near)| {
            let &first = near.first()?;
            (near.len() > 1
                && reason(&old[first]).is_some()
                && near.iter().all(|&i| {
                    old[i]["ocr_change"] == old[first]["ocr_change"]
                        && !truth(&old[i]["translation"])
                        && exact(i, j)
                        && successors[i].len() == near.len()
                        && only_coincident[i]
                }))
            .then_some(first)
        })
        .collect();
    let mut pairs = vec![];
    let mut matched = vec![None; new.len()];
    let mut manual_structure = false;
    for (j, candidates) in predecessors.iter().enumerate() {
        let block = &mut detected["blocks"][j];
        let local_match = if let &[i] = candidates.as_slice()
            && successors[i].len() == 1
        {
            let (a, b) = (old_bounds[i].unwrap(), new_bounds[j].unwrap());
            let intersection = overlap(a, b);
            (intersection / (area(a) + area(b) - intersection) >= 0.6).then_some(i)
        } else {
            None
        };
        if let Some(i) = local_match.filter(|&i| same_text(i, j)).or(intact[j]) {
            manual_structure |=
                truth(&old[i]["dialogue_group"]) || truth(&old[i]["text_kind_override"]);
            carry_block(&old[i], block, scale)?;
            matched[j] = Some(i);
            pairs.push((
                old[i]["id"].as_str().unwrap().to_owned(),
                block["id"].as_str().unwrap().to_owned(),
            ));
            continue;
        }
        let kind = match candidates.as_slice() {
            [] if new_bounds[j].is_none() => "ambiguous",
            [] => "added",
            [_] if local_match.is_some() => "changed",
            &[i] if successors[i].len() == 1 => "ambiguous",
            &[i] if successors[i].iter().all(|&s| predecessors[s].len() == 1) => "split",
            [_] => "ambiguous",
            many if many.iter().all(|&i| successors[i].len() == 1) => "merged",
            _ => "ambiguous",
        };
        if let Some(first) = duplicate_evidence[j] {
            block["ocr_change"] = old[first]["ocr_change"].clone();
            continue;
        }
        let evidence: Vec<_> = candidates
            .iter()
            .map(|&i| {
                let b = &old[i];
                let mut e =
                    json!({"id":b["id"].as_str().unwrap(), "source":b["source"].as_str().unwrap_or(""), "translation":b["translation"].as_str().unwrap_or("")});
                if truth(&b["dialogue_translation_complete"]) && let Some(full) = b["dialogue_translation"].as_str().filter(|s| !s.trim().is_empty()) {
                    e["dialogue_translation"] = json!(full);
                }
                e
            })
            .collect();
        block["ocr_change"] = json!({"kind":kind,"previous":evidence});
    }
    carry_originals(previous, detected, scale, &predecessors, &matched)?;
    if manual_structure {
        structure::ensure(detected, None)?;
    }
    let id_map = pairs
        .iter()
        .map(|(a, b)| (a.as_str(), b.as_str()))
        .collect();
    carry_dialogues(previous, detected, &id_map);
    if detected["dialogues"].is_array() {
        structure::sync(detected)?;
    }
    if !pairs.is_empty() {
        copy_fields(previous, detected, &["model", "translation_config"]);
        rebind_configs(previous, detected);
    }
    if previous["cache_retention"]["kind"] == "manual"
        || !array(&detected["preserved_bubbles"]).is_empty()
        || array(&detected["blocks"]).iter().any(|b| {
            truth(&b["edited"])
                || truth(&b["ocr_confirmed"])
                || (previous["cache_retention"]["kind"] != "automatic" && truth(&b["translation"]))
        })
    {
        crate::store::translation_cache::mark_manual(detected);
    }
    Ok(pairs)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn block(id: &str, bounds: [i32; 4], source: &str, translation: &str) -> Value {
        json!({"id":id,"box":bounds,"source":source,"translation":translation,"edited":false,"error":""})
    }
    fn page(rows: Vec<Value>) -> Value {
        json!({"width":100,"height":100,"blocks":rows})
    }

    #[test]
    fn reused_ids_and_repeated_words_follow_only_their_position() -> Result<()> {
        let mut old = page(vec![
            block("1", [10, 10, 20, 30], "そ う", "是啊"),
            block("2", [65, 10, 80, 30], "そう", "没错"),
        ]);
        old["blocks"][0]["edited"] = json!(true);
        old["blocks"][0]["manual_ocr_boxes"] = json!([[10, 10, 20, 30]]);
        old["blocks"][0]["source_boxes"] = json!([[10, 10, 20, 30]]);
        old["blocks"][0]["ocr_confirmed"] = json!(true);
        old["blocks"][1]["quality_warnings"] = json!(["上次的疑点"]);
        let mut detected = page(vec![
            block("1", [32, 5, 40, 15], "そう", ""),
            block("2", [5, 5, 11, 15], "そ\nう", ""),
            block("3", [25, 35, 40, 48], "そう", ""),
        ]);
        detected["width"] = json!(50);
        detected["height"] = json!(50);
        let pairs = reconcile(&old, &mut detected)?;
        assert_eq!(pairs, [("2".into(), "1".into()), ("1".into(), "2".into())]);
        let b = &detected["blocks"];
        assert_eq!(
            (&b[0]["translation"], &b[1]["translation"]),
            (&json!("没错"), &json!("是啊"))
        );
        assert_eq!(
            b[0]["quality_warnings"],
            old["blocks"][1]["quality_warnings"]
        );
        assert_eq!(b[0]["edited"], false);
        assert_eq!(b[1]["edited"], true);
        assert_eq!(b[1]["ocr_confirmed"], true);
        assert_eq!(b[1]["manual_ocr_boxes"], json!([[5., 5., 10., 15.]]));
        assert_eq!(b[1]["source_boxes"], b[1]["manual_ocr_boxes"]);
        assert_eq!(b[1]["typography_anchor_id"], "1");
        assert_eq!(b[1]["typography_anchor"], json!([5., 5., 10., 15.]));
        assert_eq!(b[2]["ocr_change"]["kind"], "added");
        assert_eq!(b[2]["translation"], "");
        assert_eq!(detected["cache_retention"]["kind"], "manual");
        Ok(())
    }

    #[test]
    fn split_merge_and_ambiguous_regions_never_lend_an_active_translation() -> Result<()> {
        let old = page(vec![
            block("1", [0, 0, 40, 20], "はい", "好"),
            block("2", [50, 0, 60, 20], "明", "明天"),
            block("3", [60, 0, 70, 20], "日", "日子"),
            block("4", [0, 40, 20, 60], "え", "诶"),
            block("5", [10, 40, 30, 60], "え", "嗯"),
        ]);
        let template = page(vec![
            block("1", [0, 0, 35, 20], "はい", ""),
            block("9", [36, 0, 40, 20], "い", ""),
            block("2", [50, 0, 70, 20], "明日", ""),
            block("4", [1, 40, 21, 60], "え", ""),
            block("5", [9, 40, 29, 60], "え", ""),
        ]);
        let mut new = template.clone();
        assert!(reconcile(&old, &mut new)?.is_empty());
        let b = array(&new["blocks"]);
        let kinds: Vec<_> = b
            .iter()
            .map(|b| b["ocr_change"]["kind"].as_str().unwrap())
            .collect();
        assert_eq!(
            kinds,
            ["split", "split", "merged", "ambiguous", "ambiguous"]
        );
        assert!(
            b.iter()
                .all(|b| b["translation"] == "" && reason(b).is_some())
        );
        assert_eq!(b[0]["ocr_change"]["previous"][0]["translation"], "好");
        assert_eq!(b[2]["ocr_change"]["previous"].as_array().unwrap().len(), 2);
        // A still-unresolved split remains visible even after another identical scan.
        let mut next = template;
        reconcile(&new, &mut next)?;
        for i in 0..5 {
            assert_eq!(
                next["blocks"][i]["ocr_change"],
                new["blocks"][i]["ocr_change"]
            );
        }
        Ok(())
    }

    #[test]
    fn first_scan_reuses_overlapping_boxes_only_when_the_entire_region_is_identifiable()
    -> Result<()> {
        let mut old = page(vec![
            block("a", [0, 0, 20, 20], "か\u{3099} く", "第一处手改"),
            block("b", [10, 0, 30, 20], "がく", "第二处译文"),
        ]);
        old["blocks"][0]["edited"] = json!(true);
        old["blocks"][0]["ocr_confirmed"] = json!(true);
        old["blocks"][0]["keep_original"] = json!(true);
        let template = page(vec![
            block("a", [10, 0, 30, 20], "が\nく", ""),
            block("b", [0, 0, 20, 20], "がく", ""),
        ]);
        let mut new = template.clone();
        assert_eq!(
            reconcile(&old, &mut new)?,
            [("b".into(), "a".into()), ("a".into(), "b".into())]
        );
        assert_eq!(new["blocks"][1]["edited"], true);
        assert_eq!(new["blocks"][1]["ocr_confirmed"], true);
        assert!(keeps_original(&new["blocks"][1]) && !keeps_original(&new["blocks"][0]));
        assert_eq!(new["blocks"][0]["translation"], "第二处译文");
        assert_eq!(new["blocks"][1]["translation"], "第一处手改");
        assert!(array(&new["blocks"]).iter().all(|b| reason(b).is_none()));
        let mut again = template;
        reconcile(&new, &mut again)?;
        assert_eq!(again, new);
        Ok(())
    }

    #[test]
    fn a_neighbouring_split_or_merge_invalidates_the_whole_overlap_component() -> Result<()> {
        // A does not touch C. The overlap A--B--C still connects A to the changed OCR.
        let old = page(vec![
            block("a", [0, 0, 20, 20], "甲", "甲译"),
            block("b", [12, 0, 32, 20], "乙", "乙译"),
            block("c", [24, 0, 44, 20], "丙", "丙译"),
            block("z", [70, 70, 90, 90], "別", "其他气泡"),
        ]);
        let mut split = page(vec![
            block("a", [0, 0, 20, 20], "甲", ""),
            block("b", [12, 0, 32, 20], "乙", ""),
            block("c", [24, 0, 39, 20], "丙", ""),
            block("d", [39, 0, 44, 20], "丙", ""),
            block("z", [70, 70, 90, 90], "別", ""),
        ]);
        assert_eq!(reconcile(&old, &mut split)?, [("z".into(), "z".into())]);
        assert!(
            array(&split["blocks"])[..4]
                .iter()
                .all(|b| reason(b).is_some() && b["translation"] == "")
        );
        let mut merged = old.clone();
        for b in merged["blocks"].as_array_mut().unwrap() {
            b["translation"] = json!("");
        }
        assert_eq!(reconcile(&split, &mut merged)?, [("z".into(), "z".into())]);
        assert!(
            array(&merged["blocks"])[..3]
                .iter()
                .all(|b| reason(b).is_some())
        );
        Ok(())
    }

    #[test]
    fn repeated_identical_duplicate_boxes_keep_only_the_common_comparison() -> Result<()> {
        let old = page(vec![
            block("a", [10, 10, 30, 30], "同じ", "第一处旧译"),
            block("b", [10, 10, 30, 30], "同じ", "第二处旧译"),
        ]);
        let raw = page(vec![
            block("a", [10, 10, 30, 30], "同じ", ""),
            block("b", [10, 10, 30, 30], "同じ", ""),
        ]);
        let mut first = raw.clone();
        assert!(reconcile(&old, &mut first)?.is_empty());
        let mut second = raw;
        assert!(reconcile(&first, &mut second)?.is_empty());
        assert_eq!(first, second);
        assert_eq!(
            second["blocks"][1]["ocr_change"]["previous"][0]["translation"],
            "第一处旧译"
        );
        assert!(
            array(&second["blocks"])
                .iter()
                .all(|b| b["translation"] == "")
        );
        Ok(())
    }

    #[test]
    fn old_blocks_with_absent_text_still_produce_decodable_evidence() -> Result<()> {
        let old = page(vec![
            json!({"id":"a","box":[10,10,30,30]}),
            json!({"id":"b","box":[40,10,50,30],"source":"猫","edited":null,"translation":null,"error":null}),
        ]);
        let mut new = page(vec![
            block("a", [10, 10, 30, 30], "春", ""),
            block("b", [40, 10, 50, 30], "猫", ""),
        ]);
        assert_eq!(reconcile(&old, &mut new)?.len(), 1);
        assert_eq!(
            new["blocks"][0]["ocr_change"]["previous"],
            json!([{"id":"a","source":"","translation":""}])
        );
        assert_eq!(new["blocks"][1]["translation"], "");
        assert_eq!(new["blocks"][1]["edited"], false);
        assert_eq!(new["blocks"][1]["error"], "");
        Ok(())
    }

    #[test]
    fn substantive_unicode_and_punctuation_changes_require_review() -> Result<()> {
        for (a, b, stable) in [
            ("か\u{3099}？", "が？", true),
            ("来る？", "来る！", false),
            ("①", "1", false),
            ("……", "......", false),
            ("now here", "nowhere", false),
            ("A12", "A21", false),
            (" ", "", false),
        ] {
            let old = page(vec![block("reused", [0, 0, 30, 30], a, "旧译文")]);
            let mut new = page(vec![block("reused", [0, 0, 30, 30], b, "")]);
            assert_eq!(!reconcile(&old, &mut new)?.is_empty(), stable, "{a} -> {b}");
            if stable {
                assert_eq!(new["blocks"][0]["translation"], "旧译文");
            } else {
                assert_eq!(new["blocks"][0]["ocr_change"]["kind"], "changed");
                assert_eq!(new["blocks"][0]["translation"], "");
            }
        }
        let old = page(vec![block("1", [0, 0, 40, 30], "同じ", "曾见")]);
        let mut new = page(vec![block("1", [20, 0, 60, 30], "同じ", "")]);
        assert!(reconcile(&old, &mut new)?.is_empty());
        assert_eq!(new["blocks"][0]["ocr_change"]["kind"], "ambiguous");
        Ok(())
    }

    #[test]
    fn original_bubble_protection_survives_changed_members_and_id_reuse() -> Result<()> {
        let mut old = page(vec![
            block("1", [10, 10, 30, 30], "旧", "隐藏的译文"),
            block("x", [40, 30, 50, 38], "隣", "邻框"),
        ]);
        old["blocks"][0]["keep_original"] = json!(true);
        old["preserved_bubbles"] = json!([{"block_ids":["1"],"bounds":[4,2,52,40]}]);
        let mut new = page(vec![
            block("2", [10, 10, 30, 30], "新", ""),
            block("3", [35, 10, 48, 25], "追加", ""),
            block("1", [65, 65, 80, 80], "旧", ""),
            block("x", [40, 30, 50, 38], "隣", ""),
        ]);
        reconcile(&old, &mut new)?;
        assert!(keeps_original(&new["blocks"][0]) && keeps_original(&new["blocks"][1]));
        assert!(!keeps_original(&new["blocks"][2]));
        assert!(!keeps_original(&new["blocks"][3]));
        assert_eq!(new["blocks"][3]["translation"], "邻框");
        assert_eq!(new["blocks"][0]["ocr_change"]["kind"], "changed");
        assert_eq!(
            new["preserved_bubbles"],
            json!([{"block_ids":["2","3"],"bounds":[4,2,52,40]}])
        );
        Ok(())
    }

    #[test]
    fn whole_dialogues_require_identical_order_and_complete_membership() -> Result<()> {
        let mut old = page(vec![
            block("a", [0, 0, 20, 20], "本当に", ""),
            block("b", [30, 0, 50, 20], "いいの", ""),
        ]);
        old["dialogues"] = json!([{"source":"本当に\nいいの","block_ids":["a","b"],"mapping":{"a":"","b":""},
            "full_translation":"真的可以吗？","mapping_status":"whole_only","translation_mode":"dialogue"}]);
        let mut new = page(vec![
            block("2", [0, 0, 20, 20], "本当に", ""),
            block("1", [30, 0, 50, 20], "いいの", ""),
        ]);
        new["dialogues"] = json!([{"source":"本当に\nいいの","block_ids":["2","1"]}]);
        let mut changed = new.clone();
        changed["blocks"][1]["source"] = json!("いいね");
        reconcile(&old, &mut changed)?;
        assert_eq!(
            changed["blocks"][1]["ocr_change"]["previous"][0]["dialogue_translation"],
            "真的可以吗？"
        );
        assert!(changed["dialogues"][0]["full_translation"].is_null());
        let mut reversed = new.clone();
        reversed["dialogues"][0]["block_ids"] = json!(["1", "2"]);
        reconcile(&old, &mut new)?;
        reconcile(&old, &mut reversed)?;
        assert_eq!(new["dialogues"][0]["mapping"], json!({"2":"","1":""}));
        assert_eq!(new["dialogues"][0]["translation_mode"], "dialogue");
        assert_eq!(new["dialogues"][0]["translation"], "真的可以吗？");
        assert!(reversed["dialogues"][0]["full_translation"].is_null());
        Ok(())
    }

    #[test]
    fn cache_provenance_advances_only_from_the_exact_old_page() -> Result<()> {
        let mut old = page(vec![
            block("a", [0, 0, 20, 20], "明日", "明天"),
            block("b", [30, 0, 50, 20], "水", "水面"),
            block("c", [60, 0, 80, 20], "今日", "今天"),
        ]);
        old["structure"] = json!({"signature":"old"});
        old["model"] = json!("M");
        let config = json!({"model":"M","ocr":structure::ocr_signature(&old),"structure":"old","mode":"vision","previous_image_sha256":"ref"});
        old["translation_config"] = config.clone();
        old["blocks"][0]["translation_config_override"] = config.clone();
        old["blocks"][1]["translation_config_override"] = Value::Null;
        old["blocks"][2]["translation_config_override"] = json!({"ocr":"stale","structure":"old"});
        let mut new = page(vec![
            block("d", [0, 0, 20, 20], "明日", ""),
            block("e", [30, 0, 50, 20], "水", ""),
            block("f", [60, 0, 80, 20], "今日", ""),
        ]);
        new["structure"] = json!({"signature":"new"});
        reconcile(&old, &mut new)?;
        let mut expected = config;
        expected["ocr"] = json!(structure::ocr_signature(&new));
        expected["structure"] = json!("new");
        assert_eq!(new["translation_config"], expected);
        assert_eq!(new["model"], "M");
        assert_eq!(new["blocks"][0]["translation_config_override"], expected);
        assert_eq!(
            new["blocks"][1].get("translation_config_override"),
            Some(&Value::Null)
        );
        assert_eq!(
            new["blocks"][2]["translation_config_override"]["ocr"],
            "stale"
        );
        Ok(())
    }
}
