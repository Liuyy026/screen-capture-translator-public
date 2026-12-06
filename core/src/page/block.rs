//! Pure text and translation predicates for page blocks.
use crate::compat::{array, digest, text, truth};
use serde_json::{Map, Value, json};
use unicode_general_category::{GeneralCategory as Category, get_general_category};
use unicode_normalization::UnicodeNormalization;

// Most fields have a stable wire type. Older pages may have used any JSON value,
// including explicit null, which is meaningful for translation_config_override.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum BlockField<T> {
    Missing,
    Typed(T),
    Legacy(Value),
}

trait WireType: Into<Value> + Sized {
    fn decode(value: Value) -> Result<Self, Value>;
}

macro_rules! json_variant {
    ($kind:ty, $variant:ident) => {
        impl WireType for $kind {
            fn decode(value: Value) -> Result<Self, Value> {
                match value {
                    Value::$variant(value) => Ok(value),
                    other => Err(other),
                }
            }
        }
    };
}

json_variant!(String, String);
json_variant!(bool, Bool);
json_variant!(Map<String, Value>, Object);

impl WireType for Vec<String> {
    fn decode(value: Value) -> Result<Self, Value> {
        match value {
            Value::Array(items) if items.iter().all(Value::is_string) => Ok(items
                .into_iter()
                .map(|item| match item {
                    Value::String(s) => s,
                    _ => unreachable!(),
                })
                .collect()),
            other => Err(other),
        }
    }
}

impl<T> BlockField<T> {
    fn from_json(value: Value) -> Self
    where
        T: WireType,
    {
        T::decode(value).map_or_else(Self::Legacy, Self::Typed)
    }

    fn into_json(self) -> Option<Value>
    where
        T: Into<Value>,
    {
        match self {
            Self::Missing => None,
            Self::Typed(value) => Some(value.into()),
            Self::Legacy(value) => Some(value),
        }
    }
}

// The same field list drives both conversions. Unknown values move with extra.
// Serde's normal struct serialization groups fields by declaration order. Keep
// their input positions because cache revisions also depend on encoded bytes.
macro_rules! text_block {
    ($($field:ident: $ty:ty),+ $(,)?) => {
        #[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
        #[serde(from = "Map<String, Value>", into = "Map<String, Value>")]
        pub(crate) struct TextBlock {
            $(pub $field: BlockField<$ty>,)+
            #[serde(flatten)]
            pub extra: Map<String, Value>,
            original_order: Vec<String>,
        }

        impl<'a> TextBlockRef<'a> {
            $(pub(crate) fn $field(&self) -> Option<&'a Value> {
                self.0.get(stringify!($field))
            })+
        }

        impl From<Map<String, Value>> for TextBlock {
            fn from(mut fields: Map<String, Value>) -> Self {
                let original_order = fields.keys().cloned().collect();
                Self {
                    $($field: fields.shift_remove(stringify!($field))
                        .map_or(BlockField::Missing, BlockField::from_json),)+
                    extra: fields, original_order,
                }
            }
        }

        impl From<TextBlock> for Map<String, Value> {
            fn from(block: TextBlock) -> Self {
                let mut fields = block.extra;
                $(if let Some(value) = block.$field.into_json() {
                    fields.insert(stringify!($field).into(), value);
                })+
                let mut ordered = Map::with_capacity(fields.len());
                for key in block.original_order {
                    if fields.contains_key(&key) {
                        ordered.insert(key, Value::Null);
                    }
                }
                ordered.extend(fields);
                ordered
            }
        }
    };
}

text_block! {
    id: String, source: String, translation: String, edited: bool, error: String,
    retranslation_error: String, keep_original: bool, vision_source: String,
    source_translation_pending: bool, quality_warnings: Vec<String>,
    glossary_verbatim: String, translation_config_override: Map<String, Value>,
}

impl TextBlock {
    pub(crate) fn update(block: &mut Value, change: impl FnOnce(&mut Self)) {
        if block.is_null() {
            *block = Value::Object(Map::new());
        }
        let fields = block.as_object_mut().expect("page block must be an object");
        let mut typed = Self::from(std::mem::take(fields));
        change(&mut typed);
        *fields = typed.into();
    }

    pub(crate) fn accept_translation(
        &mut self,
        value: Value,
        warnings: Vec<String>,
        verbatim: Option<String>,
        config_override: Option<&Value>,
    ) {
        self.translation = BlockField::from_json(value);
        self.error = BlockField::Typed(String::new());
        self.retranslation_error = BlockField::Missing;
        self.vision_source = BlockField::Missing;
        self.source_translation_pending = BlockField::Missing;
        self.quality_warnings = BlockField::Typed(warnings);
        self.glossary_verbatim = verbatim.map_or(BlockField::Missing, BlockField::Typed);
        self.translation_config_override = config_override
            .cloned()
            .map_or(BlockField::Missing, BlockField::from_json);
    }

