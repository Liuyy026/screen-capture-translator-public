//! Resolve the same source and input bytes as export, without materializing OCR
//! pages or enhancing the output image. Only an explicit scan may build a
//! missing disposable display result.
use super::{Runtime, audit_for_read, page_source};
use crate::compat;
use crate::runtime::display_cache;
use crate::page::mask::ink;
use crate::page::mask::preserved_bubbles;
use crate::super_resolution::Settings;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{fs, path::Path};

impl Runtime {
    pub async fn chapter_layout_page(
        &self,
        image: &Path,
        mode: &str,
        settings: &Settings,
        expected: Option<&str>,
        allow_model_work: bool,
    ) -> Result<Value> {
        let original = fs::read(image).context("无法读取漫画原图")?;
        let sources = self.export_sources_from_bytes(&original, mode, settings, None)?;
        if let Some(expected) = expected {
            sources.verify(&self.export_transitions, "", expected)?;
        }
        ensure!(!sources.selected_source_unresolved(), "旧增强缓存缺少来源凭据，尚无法检查本页排版。");
        let record = sources.selected.context("当前翻译方式没有可读取的页面缓存。")?;
        ensure!(!record.undecided, "多个旧增强缓存可能用于导出，尚无法确定本页排版。");

        let mut stored = record.page.map_err(anyhow::Error::msg)?;
        let legacy = preserved_bubbles::legacy_ids(&stored);
        let upgraded = !legacy.is_empty();
        if upgraded {
            super::super::migrate_preserved_ids(&mut stored, &original, legacy)?;
        }
        let reviewed = super::super::review_ocr_bytes(&mut stored, &original, &sources.cache)?;
        let mut page = stored.clone();
        audit_for_read(&mut page)?;
        let has_layout_candidates = compat::array(&page["blocks"]).iter().any(|b| {
            ink::ready(b) && b["overlay"] != "skip" && b["text_kind"] != "noise"
                && b["source"].as_str().map(str::trim) != b["translation"].as_str().map(str::trim)
        });
        let reply = if has_layout_candidates {
            // The cache key uses precisely the bytes that load_confirmed_export
            // would have published, including an unmodified seed's whitespace.
            let bytes = match record.bytes {
                Some(bytes) if !upgraded && !reviewed => bytes,
                _ => serde_json::to_vec_pretty(&stored)?,
            };
            let key = self.display.key(&original, &bytes).context("无法核实阅读区域的模型版本")?;
            if let Some(reply) = self.display.peek(&key) {
                reply
            } else {
                ensure!(allow_model_work, "本页尚未生成可核实的回填区域，点击「检查排版」可继续。");
                let canvas = page_source::source_canvas(&stored, &original)?;
                let source = self.display.mask(&canvas, stored["width"].as_i64().unwrap_or(0) as i32,
                    stored["height"].as_i64().unwrap_or(0) as i32);
                let mut models = self.models.lock().await;
                // Supply an existing detector mask when available. A cold scan
                // computes it in memory; it never writes a detection PNG.
                let reply = display_cache::generate(&canvas, &stored, source, Some(&mut models), None).await?;
                self.display.save(&key, &reply)?;
                self.display.remember_page(&key, &sources.cache);
                reply
            }
        } else {
            json!({"version":3, "regions":[], "preserved":ink::preserved_markers(&page)})
        };
        // Revalidate both sources, including the original, after image work.
        self.verify_export(image, mode, settings, "", &sources.fingerprint)?;
        Ok(json!({"cache":sources.cache, "page":page, "reply":reply, "effective_image":image}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::persistence::{self, PageRevisionChanged};
    use crate::runtime::{review_ocr, tests::isolated_runtime};
    use serde_json::json;

    #[tokio::test]
    async fn passive_scan_uses_the_exact_export_revision_without_materializing_a_seed() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut runtime = isolated_runtime(root)?;
        let image = root.join("page.pgm");
        let pixels = [b"P5\n32 32\n255\n".as_slice(), &[255; 1024]].concat();
        fs::write(&image, &pixels)?;
        let cache = runtime.cache_for(&image, "text")?;
        let seed = root.join("stable").join(cache.file_name().unwrap());
        runtime.seed_root = Some(seed.parent().unwrap().to_owned());
        let page = json!({"version":1,"width":32,"height":32,"blocks":[
            {"id":"3","box":[2,2,18,22],"source":"あ","translation":"人工","edited":true}
        ]});
        let seed_bytes = serde_json::to_vec(&page)?;
        persistence::atomic_bytes(&seed, &seed_bytes)?;
        let settings = Settings::default();
        let preflight = runtime.export_preflight(&image, "text", &settings)?;
        let fingerprint = preflight["fingerprint"].as_str().unwrap();
        // The model identities exist, but there is no executable worker.
        fs::write(root.join("comictextdetector.pt"), [])?;
        fs::write(root.join("anime-manga-big-lama.pt"), [])?;
        let error = runtime.chapter_layout_page(&image, "text", &settings, Some(fingerprint), false)
            .await.unwrap_err();
        assert!(error.to_string().contains("尚未生成"), "{error:#}");
        assert!(!cache.exists());

        // Match the OCR migration of a real export in memory. Its display cache
        // identity is the migrated pretty JSON, not the seed's original bytes.
        let mut migrated = page.clone();
        review_ocr(&mut migrated, &image, &cache)?;
        let key = runtime.display.key(&pixels, &serde_json::to_vec_pretty(&migrated)?)?;
        let reply = json!({"version":3,"regions":[],"preserved":{}});
        runtime.display.save(&key, &reply)?;
        let display = runtime.display.root.join("pages").join(format!("{key}.json"));
        let modified = fs::metadata(&display)?.modified()?;
        let scanned = runtime.chapter_layout_page(&image, "text", &settings, Some(fingerprint), false).await?;
        assert_eq!(scanned["reply"], reply);
        assert_eq!(fs::metadata(&display)?.modified()?, modified);
        assert_eq!(fs::read(&seed)?, seed_bytes);
        assert!(!cache.exists());
        let (export, _) = runtime.load_confirmed_export(&image, &image, "text", &settings, "report", fingerprint).await?;
        assert_eq!(scanned["page"], export["page"]);
        assert_eq!(scanned["cache"], export["cache"]);
        let stale = runtime.chapter_layout_page(&image, "text", &settings, Some(fingerprint), false)
            .await.unwrap_err();
        assert!(stale.is::<PageRevisionChanged>());
        Ok(())
    }

    #[tokio::test]
    async fn empty_projected_and_original_only_pages_do_not_need_display_models() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let runtime = isolated_runtime(root)?;
        let image = root.join("page.pgm");
        fs::write(&image, [b"P5\n32 32\n255\n".as_slice(), &[255; 1024]].concat())?;
        let text_cache = runtime.cache_for(&image, "text")?;
        let settings = Settings::default();
        assert!(runtime.chapter_layout_page(&image, "vision", &settings, None, false).await.is_err());
        let mut page = json!({"version":1,"width":32,"height":32,"blocks":[
            {"id":"a","box":[2,2,18,22],"source":"原","translation":"译","edited":false,"ocr_confirmed":true},
            {"id":"b","box":[16,16,30,30],"source":"!","translation":"!","edited":true}
        ]});
        persistence::atomic_json(&text_cache, &page)?;
        let scanned = runtime.chapter_layout_page(&image, "vision", &settings, None, false).await?;
        assert_eq!(scanned["reply"]["regions"], json!([]));
        assert_eq!(scanned["page"]["blocks"][0]["translation"], "");
        assert!(!runtime.cache_for(&image, "vision")?.exists());
        page["blocks"][0]["keep_original"] = json!(true);
        persistence::atomic_json(&text_cache, &page)?;
        let scanned = runtime.chapter_layout_page(&image, "text", &settings, None, false).await?;
        assert_eq!(scanned["reply"]["regions"], json!([]));
        Ok(())
    }
}
