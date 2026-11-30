//! Pure text and translation predicates for page blocks.
use crate::compat::array;
use serde_json::Value;
use unicode_general_category::{GeneralCategory as Category, get_general_category};
use unicode_normalization::UnicodeNormalization;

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
    row["glossary_verbatim"].as_str().is_some_and(|word| exact_term(&row["source"], translated) == Some(word))
}
