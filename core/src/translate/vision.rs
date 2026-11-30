//! Image-grounded translation; original OCR and ordinary caches stay intact.
pub(crate) mod batch;

use self::batch::BatchReply;
use crate::compat::{array, text, truth};
use crate::store::persistence;
use crate::translate::client::TranslationService;
use crate::page::layout::structure;
use crate::translate::pipeline::{
    BlockReplacements, Observer, Trace, allowed, finish_config,
    needs_translation, record_failure, remove, save_results,
};
use crate::translate::protocol;
use crate::image::vision_input;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{path::Path, time::Instant};

const BATCH_SIZE: usize = 8;

pub fn prepare(image: &Path, destination: &Path, ordinary_root: &Path) -> Result<Option<Value>> {
    if destination.exists() {
        return Ok(Some(persistence::parse_page(&std::fs::read(destination)?)?));
    }
    let ordinary = persistence::cache_path(image, ordinary_root)?;
    if !ordinary.exists() {
        return Ok(None);
    }
    let page = persistence::parse_page(&std::fs::read(ordinary)?)?;
    Ok(Some(from_text(page)))
}

pub fn from_text(mut page: Value) -> Value {
    if let Some(blocks) = page["blocks"].as_array_mut() {
        for b in blocks {
            // A new vision page can inherit OCR and manual text, but its review history is separate.
            remove(b, &["ocr_change", "ocr_refresh_confirmation"]);
            if !truth(&b["edited"]) {
                b["translation"] = json!("");
                b["error"] = json!("");
                remove(b, &["translation_config_override", "quality_warnings", "vision_source", "retranslation_error", "source_translation_pending", "glossary_verbatim"]);
            }
        }
    }
    if let Some(dialogues) = page.get_mut("dialogues").and_then(Value::as_array_mut) {
        for d in dialogues {
            remove(
                d,
                &[
                    "full_translation",
                    "mapping",
                    "mapping_status",
                    "translation_config",
                    "glossary_verbatim",
                ],
            );
        }
    }
    remove(&mut page, &["translation_config"]);
    page["model"] = json!("");
    page
}

pub async fn translate(
    current_page: &mut Value,
    image: &Path,
    layout_image: Option<&Path>,
    previous_image: Option<&Path>,
    model: &str,
    service: &TranslationService,
    block_id: Option<&str>,
    observer: &mut impl Observer,
) -> Result<()> {
    translate_with_images(current_page, image, layout_image, previous_image, model, service,
        block_id, observer, &vision_input::EncodingCache::default()).await
}

