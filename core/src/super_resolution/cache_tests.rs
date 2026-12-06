use super::*;
use opencv::{
    core::{CV_8UC3, Mat, Scalar, Vector},
    imgcodecs::imencode,
    prelude::*,
};
use std::os::unix::fs::{PermissionsExt, symlink};

struct Fixture {
    _dir: tempfile::TempDir,
    store: Store,
    source: PathBuf,
    rendered: PathBuf,
    settings: Settings,
}

impl Fixture {
    fn new(extra_helper_action: &str) -> Result<Self> {
        let dir = tempfile::tempdir()?;
        let base = dir.path().canonicalize()?;
        let helpers = base.join("helpers");
        fs::create_dir(&helpers)?;
        let source = base.join("source.png");
        let rendered = helpers.join("rendered.png");
        fs::write(&source, png(4, 6, 15.)?)?;
        fs::write(&rendered, png(960, 1440, 17.)?)?;
        let helper = helpers.join("koma-sr-metalfx");
        fs::write(
            &helper,
            format!(
                r#"#!/bin/sh
set -eu
if [ "$1" = '--capabilities' ]; then
    echo '{{"engine":"metalfx","available":true,"presets":["standard"]}}'
    exit 0
fi
{extra_helper_action}
cp "$(dirname "$0")/rendered.png" "$4"
echo rendered >> "$(dirname "$0")/calls"
printf '{{"engine":"metalfx","width":%s,"height":%s,"elapsed_ms":0}}\n' "$6" "$8"
"#
            ),
        )?;
        fs::set_permissions(helper, fs::Permissions::from_mode(0o700))?;
        let settings = Settings {
            engine: "metalfx".into(),
            ..Settings::default()
        };
        Ok(Self {
            _dir: dir,
            store: Store::new(base.join("cache"), helpers),
            source,
            rendered,
            settings,
        })
    }

    fn generations(&self) -> Result<usize> {
        Ok(fs::read_to_string(self.store.helpers.join("calls"))?
            .lines()
            .count())
    }

    async fn prepare_read_only(&self) -> Result<PathBuf> {
        self.store
            .prepare_read_only(&self.source, &self.settings)
            .await
    }
}

fn png(width: i32, height: i32, color: f64) -> Result<Vec<u8>> {
    let mat = Mat::new_rows_cols_with_default(height, width, CV_8UC3, Scalar::all(color))?;
    let mut encoded = Vector::new();
    ensure!(
        imencode(".png", &mat, &mut encoded, &Vector::new())?,
        "encode fixture PNG"
    );
    Ok(encoded.to_vec())
}

#[tokio::test]
async fn read_only_cache_requires_both_verified_file_stamps() -> Result<()> {
    let f = Fixture::new("")?;
    let target = f.prepare_read_only().await?;
    let directory = target.parent().unwrap();
    let sidecar = directory.join("identity.json");
    let key = directory.file_name().unwrap().to_str().unwrap();
    assert!(
        !f.store
            .verification
            .lock()
            .await
            .target_hit(key, &target, &sidecar)
    );
    assert_eq!(f.prepare_read_only().await?, target);
    assert!(
        f.store
            .verification
            .lock()
            .await
            .target_hit(key, &target, &sidecar)
    );
    assert_eq!(f.prepare_read_only().await?, target);
    assert_eq!(f.generations()?, 1);

    // An edited PNG with matching dimensions and restored mtime must miss.
    let modified = fs::metadata(&target)?.modified()?;
    fs::write(&target, png(960, 1440, 140.)?)?;
    fs::File::open(&target)?.set_times(fs::FileTimes::new().set_modified(modified))?;
    assert!(
        !f.store
            .verification
            .lock()
            .await
            .target_hit(key, &target, &sidecar)
    );
    assert_eq!(f.prepare_read_only().await?, target);
    assert_eq!(fs::read(&target)?, fs::read(&f.rendered)?);
    assert_eq!(f.generations()?, 2);
    assert_eq!(f.prepare_read_only().await?, target);

    // The export path keeps validating and repairs an invalid sidecar.
    fs::write(&sidecar, b"{}")?;
    assert!(
        !f.store
            .verification
            .lock()
            .await
            .target_hit(key, &target, &sidecar)
    );
    assert_eq!(f.store.prepare(&f.source, &f.settings).await?, target);
    assert_eq!(f.generations()?, 3);
    Ok(())
}

#[tokio::test]
async fn symlinked_input_is_supported_but_cache_links_are_rejected() -> Result<()> {
    let f = Fixture::new("")?;
    let target = f.prepare_read_only().await?;
    let source_link = f.source.with_file_name("source-link.png");
    symlink(&f.source, &source_link)?;
    assert_eq!(
        f.store.prepare_read_only(&source_link, &f.settings).await?,
        target
    );

    fs::remove_file(&target)?;
    symlink(&f.rendered, &target)?;
    assert!(f.prepare_read_only().await.is_err());
    assert!(fs::symlink_metadata(&target)?.is_symlink());
    fs::remove_file(&target)?;
    fs::copy(&f.rendered, &target)?;

    let sidecar = target.with_file_name("identity.json");
    let external = f.source.with_file_name("other-identity.json");
    fs::rename(&sidecar, &external)?;
    symlink(&external, &sidecar)?;
    assert!(f.store.prepare(&source_link, &f.settings).await.is_err());
    assert!(fs::symlink_metadata(&sidecar)?.is_symlink());
    assert_eq!(f.generations()?, 1);
    Ok(())
}

#[tokio::test]
async fn changing_source_during_inference_does_not_publish() -> Result<()> {
    let f = Fixture::new(r#"printf changed >> "$2""#)?;
    let error = f.prepare_read_only().await.unwrap_err();
    assert!(error.to_string().contains("原文件发生变化"));
    for directory in fs::read_dir(&f.store.root)? {
        let directory = directory?.path();
        assert!(!directory.join("effective.png").exists());
        assert!(!directory.join("identity.json").exists());
    }
    Ok(())
}

#[tokio::test]
async fn concurrent_stores_only_generate_one_target() -> Result<()> {
    let f = Fixture::new("sleep 0.2")?;
    let other = Store::new(f.store.root.clone(), f.store.helpers.clone());
    let (a, b) = tokio::join!(
        f.prepare_read_only(),
        other.prepare_read_only(&f.source, &f.settings)
    );
    assert_eq!(a?, b?);
    assert_eq!(f.generations()?, 1);
    Ok(())
}

#[tokio::test]
async fn changing_source_or_helper_selects_a_new_identity() -> Result<()> {
    use std::io::Write;

    let f = Fixture::new("")?;
    let first = f.prepare_read_only().await?;
    assert_eq!(f.prepare_read_only().await?, first);
    fs::write(&f.source, png(4, 6, 199.)?)?;
    let second = f.prepare_read_only().await?;
    assert_ne!(second, first);
    assert_eq!(f.prepare_read_only().await?, second);

    fs::OpenOptions::new()
        .append(true)
        .open(f.store.helpers.join("koma-sr-metalfx"))?
        .write_all(b"\n# new helper contents\n")?;
    let third = f.prepare_read_only().await?;
    assert_ne!(third, second);
    assert_eq!(f.generations()?, 3);
    Ok(())
}