    pub(crate) fn finish_config(
        block: &mut Value,
        config: &Value,
        prior: &Value,
        page_changed: bool,
        block_id: Option<&str>,
        suppressed: bool,
    ) -> bool {
        let view = TextBlockRef(block);
        if view.edited().is_some_and(truth)
            || block_id.is_some_and(|id| view.id().and_then(Value::as_str) != Some(id))
        {
            return false;
        }
        let eligible = view.allowed(block_id, suppressed);
        let clear_error = eligible && view.retranslation_error().is_some();
        let previous_override = view.translation_config_override();
        let clear_override = block_id.is_none() && eligible && previous_override == Some(config);
        let preserve_prior = block_id.is_none()
            && page_changed
            && !eligible
            && view.translation().is_some_and(truth)
            && previous_override.is_none();
        if !clear_error && !clear_override && !preserve_prior {
            return false;
        }
        // Hidden translations did not reliably inherit a model in older pages.
        let unknown_model = suppressed || view.keeps_original();
        Self::update(block, |typed| {
            if clear_error {
                typed.retranslation_error = BlockField::Missing;
            }
            if clear_override {
                typed.translation_config_override = BlockField::Missing;
            }
            if preserve_prior {
                typed.translation_config_override = BlockField::from_json(if unknown_model {
                    Value::Null
                } else {
                    prior.clone()
                });
            }
        });
        true
    }

    pub(crate) fn record_failure(&mut self, reason: Value) {
        let truthy_text = |field: &BlockField<String>| match field {
            BlockField::Missing => false,
            BlockField::Typed(s) => !s.is_empty(),
            BlockField::Legacy(value) => truth(value),
        };
        let has_content = truthy_text(&self.translation) && !truthy_text(&self.error);
        if has_content
            || self
                .extra
                .get("dialogue_translation_complete")
                .is_some_and(truth)
        {
            self.retranslation_error = BlockField::from_json(reason);
        } else {
            self.retranslation_error = BlockField::Missing;
            self.error = BlockField::from_json(reason);
        }
    }
}

// The translation planner reads blocks many times. A projection of a borrowed
// JSON block lets it apply the same wire semantics without cloning the page.
pub(crate) struct TextBlockRef<'a>(pub &'a Value);

pub(crate) const BATCH_PROTECTION: &str = "_koma_batch_confirmation";

impl TextBlockRef<'_> {
    pub(crate) fn has_content(&self) -> bool {
        self.translation().is_some_and(truth) && !self.error().is_some_and(truth)
    }

    fn keeps_original(&self) -> bool {
        self.keep_original().and_then(Value::as_bool) == Some(true)
    }

    // This digest acknowledges one particular translation of a particular OCR box.
    pub(crate) fn translation_evidence(&self) -> String {
        let block = self.0;
        digest(
            &json!([
                self.id(),
                self.source(),
                self.translation(),
                block["box"],
                block["source_boxes"],
                block["ocr_review"]["code"],
                block["ocr_change"],
                self.vision_source(),
                self.source_translation_pending(),
                self.retranslation_error(),
                self.error(),
                self.quality_warnings(),
                block["dialogue_translation"],
                block["dialogue_member_ids"]
            ]),
            false,
        )
    }

    pub(crate) fn refresh_confirmed_translation(&self) -> bool {
        self.translation()
            .and_then(Value::as_str)
            .is_some_and(|s| !s.trim().is_empty())
            && self.0[BATCH_PROTECTION]
                .as_str()
                .or_else(|| self.0["ocr_refresh_confirmation"]["translation_evidence"].as_str())
                .is_some_and(|saved| saved == self.translation_evidence())
    }

    pub(crate) fn allowed(&self, block_id: Option<&str>, suppressed: bool) -> bool {
        !self.edited().is_some_and(truth)
            && (block_id.is_some() || !self.refresh_confirmed_translation())
            && !self.keeps_original()
            && !suppressed
            && self.0["overlay"] != "skip"
            && self.0["text_kind"] != "noise"
            && block_id.is_none_or(|id| text(self.id().unwrap_or(&Value::Null)) == id)
    }

    pub(crate) fn config_matches(&self, config: &Value, page_changed: bool) -> bool {
        !self.source_translation_pending().is_some_and(truth)
            && self
                .translation_config_override()
                .map_or(!page_changed, |prior| prior == config)
    }

    pub(crate) fn needs_translation(&self, config: &Value, page_changed: bool) -> bool {
        !self.has_content() || !self.config_matches(config, page_changed)
    }
}

pub(crate) const SHARED_HANZI_WARNING: &str = "原文与译文相同，可能为中日共用词，请核对";

