//! Legacy wire shapes at the translation state-machine boundary.
use super::*;

#[test]
fn accepted_translation_preserves_opaque_fields_and_their_order() -> Result<()> {
    let mut block: Value = serde_json::from_str(r#"{
        "old_detector":{"points":[1,null,3.125],"extra":false},
        "translation":"旧译","id":"a","quality_warnings":null,
        "user_extension":["原样",{"enabled":0}],"source":"ひみつ",
        "retranslation_error":"超时","vision_source":"候选原文",
        "edited":0,"keep_original":null,"source_translation_pending":1,
        "translation_config_override":null,"error":"旧错误","later_field":false
    }"#)?;
    let mut expected = block.clone();
    expected["translation"] = json!("秘密");
    expected["error"] = json!("");
    expected["quality_warnings"] = json!([]);
    for key in ["retranslation_error", "vision_source", "source_translation_pending", "translation_config_override"] {
        expected.as_object_mut().unwrap().shift_remove(key);
    }
    accept_block(&mut block, &json!("秘密"), &json!({"model":"same"}), false, &[]);
    assert_eq!(serde_json::to_string(&block)?, serde_json::to_string(&expected)?);
    Ok(())
}

#[test]
fn legacy_flags_and_missing_overrides_keep_their_distinct_meanings() {
    let mut block = json!({"id":"a","source":"これは？","translation":"这是什么？","edited":0,
        "error":null,"keep_original":1,"quality_warnings":null,"old_style":{"y":2,"x":1}});
    let config = json!({"provider":"test"});
    assert!(allowed(&block, None));
    assert!(!needs_translation(&block, &config, false));
    block["translation_config_override"] = Value::Null;
    assert!(needs_translation(&block, &config, false));
    block["translation_config_override"] = config.clone();
    assert!(!needs_translation(&block, &config, true));
    let original = block.clone();
    record_failure(&mut block, &json!("中断"));
    assert_eq!(block["translation"], original["translation"]);
    assert!(block["error"].is_null());
    assert_eq!(block["retranslation_error"], "中断");
    block.as_object_mut().unwrap().shift_remove("retranslation_error");
    assert_eq!(block.to_string(), original.to_string());
    for flag in [json!(1), json!("yes"), json!(["legacy"])] {
        block["edited"] = flag;
        assert!(!allowed(&block, Some("a")));
    }
    block["edited"] = json!(false);
    block["keep_original"] = json!(true);
    assert!(!allowed(&block, Some("a")));
}

#[test]
fn reading_a_confirmed_block_does_not_change_its_receipt() {
    let mut block = json!({"extension":null,"id":"a","source":"どうぞ","translation":"请用",
        "ocr_review":{"code":"review","status":"suspect"},"ocr_confirmed":true,"edited":false});
    let evidence = translation_evidence(&block);
    block["ocr_refresh_confirmation"] = json!({"translation_evidence": evidence});
    let before = block.to_string();
    assert!(!allowed(&block, None));
    assert!(allowed(&block, Some("a")));
    assert_eq!(before, block.to_string());
    assert_eq!(evidence, translation_evidence(&block));
}