pub async fn translate_with_images(
    current_page: &mut Value,
    image: &Path,
    layout_image: Option<&Path>,
    previous_image: Option<&Path>,
    model: &str,
    service: &TranslationService,
    block_id: Option<&str>,
    observer: &mut impl Observer,
    image_cache: &vision_input::EncodingCache,
) -> Result<()> {
    ensure!(
        service.provider == "omlx",
        "视觉辅助翻译需要 oMLX 和支持图片的模型，请在接口设置中选择。"
    );
    if array(&current_page["blocks"]).is_empty() {
        return Ok(());
    }
    // Planning normalizes dialogue structure and block provenance. Publish the
    // prepared page only after the model check (or a fully cached result).
    let mut prepared = current_page.clone();
    let page = &mut prepared;
    let audit_changed = protocol::audit_cache(page, block_id);
    structure::ensure(page, layout_image)?;
    if !array(&page["blocks"]).iter().any(|b| allowed(b, block_id)) {
        *current_page = prepared;
        return Ok(());
    }
    let mut config = json!({
        "mode": "vision", "version": 1, "prompt_revision": 3, "model": model,
        "enable_thinking": false, "strict_json": true, "max_tokens": protocol::VISION_MAX_TOKENS,
        "image_edge": vision_input::IMAGE_EDGE, "batch_size": BATCH_SIZE, "ocr": structure::ocr_signature(page),
        "provider": service.provider, "base_url": service.base_url,
    });
    // Hash and encode the same snapshot even if the reference file is replaced
    // during translation. A matching cache only needs the hash, never a decode.
    let previous_source = previous_image.map(|path| {
        ensure!(path.is_absolute(), "上一页参照需要原图的完整路径。");
        vision_input::SourceImage::read(path).context("无法读取上一页参照，请检查上一页原图后重试。")
    }).transpose()?;
    if let Some(source) = &previous_source {
        // Layout-only reordering for prefilling leaves existing translations reusable.
        config["prompt_revision"] = json!(4);
        config["previous_image_sha256"] = json!(source.hex_digest());
    }
    let config_changed = page["translation_config"] != config;
    let mut pending = pending_blocks(page, block_id, &config, config_changed);
    let mut replacements = BlockReplacements::new(page, &pending);
    let mut all_succeeded = replacements.protect_uncovered(page, &mut pending, block_id)?;
    if pending.is_empty() {
        let config_updated = all_succeeded && finish_config(page, &config, config_changed, block_id);
        if !all_succeeded || config_updated || audit_changed {
            structure::sync(page)?;
            observer.save(page)?;
        }
        *current_page = prepared;
        return Ok(());
    }
    let previous = previous_source.map(|source| {
        image_cache.encode(&source).context("无法解码上一页参照，请检查上一页原图后重试。")
    }).transpose()?;
    ensure!(
        service.has_model_for_job(model).await?,
        "所选视觉模型不在 oMLX 模型列表中，请刷新模型列表。"
    );
    let (encoded, current_cache_hit) = image_cache.encode(&vision_input::SourceImage::read(image)?)?;
    let mut request = protocol::VisionRequest::new(
        model,
        &encoded.url,
        previous.as_ref().map(|(encoded, _)| encoded.url.as_str()),
    );
    *current_page = prepared;
    let page = current_page;
    let batches = pending.chunks(BATCH_SIZE);
    let count = batches.len();
    for (index, indices) in batches.enumerate() {
        observer.progress(&format!("正在结合画面翻译第 {} / {} 组…", index + 1, count))?;
        let started = Instant::now();
        let ids: Vec<_> = indices.iter().map(|&i| text(&page["blocks"][i]["id"])).collect();
        let mut event = json!({
            "mode": "vision", "model": model, "image": observer.source_image().unwrap_or(image),
            "batch_ids": ids, "provider": service.provider, "base_url": service.base_url,
        });
        if index == 0 {
            event["image_encoding"] = json!({"current_cache_hit": current_cache_hit});
            if let Some((_, hit)) = &previous {
                event["image_encoding"]["previous_cache_hit"] = json!(hit);
            }
        }
        let glossary = protocol::glossary_for_targets(
            Some(observer.source_image().unwrap_or(image)), indices.iter().map(|&i| &page["blocks"][i]),
        )?;
        match BatchReply::request(service, &mut request, page, indices, &ids, &glossary).await {
            Ok(reply) => {
                if !reply.apply_to(page, indices, &config, config_changed, &mut replacements, &glossary) {
                    all_succeeded = false;
                }
                if let Some(usage) = reply.usage {
                    event["usage"] = usage;
                }
            }
            Err(error) => {
                all_succeeded = false;
                event["error"] = json!(format!("视觉翻译失败：{}", service.safe_error(error)));
                for &i in indices {
                    record_failure(&mut page["blocks"][i], &event["error"]);
                }
            }
        }

        event["wall_seconds"] = json!(started.elapsed().as_secs_f64());
        record_batch_run(page, &event, &encoded);
        if all_succeeded && index + 1 == count {
            finish_config(page, &config, config_changed, block_id);
        }
        save_results(page, layout_image, observer)?;
        observer.metrics(&event)?;
    }
    Ok(())
}

fn pending_blocks(
    page: &Value,
    block_id: Option<&str>,
    config: &Value,
    config_changed: bool,
) -> Vec<usize> {
    let blocks = array(&page["blocks"]);
    let mut pending: Vec<_> = blocks.iter().enumerate()
        .filter(|(_, block)| {
            allowed(block, block_id) && needs_translation(block, config, config_changed)
        })
        .map(|(index, _)| index)
        .collect();
    let reading_order = |index: usize| blocks[index]["reading_order"].as_f64().unwrap_or(1e9);
    pending.sort_by(|&a, &b| reading_order(a).total_cmp(&reading_order(b)));
    pending
}

