use anyhow::Result;

pub(crate) async fn serve(args: crate::ServeArgs) -> Result<()> {
    let crate::ServeArgs {
        cache_root,
        assets_root,
        seed_root,
        python,
        worker,
        weights,
        ollama,
    } = args;
    crate::server::serve(crate::runtime::Runtime::new(
        &cache_root,
        &assets_root,
        seed_root.as_deref(),
        &python,
        &worker,
        &weights,
        ollama,
    )?)
    .await?;
    Ok(())
}