pub(crate) fn whitespace(c: char) -> bool {
    c.is_whitespace() || ('\u{1c}'..='\u{1f}').contains(&c)
}
fn punctuation_or_symbol(c: char) -> bool {
    matches!(
        get_general_category(c),
        Category::ConnectorPunctuation
            | Category::DashPunctuation
            | Category::ClosePunctuation
            | Category::FinalPunctuation
            | Category::InitialPunctuation
            | Category::OpenPunctuation
            | Category::OtherPunctuation
            | Category::CurrencySymbol
            | Category::MathSymbol
            | Category::ModifierSymbol
            | Category::OtherSymbol
    )
}
pub(crate) fn normalized(value: &str, strip_symbols: bool) -> String {
    value
        .chars()
        .filter(|&c| !whitespace(c) && (!strip_symbols || !punctuation_or_symbol(c)))
        .flat_map(char::to_lowercase)
        .collect()
}

fn kana(c: char) -> bool {
    matches!(
        c,
        'ぁ'..='ゖ' | 'ゝ'..='ゟ' | 'ァ'..='ヺ' | 'ヽ'..='ヿ'
            | '\u{31f0}'..='\u{31ff}'
            | '\u{ff66}'..='\u{ff6f}' | '\u{ff71}'..='\u{ff9d}'
            | '\u{1b000}'..='\u{1b16f}'
    )
}

fn without_dialogue_punctuation(value: &str) -> String {
    const SENTENCE_MARKS: &str = "、。，．！？!?,.：:；;…‥⋯︙‼⁇⁈⁉—―\"'｡､";
    let word_character =
        |c: char| c.is_ascii_alphanumeric() || matches!(c, '０'..='９' | 'Ａ'..='Ｚ' | 'ａ'..='ｚ');
    let mut chars = value.nfc().filter(|&c| !whitespace(c)).peekable();
    let mut previous = None;
    let mut dialogue = String::new();
    while let Some(c) = chars.next() {
        // Keep punctuation in decimals, times, and Latin identifiers, as well as
        // symbols that may be part of the utterance (e.g. ー, +, %, or -).
        let next = chars.peek().copied();
        let inside_word = previous.is_some_and(word_character) && next.is_some_and(word_character);
        let decimal = matches!(c, '.' | '．')
            && next.is_some_and(|c| c.is_ascii_digit() || ('０'..='９').contains(&c));
        let quotation_or_bracket = matches!(get_general_category(c),
            Category::OpenPunctuation | Category::ClosePunctuation |
            Category::InitialPunctuation | Category::FinalPunctuation);
        if inside_word || decimal || !(quotation_or_bracket || SENTENCE_MARKS.contains(c)) {
            dialogue.push(c);
        }
        previous = Some(c);
    }
    dialogue
}

pub(crate) fn same_as_source(source: &Value, translation: &Value) -> bool {
    let (Some(source), Some(translation)) = (source.as_str(), translation.as_str()) else {
        return false;
    };
    let plain_source = normalized(source, false);
    !plain_source.is_empty()
        && (plain_source == normalized(translation, false)
            || (source.chars().any(kana)
                && without_dialogue_punctuation(source)
                    == without_dialogue_punctuation(translation)))
}

pub(crate) fn low_impact(source: &Value, has_region: bool) -> bool {
    let Some(source) = source
        .as_str()
        .filter(|s| !s.trim_matches(whitespace).is_empty())
    else {
        return false;
    };
    if has_region {
        return false;
    }
    let value: String = source.nfkc().collect();
    let value = value.trim_matches(whitespace);
    let compact: String = value
        .chars()
        .filter(|&c| !whitespace(c) && !punctuation_or_symbol(c))
        .collect();
    if compact.is_empty() {
        return value.chars().count() <= 8
            && value
                .chars()
                .all(|c| whitespace(c) || ".!?…‥！？。".contains(c));
    }
    compact.chars().count() <= 4
        && [
            "ん", "んん", "え", "えっ", "あ", "あっ", "お", "へえ", "うん", "まあ", "ふっ", "はあ",
            "ふふ",
        ]
        .contains(&compact.as_str())
}

pub(crate) fn shared_hanzi_source(source: &Value) -> bool {
    let Some(source) = source.as_str() else {
        return false;
    };
    source
        .chars()
        .any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c))
        && !source
            .chars()
            .any(|c| ('\u{3040}'..='\u{30ff}').contains(&c) || kana(c))
}

pub(crate) fn accepted_vision_echo(block: &Value) -> bool {
    array(&block["quality_warnings"])
        .iter()
        .any(|v| v == SHARED_HANZI_WARNING)
        && shared_hanzi_source(&block["source"])
        && same_as_source(&block["source"], &block["translation"])
}

pub(crate) fn exact_term<'a>(source: &'a Value, translated: &Value) -> Option<&'a str> {
    let source = source.as_str()?.trim_matches(whitespace);
    (!source.is_empty() && source == translated.as_str()?.trim_matches(whitespace)).then_some(source)
}

pub(crate) fn saved_glossary_echo(row: &Value, translated: &Value) -> bool {
    TextBlockRef(row).glossary_verbatim().and_then(Value::as_str)
        .is_some_and(|word| exact_term(&row["source"], translated) == Some(word))
}

#[cfg(test)]
mod tests;