fn record_batch_run(page: &mut Value, event: &Value, image: &vision_input::EncodedImage) {
    let mut runs = array(&page["vision_runs"]).to_vec();
    runs.push(event.clone());
    if runs.len() > 50 {
        runs.drain(..runs.len() - 50);
    }
    page["vision_runs"] = json!(runs);
    page["vision_input"] = json!({"width": image.width, "height": image.height});
}

pub async fn probe(request: &Value) -> Result<Value> {
    let image = Path::new(
        request["image"]
            .as_str()
            .ok_or_else(|| anyhow::anyhow!("image required"))?,
    );
    if request["op"] == "prepare" {
        let destination = Path::new(
            request["destination"]
                .as_str()
                .ok_or_else(|| anyhow::anyhow!("destination required"))?,
        );
        let root = Path::new(
            request["ordinary_root"]
                .as_str()
                .ok_or_else(|| anyhow::anyhow!("ordinary_root required"))?,
        );
        return Ok(json!(prepare(image, destination, root)?));
    }
    let service = TranslationService::new(
        request["provider"].as_str().unwrap_or("omlx"),
        request["base_url"].as_str(),
        request["key"].as_str(),
    )?;
    let mut page = request["page"].clone();
    let mut trace = Trace::default();
    let result = translate(
        &mut page,
        image,
        Some(image),
        request["previous_image"].as_str().map(Path::new),
        request["model"].as_str().unwrap_or("same-model"),
        &service,
        request["block_id"].as_str(),
        &mut trace,
    )
    .await;
    Ok(
        json!({"page":page,"saves":trace.saves,"progress":trace.progress,"metrics":trace.metrics,"error":result.err().map(|e|service.safe_error(e))}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use super::batch::parse_vision_response;
    use sha2::{Digest, Sha256};

    #[test]
    fn vision_request_enforces_schema_for_current_batch_with_thinking_off() {
        let batch = [json!({"id":"7"}), json!({"id":"12"})];
        let page = json!({"blocks":[batch[0], batch[1], {"id":"not-requested"}]});
        let payload = protocol::vision_payload("test-model", &page, &batch, "data:", None);
        assert_eq!(payload["chat_template_kwargs"]["enable_thinking"], false);
        assert!(payload.get("reasoning_effort").is_none());
        assert_eq!(payload["max_tokens"], 8192);
        let schema = &payload["structured_outputs"]["json"];
        assert_eq!(schema["required"], json!(["translations", "source_suggestions"]));
        assert_eq!(schema["additionalProperties"], false);
        for name in ["translations", "source_suggestions"] {
            let fields = &schema["properties"][name];
            assert_eq!(fields["properties"], json!({"7":{"type":"string"}, "12":{"type":"string"}}));
            assert_eq!(fields["required"], json!(["7", "12"]));
            assert_eq!(fields["additionalProperties"], false);
        }
    }

    #[test]
    fn vision_response_rejects_out_of_batch_fields_before_saving_translations() {
        let ids = ["7".to_owned()];
        let good = json!({"translations":{"7":"你好"},"source_suggestions":{"7":""}});
        assert!(parse_vision_response(&good.to_string(), &ids).is_ok());
        let mut reply = good.clone();
        reply["source_suggestions"] = json!({"8":""});
        assert!(parse_vision_response(&reply.to_string(), &ids).is_err());
        reply["source_suggestions"] = json!({"7":null});
        assert!(parse_vision_response(&reply.to_string(), &ids).is_err());
        reply = good;
        reply["unexpected"] = json!(true);
        assert!(parse_vision_response(&reply.to_string(), &ids).is_err());
    }

    #[test]
    fn reference_precedes_the_current_image_and_only_current_ids_are_targets() {
        let block = json!({"id":"a","source":"ありがとう","translation":"private edit"});
        let page = json!({"image":"/private/chapter/page.png","blocks":[block]});
        let payload = protocol::vision_payload("test", &page, &[block], "data:current", Some("data:previous"));
        let parts = payload["messages"][1]["content"].as_array().unwrap();
        let targets: Value = serde_json::from_str(parts[4]["text"].as_str().unwrap()).unwrap();
        assert_eq!(targets["target_ids"], json!(["a"]));
        assert_eq!(targets["page"][0]["ja"], "ありがとう");
        assert_eq!(parts.len(), 5);
        assert!(parts[0]["text"].as_str().unwrap().contains("上一页"));
        assert_eq!(parts[1]["image_url"]["url"], "data:previous");
        assert!(parts[2]["text"].as_str().unwrap().contains("当前页"));
        assert_eq!(parts[3]["image_url"]["url"], "data:current");
        assert!(!payload.to_string().contains("private"));
    }

    #[test]
    fn different_batches_share_the_images_and_ocr_prefix_but_keep_their_own_schema() -> Result<()> {
        let page = json!({"width":120,"height":180,"blocks":[
            {"id":"a","reading_order":2,"source":"ありがとう","box":[60,10,90,40]},
            {"id":"b","reading_order":1,"source":"えっ","box":[10,10,40,40]}]});
        let mut request = protocol::VisionRequest::new("test", "data:current", Some("data:previous"));
        let first = request.for_batch(&page, &["b".to_owned()], &[]).clone();
        let second = request.for_batch(&page, &["a".to_owned()], &[]);
        let first_parts = first["messages"][1]["content"].as_array().unwrap();
        let second_parts = second["messages"][1]["content"].as_array().unwrap();
        assert_eq!(first["messages"][0], second["messages"][0]);
        assert_eq!(first_parts[..4], second_parts[..4]);
        let first_text = first_parts[4]["text"].as_str().unwrap();
        let second_text = second_parts[4]["text"].as_str().unwrap();
        assert_eq!(first_text.rsplit_once("\"target_ids\"").unwrap().0,
            second_text.rsplit_once("\"target_ids\"").unwrap().0);
        for (request, text, target) in [(&first, first_text, "b"), (second, second_text, "a")] {
            let context: Value = serde_json::from_str(text)?;
            assert_eq!(context["image_width"], 120);
            assert_eq!(context["image_height"], 180);
            assert_eq!(context["page"][0]["id"], "b");
            assert_eq!(context["page"][1]["ja"], "ありがとう");
            assert_eq!(context["target_ids"], json!([target]));
            for field in ["translations", "source_suggestions"] {
                let schema = &request["structured_outputs"]["json"]["properties"][field];
                assert_eq!(schema["required"], json!([target]));
                assert_eq!(schema["additionalProperties"], false);
            }
        }
        Ok(())
    }

    #[test]
    fn reused_visual_request_drops_glossary_from_preceding_batch() -> Result<()> {
        let page = json!({"blocks":[{"id":"a","source":"スズミさん"},{"id":"b","source":"おはよう"}]});
        let mut request = protocol::VisionRequest::new("test", "data:current", Some("data:previous"));
        let unrelated_ids = ["b".to_owned()];
        let baseline = request.for_batch(&page, &unrelated_ids, &[]).clone();
        let term = crate::translate::glossary::Entry { source: "スズミ".into(), target: "铃美".into() };
        let matched = request.for_batch(&page, &["a".into()], &[term]);
        let content = &matched["messages"][1]["content"];
        let context: Value = serde_json::from_str(content[4]["text"].as_str().unwrap())?;
        assert_eq!(context["glossary"], json!([{"source":"スズミ","target":"铃美"}]));
        assert!(matched["messages"][0]["content"].as_str().unwrap().contains("glossary"));
        assert_eq!(request.for_batch(&page, &unrelated_ids, &[]), &baseline);
        Ok(())
    }

    #[tokio::test]
    async fn contextual_cache_uses_reference_bytes_and_failed_changes_preserve_translations() -> Result<()> {
        let folder = tempfile::tempdir()?;
        let previous = folder.path().join("page2.pgm");
        let encoded = b"P5\n1 1\n255\n\x00";
        std::fs::write(&previous, encoded)?;
        let mut page = json!({"width":100,"height":100,"blocks":[
            {"id":"a","source":"ありがとう","translation":"谢谢","box":[10,10,40,40]},
            {"id":"b","source":"えっ","edited":true,"translation":"手改","box":[60,10,90,40]}]});
        let service = TranslationService::new("omlx", Some("http://127.0.0.1:1/v1"), None)?;
        page["translation_config"] = json!({"mode":"vision","version":1,"prompt_revision":4,
            "previous_image_sha256":format!("{:x}", Sha256::digest(encoded)),
            "model":"offline","enable_thinking":false,"strict_json":true,
            "max_tokens":protocol::VISION_MAX_TOKENS,"image_edge":vision_input::IMAGE_EDGE,"batch_size":8,
            "ocr":structure::ocr_signature(&page),"provider":service.provider,"base_url":service.base_url});
        let mut trace = Trace::default();
        let current = Path::new("cached-current-image");
        translate(&mut page, current, None, Some(&previous), "offline", &service, None, &mut trace).await?;
        assert!(trace.metrics.is_empty());
        assert_eq!(page["blocks"][0]["translation"], "谢谢");
        let saved = page.clone();
        // Same path, different pixels must require a new translation.
        std::fs::write(&previous, b"P5\n1 1\n255\n\xff")?;
        let error = translate(&mut page, current, None, Some(&previous), "offline", &service, None, &mut trace).await.unwrap_err();
        assert!(error.to_string().contains("无法连接"));
        assert_eq!(page, saved);
        std::fs::write(&previous, b"broken")?;
        let error = translate(&mut page, current, None, Some(&previous), "offline", &service, None, &mut trace).await.unwrap_err();
        assert!(error.to_string().contains("无法解码上一页"));
        std::fs::remove_file(&previous)?;
        let error = translate(&mut page, current, None, Some(&previous), "offline", &service, None, &mut trace).await.unwrap_err();
        assert!(error.to_string().contains("无法读取上一页"));
        assert_eq!(page, saved);
        Ok(())
    }

    #[tokio::test]
    async fn accepted_shared_word_is_complete_on_offline_resume() -> Result<()> {
        let warning = crate::page::block::SHARED_HANZI_WARNING;
        let mut page = json!({"width":100,"height":100,"model":"offline","blocks":[
            {"id":"1","source":"当然","translation":"当然","quality_warnings":[warning],
             "error":protocol::ECHO_ERROR,"box":[10,10,40,40]}]});
        let service = TranslationService::new("omlx", Some("http://127.0.0.1:1/v1"), None)?;
        page["translation_config"] = json!({"mode":"vision","version":1,"prompt_revision":3,
            "model":"offline","enable_thinking":false,"strict_json":true,
            "max_tokens":protocol::VISION_MAX_TOKENS,"image_edge":vision_input::IMAGE_EDGE,"batch_size":8,
            "ocr":structure::ocr_signature(&page),"provider":service.provider,"base_url":service.base_url});
        let mut trace = Trace::default();
        translate(&mut page, Path::new("unused.png"), None, None, "offline", &service, None, &mut trace).await?;
        assert_eq!(page["blocks"][0]["error"], "");
        assert_eq!(page["diagnostics"]["translation"]["translated_blocks"], 1);
        assert!(trace.progress.is_empty() && trace.metrics.is_empty());
        assert_eq!(trace.saves.last().unwrap()["blocks"][0]["error"], "");
        Ok(())
    }

    #[test]
    fn shared_words_respect_mode_and_duplicate_response_ids() -> Result<()> {
        let ids = vec!["a".into(), "b".into()];
        let sources = json!({"a":"当然","b":"そうだ"});
        for reply in [
            json!({"translations":{"a":"当然","b":"そうだ"}}),
            json!({"translations":[{"id":"a","text":"当然"},{"id":"b","text":"そうだ"}]}),
        ] {
            let (vision, errors) = protocol::parse_rows(&reply, &ids, Some(&sources), true, &[])?;
            assert_eq!(vision["a"], "当然");
            assert_eq!(errors["b"], protocol::ECHO_ERROR);
            let (_, errors) = protocol::parse_rows(&reply, &ids, Some(&sources), false, &[])?;
            assert_eq!(errors["a"], protocol::ECHO_ERROR);
        }
        let repeated = json!({"translations":[{"id":"a","text":"当然"},{"id":"a","text":"当然"}]});
        let (vision, errors) = protocol::parse_rows(&repeated, &ids, Some(&sources), true, &[])?;
        assert!(vision["a"].is_null());
        assert!(errors["a"].as_str().unwrap().contains("重复"));
        Ok(())
    }
}
