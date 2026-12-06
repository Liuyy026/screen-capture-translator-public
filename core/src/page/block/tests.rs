use super::*;

#[test]
fn known_fields_and_unknown_payloads_round_trip_in_wire_order() -> anyhow::Result<()> {
    let original: Value = serde_json::from_str(
        r#"{
        "plugin":{"z":[null,0,true],"a":2},"id":"13","keep_original":false,
        "source":"はい","translation":"嗯","quality_warnings":["warn"],
        "edited":true,"error":"","tail":null,"translation_config_override":{"v":1}
    }"#,
    )?;
    let typed: TextBlock = serde_json::from_value(original.clone())?;
    assert_eq!(typed.id, BlockField::Typed("13".to_owned()));
    assert_eq!(typed.edited, BlockField::Typed(true));
    assert_eq!(
        typed.quality_warnings,
        BlockField::Typed(vec!["warn".into()])
    );
    assert!(matches!(
        typed.translation_config_override,
        BlockField::Typed(_)
    ));
    assert_eq!(typed.vision_source, BlockField::Missing);
    assert_eq!(
        typed.extra.keys().map(String::as_str).collect::<Vec<_>>(),
        ["plugin", "tail"]
    );
    assert_eq!(
        serde_json::to_string(&typed)?,
        serde_json::to_string(&original)?
    );

    for raw in [
        json!({"error":99, "id":null, "edited":"false", "source": {"x":2,"b":0}, "retranslation_error":[],
            "keep_original":1, "quality_warnings":["text", false], "translation_config_override":null}),
        json!({"extra":null,"edited":0,"id":2,"quality_warnings":null,"translation":["legacy"]}),
        json!({}),
    ] {
        let parsed: TextBlock = serde_json::from_value(raw.clone())?;
        assert_eq!(serde_json::to_string(&parsed)?, raw.to_string());
        assert_eq!(
            matches!(parsed.translation_config_override, BlockField::Missing),
            raw.get("translation_config_override").is_none()
        );
        if raw.get("translation_config_override") == Some(&Value::Null) {
            assert_eq!(
                parsed.translation_config_override,
                BlockField::Legacy(Value::Null)
            );
        }
    }
    Ok(())
}

#[test]
fn accepted_translation_adds_new_fields_in_the_existing_wire_order() {
    let mut raw = json!({"plugin":{"custom":12}, "source":"守月", "id":"1"});
    let mut expected = raw.clone();
    let config = json!({"model":"test"});
    for (key, value) in [
        ("translation", json!("守月")),
        ("error", json!("")),
        ("quality_warnings", json!([])),
        ("glossary_verbatim", json!("守月")),
        ("translation_config_override", config.clone()),
    ] {
        expected[key] = value;
    }
    TextBlock::update(&mut raw, |block| {
        block.accept_translation(json!("守月"), vec![], Some("守月".into()), Some(&config))
    });
    assert_eq!(raw.to_string(), expected.to_string());
}

#[test]
fn failures_keep_historical_truthy_text_and_dialogues_visible() {
    for (translation, error, complete, retained) in [
        (json!(2), json!(null), json!(false), true),
        (json!(["legacy"]), json!([]), json!(false), true),
        (json!(""), json!(null), json!({"valid":true}), true),
        (json!(0), json!(null), json!(false), false),
        (json!("old"), json!("old error"), json!([]), false),
    ] {
        let mut block = json!({"translation":translation, "error":error, "retranslation_error":null,
            "dialogue_translation_complete":complete, "custom":false});
        let original = block.clone();
        TextBlock::update(&mut block, |b| b.record_failure(json!("失败")));
        assert_eq!(block["translation"], original["translation"]);
        assert_eq!(block["custom"], false);
        if retained {
            assert_eq!(block["error"], original["error"]);
            assert_eq!(block["retranslation_error"], "失败");
        } else {
            assert_eq!(block["error"], "失败");
            assert!(block.get("retranslation_error").is_none());
        }
    }
}
