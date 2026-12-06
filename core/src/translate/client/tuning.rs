use serde_json::Value;
use std::{ops::RangeInclusive, str::FromStr};

const DEFAULT_CONTEXT: usize = 4096;
const LONG_CONTEXT: usize = 8192;
const CHAT_OVERHEAD_TOKENS: usize = 256;

#[derive(Clone)]
pub(super) struct TranslationTuning {
    pub(super) temperature: f64,
    context_limit: Option<usize>,
    pub(super) max_tokens: usize,
    pub(super) concurrency: usize,
}

impl TranslationTuning {
    pub(super) fn from_env(read: impl Fn(&str) -> Option<String>) -> Self {
        Self {
            temperature: bounded_var(&read, "KOMA_TRANSLATION_TEMPERATURE", 0.0..=2.0)
                .unwrap_or(0.15),
            context_limit: bounded_var(&read, "KOMA_TRANSLATION_NUM_CTX", 2048..=262_144),
            max_tokens: bounded_var(&read, "KOMA_TRANSLATION_MAX_TOKENS", 1..=8192).unwrap_or(2048),
            concurrency: bounded_var(&read, "KOMA_TRANSLATION_CONCURRENCY", 1..=2).unwrap_or(1),
        }
    }

    pub(super) fn num_ctx(&self, messages: &Value) -> usize {
        self.context_limit.unwrap_or_else(|| {
            let tokens =
                estimated_message_tokens(messages) + self.max_tokens + CHAT_OVERHEAD_TOKENS;
            if tokens > DEFAULT_CONTEXT {
                LONG_CONTEXT
            } else {
                DEFAULT_CONTEXT
            }
        })
    }
}

fn bounded_var<T: FromStr + PartialOrd>(
    read: &impl Fn(&str) -> Option<String>,
    name: &str,
    range: RangeInclusive<T>,
) -> Option<T> {
    read(name)?
        .trim()
        .parse()
        .ok()
        .filter(|v| range.contains(v))
}

fn estimated_message_tokens(messages: &Value) -> usize {
    // Approximate one token per Japanese/Chinese character or four ASCII characters.
    let mut ascii = 0usize;
    let mut non_ascii = 0usize;
    for content in messages
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|message| message["content"].as_str())
    {
        for ch in content.chars() {
            if ch.is_ascii() {
                ascii += 1;
            } else {
                non_ascii += 1;
            }
        }
    }
    ascii.div_ceil(4) + non_ascii
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::translate::client::TranslationService;
    use serde_json::json;

    fn service(
        provider: &str,
        base_url: Option<&str>,
        vars: &[(&str, &str)],
    ) -> TranslationService {
        let mut service = TranslationService::new(provider, base_url, Some("")).unwrap();
        service.tuning = TranslationTuning::from_env(|name| {
            vars.iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| (*value).to_owned())
        });
        service
    }

    #[test]
    fn ollama_context_accounts_for_all_messages_and_output_budget() {
        let service = service("ollama", None, &[]);
        let short = json!([{"role": "user", "content": "こんにちは"}]);
        let long = json!([
            {"role": "system", "content": "日".repeat(900)},
            {"role": "user", "content": "話".repeat(900)},
        ]);
        let schema = json!({"type": "object"});
        let payload = service.translation_payload("model", short.clone(), schema.clone());
        assert_eq!(payload["messages"], short);
        assert_eq!(payload["format"], schema);
        assert_eq!(
            payload["options"],
            json!({"temperature": 0.15, "num_ctx": 4096, "num_predict": 2048})
        );
        let payload = service.translation_payload("model", long, schema);
        assert_eq!(payload["options"]["num_ctx"], 8192);
    }

    #[test]
    fn tuning_overrides_use_the_providers_existing_json_fields() {
        let vars = &[
            ("KOMA_TRANSLATION_TEMPERATURE", " 0.4 "),
            ("KOMA_TRANSLATION_NUM_CTX", "32768"),
            ("KOMA_TRANSLATION_MAX_TOKENS", "4096"),
        ];
        let messages = json!([{"role": "user", "content": "話".repeat(4000)}]);
        let schema = json!({"type": "object"});
        let ollama = service("ollama", None, vars).translation_payload(
            "model",
            messages.clone(),
            schema.clone(),
        );
        assert_eq!(
            ollama["options"],
            json!({"temperature": 0.4, "num_ctx": 32768, "num_predict": 4096})
        );
        let omlx =
            service("omlx", None, vars).translation_payload("model", messages, schema.clone());
        assert_eq!(omlx["temperature"], 0.4);
        assert_eq!(omlx["max_tokens"], 4096);
        assert_eq!(omlx["response_format"]["json_schema"]["schema"], schema);
        assert!(omlx.get("num_ctx").is_none());
    }

    #[test]
    fn invalid_tuning_falls_back_and_batch_concurrency_respects_local_start() {
        let invalid = &[
            ("KOMA_TRANSLATION_TEMPERATURE", "NaN"),
            ("KOMA_TRANSLATION_NUM_CTX", "262145"),
            ("KOMA_TRANSLATION_MAX_TOKENS", "0"),
            ("KOMA_TRANSLATION_CONCURRENCY", "3"),
        ];
        let ollama = service("ollama", Some("http://127.0.0.1:11434"), invalid);
        let payload = ollama.translation_payload("model", json!([]), json!({}));
        assert_eq!(
            payload["options"],
            json!({"temperature": 0.15, "num_ctx": 4096, "num_predict": 2048})
        );
        assert_eq!(ollama.batch_concurrency(), 1);
        assert_eq!(service("omlx", None, &[]).batch_concurrency(), 1);

        let concurrent = &[("KOMA_TRANSLATION_CONCURRENCY", "2")];
        assert_eq!(service("ollama", None, concurrent).batch_concurrency(), 1);
        assert_eq!(service("omlx", None, concurrent).batch_concurrency(), 2);
        assert_eq!(
            service("ollama", Some("http://127.0.0.1:11434"), concurrent).batch_concurrency(),
            2
        );
    }
}
