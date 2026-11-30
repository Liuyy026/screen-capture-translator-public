//! Validate the model's reply before applying any of its translations.
use crate::compat::text;
use crate::page::block;
use crate::translate::glossary::Entry;
use crate::translate::client::TranslationService;
use crate::translate::pipeline::{BlockReplacements, accept_block, invalidate_dialogues, record_failure};
use crate::translate::protocol::{self, VisionRequest};
use anyhow::{Result, ensure};
use serde_json::{Map, Value, json};
use std::collections::HashSet;

pub(super) struct BatchReply {
    translations: Value,
    errors: Value,
    source_suggestions: Value,
    pub(super) usage: Option<Value>,
}

impl BatchReply {
    pub(super) async fn request(
        service: &TranslationService,
        request: &mut VisionRequest,
        page: &Value,
        indices: &[usize],
        ids: &[String],
        glossary: &[Entry],
    ) -> Result<Self> {
        let response = service.chat(request.for_batch(page, ids, glossary)).await?;
        let content = service.translation_content(&response)?;
        let mut reply = parse_vision_response(content, ids)?;
        let sources: Map<_, _> = indices
            .iter()
            .map(|&index| {
                let block = &page["blocks"][index];
                (text(&block["id"]), block["source"].clone())
            })
            .collect();
        let (translations, errors) =
            protocol::parse_rows(&reply, ids, Some(&Value::Object(sources)), true, glossary)?;

        // The run log uses an empty object for missing usage and omits malformed usage.
        let usage = match response.get("usage") {
            None => Some(json!({})),
            Some(Value::Object(fields)) => Some(Value::Object(
                fields
                    .iter()
                    .filter(|(_, value)| value.is_number())
                    .map(|(key, value)| (key.clone(), value.clone()))
                    .collect(),
            )),
            Some(_) => None,
        };
        Ok(Self {
            translations,
            errors,
            source_suggestions: reply["source_suggestions"].take(),
            usage,
        })
    }

    /// Stage valid translations even when another block in the batch failed.
    /// Only committed replacements invalidate an existing whole-dialogue translation.
    pub(super) fn apply_to(
        &self,
        page: &mut Value,
        indices: &[usize],
        config: &Value,
        config_changed: bool,
        replacements: &mut BlockReplacements,
        glossary: &[Entry],
    ) -> bool {
        let mut committed_ids = HashSet::new();
        let mut all_rows_valid = true;
        for &index in indices {
            let original = &page["blocks"][index];
            let id = text(&original["id"]);
            let Some(translated_text) = self.translations.get(&id) else {
                record_failure(&mut page["blocks"][index], &self.errors[&id]);
                all_rows_valid = false;
                continue;
            };

            let mut block = original.clone();
            accept_block(&mut block, translated_text, config, config_changed, glossary);
            block["vision_source"] = json!(self.source_suggestion(&id, &block["source"]));
            if block::same_as_source(&block["source"], translated_text)
                && !block::saved_glossary_echo(&block, translated_text) {
                block["quality_warnings"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!(block::SHARED_HANZI_WARNING));
            }
            replacements.accept(page, index, block, &mut committed_ids);
        }
        invalidate_dialogues(page, &committed_ids);
        all_rows_valid
    }

    fn source_suggestion(&self, id: &str, source: &Value) -> &str {
        let whitespace = |c: char| c.is_whitespace() || ('\u{1c}'..='\u{1f}').contains(&c);
        let suggestion = self.source_suggestions[id].as_str().unwrap_or("");
        if suggestion.chars().count() > 2000 {
            return "";
        }
        let suggestion = suggestion.trim_matches(whitespace);
        if suggestion == source.as_str().unwrap_or("").trim_matches(whitespace) {
            return "";
        }
        suggestion
    }
}

pub(super) fn parse_vision_response(content: &str, ids: &[String]) -> Result<Value> {
    let value = protocol::strict_json(content)?;
    ensure!(
        value.as_object().is_some_and(|fields| fields.len() == 2),
        "视觉回复必须包含 translations 和 source_suggestions 两个字段。"
    );
    for name in ["translations", "source_suggestions"] {
        let matches_batch = value[name].as_object().is_some_and(|fields| {
            fields.len() == ids.len()
                && ids
                    .iter()
                    .all(|id| fields.get(id).is_some_and(Value::is_string))
        });
        ensure!(
            matches_batch,
            "视觉回复中的 {name} 与本批文字框编号或类型不符。"
        );
    }
    Ok(value)
}
