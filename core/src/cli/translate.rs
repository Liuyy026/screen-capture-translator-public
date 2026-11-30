use anyhow::Result;
use serde_json::json;

pub(crate) async fn translate(args: crate::TranslateArgs) -> Result<()> {
    let crate::TranslateArgs {
        vision,
        cache,
        destination,
        image,
        previous_image,
        status,
        metrics,
        model,
        provider,
        base_url,
        unit,
        batch_size,
        block_id,
    } = args;
    let mut page = serde_json::from_slice(&std::fs::read(cache)?)?;
    let service =
        crate::translate::client::TranslationService::new(&provider, base_url.as_deref(), None)?;
    // Empty, skipped and fully edited pages intentionally need no
    // translation checkpoints, but still have a valid destination.
    crate::store::persistence::atomic_json(&destination, &page)?;
    let options = crate::translate::pipeline::Options {
        model: &model,
        unit: &unit,
        batch_size,
        block_id: block_id.as_deref(),
        image: image.as_deref(),
    };
    let mut observer = crate::translate::pipeline::FileObserver {
        destination: &destination,
        status: status.as_deref(),
        metrics: metrics.as_deref(),
    };
    let outcome = if vision {
        crate::translate::vision::translate(
            &mut page,
            image.as_deref().expect("clap requires image"),
            image.as_deref(),
            previous_image.as_deref(),
            &model,
            &service,
            block_id.as_deref(),
            &mut observer,
        )
        .await
    } else {
        crate::translate::pipeline::translate(&mut page, &service, &options, &mut observer).await
    };
    match outcome {
        Ok(()) => println!("{}", json!({"ok":true,"cache":destination})),
        Err(e) => {
            println!(
                "{}",
                json!({"ok":false,"cache":destination,"error":service.safe_error(e)})
            );
            std::process::exit(1);
        }
    }
    Ok(())
}

pub(crate) async fn list_models(provider: String, base_url: Option<String>) -> Result<()> {
    let reply = match crate::translate::client::TranslationService::new(
        &provider,
        base_url.as_deref(),
        None,
    ) {
        Ok(service) => service.list_models().await,
        Err(e) => Err(e),
    };
    match reply {
        Ok(models) => println!("{}", json!({"ok":true,"models":models})),
        Err(e) => {
            println!("{}", json!({"ok":false,"error":e.to_string()}));
            std::process::exit(1);
        }
    }
    Ok(())
}
