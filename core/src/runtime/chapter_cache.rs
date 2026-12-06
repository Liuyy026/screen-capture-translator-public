//! Explicit chapter cache inspection and removal. Paths come only from original
//! image content and Runtime's cache roots. Each mode retains its own import policy.
pub(crate) mod display;

use super::{Runtime, page_source::Original};
use crate::store::{cache_policy::hex_key, persistence};
use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File, OpenOptions},
    io::{ErrorKind, Read},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

const MODES: [&str; 2] = ["text", "vision"];
const BLOCKED: &[u8] = b"koma-explicit-clear-v1\n";

fn directory(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(meta.is_dir(), "缓存目录无效：{}", path.display());
            Ok(true)
        }
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e.into()),
    }
}

fn regular_file(path: &Path) -> Result<Option<File>> {
    match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
    {
        Ok(file) => {
            ensure!(
                file.metadata()?.is_file(),
                "缓存项不是普通文件：{}",
                path.display()
            );
            Ok(Some(file))
        }
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e).with_context(|| format!("无法安全读取缓存：{}", path.display())),
    }
}

fn original_bytes(path: &Path) -> Result<Vec<u8>> {
    let mut file = regular_file(path)?.context("无法读取漫画原图")?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    Ok(bytes)
}

// Most reads only need the digest and the seed path. Legacy display keys include
// the original bytes. Load those once for all modes and revisions of this page.
struct PageImage<'a> {
    original: Original<'a>,
    digest: &'a str,
    loaded: Option<Vec<u8>>,
}

impl<'a> PageImage<'a> {
    fn new(original: Original<'a>, digest: &'a str) -> Self {
        Self {
            original,
            digest,
            loaded: None,
        }
    }

    fn seed_source(&self) -> Original<'_> {
        self.loaded
            .as_deref()
            .map_or(self.original, Original::Bytes)
    }

    fn bytes(&mut self) -> Result<&[u8]> {
        match self.original {
            Original::Bytes(bytes) => Ok(bytes),
            Original::Path(path) => {
                if self.loaded.is_none() {
                    let bytes = original_bytes(path)?;
                    ensure!(
                        format!("{:x}", Sha256::digest(&bytes)) == self.digest,
                        "检查期间原图已变更，请重新检查。"
                    );
                    self.loaded = Some(bytes);
                }
                Ok(self.loaded.as_deref().expect("original bytes loaded"))
            }
        }
    }
}

pub(super) fn seed_blocked(cache: &Path) -> Result<bool> {
    let Some(file) = regular_file(&cache.with_extension("no-seed"))? else {
        return Ok(false);
    };
    let mut bytes = Vec::new();
    file.take(BLOCKED.len() as u64 + 1)
        .read_to_end(&mut bytes)?;
    ensure!(bytes == BLOCKED, "页面缓存的导入标记无效。");
    Ok(true)
}

#[derive(Deserialize)]
struct Request {
    pages: Vec<String>,
    #[serde(default)]
    modes: Vec<String>,
    #[serde(default)]
    clear_display: bool,
    expected_hashes: Option<Vec<Option<String>>>,
}

#[derive(Default)]
struct ModeFiles {
    cache: PathBuf,
    active: bool,
    seeded: bool,
    history_exists: bool,
    history: Vec<PathBuf>,
    display: display::Matches,
}

impl ModeFiles {
    fn payload(&self) -> Value {
        json!({"cache":self.cache,"cached":self.active,"history":self.history_exists,
            "seeded":self.seeded,"display":!self.display.pages.is_empty()})
    }
    fn has_data(&self) -> bool {
        self.active || self.seeded || self.history_exists
    }
}

struct PageFiles {
    modes: [ModeFiles; 2],
    masks: HashSet<PathBuf>,
}
impl PageFiles {
    fn payload(&self, image: &str, digest: &str) -> Value {
        json!({"image":image,"source_hash":digest,"text":self.modes[0].payload(),"vision":self.modes[1].payload(),
            "mask":!self.masks.is_empty(),"display":!self.masks.is_empty() || self.modes.iter().any(|m| !m.display.pages.is_empty())})
    }
}

#[derive(Default)]
struct Removed {
    entries: usize,
    pages: HashSet<String>,
    paths: HashSet<PathBuf>,
    errors: Vec<String>,
}
impl Removed {
    fn unlink(&mut self, file: &Path, digest: &str, cache: Option<&Path>) -> Result<()> {
        if regular_file(file)?.is_some() {
            fs::remove_file(file).with_context(|| format!("无法清除 {}", file.display()))?;
            self.entries += 1;
            self.pages.insert(digest.to_owned());
            if let Some(path) = cache {
                self.paths.insert(path.to_owned());
            }
        }
        Ok(())
    }
}

impl Runtime {
    fn inspect_mode(
        &self,
        image: &mut PageImage<'_>,
        mode: &'static str,
        index: &display::Index,
    ) -> Result<ModeFiles> {
        let digest = image.digest;
        let root = self.cache_directory(mode)?;
        let cache = root.join(format!("{digest}.json"));
        // A missing vision directory is valid; it can still derive a read-only text seed.
        directory(&root)?;
        let mut result = ModeFiles {
            display: index.owned(digest, mode),
            cache: cache.clone(),
            ..Default::default()
        };
        if let Some(file) = regular_file(&cache)? {
            result.active = true;
            index.revision(&self.display, image, file, &mut result.display)?;
        } else {
            result.seeded = self.has_chapter_seed(image.seed_source(), mode, &cache)?;
        }
        let history = cache.with_extension("ocr-history");
        result.history_exists = directory(&history)?;
        if result.history_exists {
            for entry in fs::read_dir(&history)? {
                let entry = entry?;
                let path = entry.path();
                let name = entry.file_name();
                ensure!(
                    entry.file_type()?.is_file(),
                    "历史目录中有未知项目，已保留：{}",
                    path.display()
                );
                if name != "previous.json" {
                    ensure!(
                        name.to_str()
                            .and_then(|s| s.strip_suffix(".json"))
                            .is_some_and(hex_key),
                        "历史目录中有未知文件，已保留：{}",
                        path.display()
                    );
                    if let Some(file) = regular_file(&path)? {
                        index.revision(&self.display, image, file, &mut result.display)?;
                    }
                }
                result.history.push(path);
            }
        }
        Ok(result)
    }

    fn original_path(&self, image: &str) -> Result<PathBuf> {
        let path = Path::new(image)
            .canonicalize()
            .context("无法定位漫画原图")?;
        ensure!(
            ![&self.cache_root, &self.display.root, &self.sr.root]
                .iter()
                .any(|root| path.starts_with(root))
                && !self
                    .seed_root
                    .as_ref()
                    .is_some_and(|root| path.starts_with(root)),
            "请选择原始漫画图片。"
        );
        Ok(path)
    }

    fn inspect_files(
        &self,
        image: &mut PageImage<'_>,
        index: &display::Index,
    ) -> Result<PageFiles> {
        // Validate both parents before reader-side fallback may look into the other mode.
        ensure!(
            directory(&self.cache_root)? && directory(&self.display.root)?,
            "缓存根目录不可用"
        );
        directory(&self.cache_directory("vision")?)?;
        let text = self.inspect_mode(image, "text", index)?;
        let vision = self.inspect_mode(image, "vision", index)?;
        let mut shared = display::Matches::default();
        if index.needs_mask_match(image.digest) {
            index.raw_mask(&self.display, image.bytes()?, &mut shared)?;
        }
        shared.masks.extend(
            text.display
                .masks
                .iter()
                .chain(&vision.display.masks)
                .cloned(),
        );
        Ok(PageFiles {
            modes: [text, vision],
            masks: shared.masks,
        })
    }

    fn unreadable_row(image: &str) -> Value {
        let empty = ModeFiles::default().payload();
        json!({"image": image, "source_hash": null, "text":empty, "vision":empty, "display":false,"mask":false})
    }

    fn inspect_summary(&self, request: &Request) -> Result<Value> {
        let index = display::Index::read(&self.display, display::Search::Presence)?;
        let mut pages = Vec::new();
        let mut errors = Vec::new();
        let mut unique = HashMap::<String, Value>::new();
        for image in &request.pages {
            let result = self.original_path(image).and_then(|path| {
                let stamp = persistence::FileStamp::read(&path)?;
                let digest = persistence::read_only_digest(&path)?;
                if let Some(row) = unique.get(&digest) {
                    let mut row = row.clone();
                    row["image"] = json!(image);
                    return Ok(row);
                }
                let mut original = PageImage::new(Original::Path(&path), &digest);
                let row = self
                    .inspect_files(&mut original, &index)?
                    .payload(image, &digest);
                ensure!(
                    persistence::FileStamp::read(&path)? == stamp,
                    "检查期间原图已变更，请重新检查。"
                );
                unique.insert(digest, row.clone());
                Ok(row)
            });
            let row = result.unwrap_or_else(|error| {
                errors.push(format!("{image}：{error:#}"));
                Self::unreadable_row(image)
            });
            pages.push(row);
        }
        let count = |mode: &str| {
            pages
                .iter()
                .filter(|row| row[mode]["cached"] == true)
                .count()
        };
        Ok(
            json!({"pages":pages,"errors":errors,"cached_pages":{"text":count("text"),"vision":count("vision")}}),
        )
    }

    fn clear_files(
        &self,
        files: PageFiles,
        digest: &str,
        request: &Request,
        removed: &mut Removed,
    ) -> Result<()> {
        let retained = MODES
            .into_iter()
            .zip(&files.modes)
            .filter(|(mode, _)| !request.modes.iter().any(|m| m == mode))
            .flat_map(|(_, state)| state.display.pages.iter())
            .collect::<HashSet<_>>();
        for (mode, state) in MODES.into_iter().zip(&files.modes) {
            if !request.modes.iter().any(|m| m == mode) {
                continue;
            }
            let cache = &state.cache;
            if !request.clear_display {
                // Legacy files have no embedded owner. Retain their association after
                // deleting the only remaining copy of the OCR bytes used to name them.
                display::remember_retained(&state.display, digest, mode)?;
            }
            if state.has_data() {
                if !seed_blocked(cache)? {
                    persistence::create_page_bytes(&cache.with_extension("no-seed"), BLOCKED)?;
                    removed.paths.insert(cache.clone());
                    if state.seeded {
                        removed.pages.insert(digest.to_owned());
                    }
                }
                removed.unlink(cache, digest, Some(cache))?;
                for path in &state.history {
                    removed.unlink(path, digest, Some(cache))?;
                }
                let history = cache.with_extension("ocr-history");
                if state.history_exists {
                    fs::remove_dir(&history)?;
                    removed.pages.insert(digest.to_owned());
                    removed.paths.insert(cache.clone());
                }
            }
            if request.clear_display {
                for path in &state.display.pages {
                    if retained.contains(path) {
                        display::keep_shared(
                            path,
                            digest,
                            if mode == "text" { "vision" } else { "text" },
                            mode,
                        )?;
                    } else {
                        removed.unlink(path, digest, None)?;
                    }
                }
            }
        }
        for path in &files.masks {
            if request.clear_display {
                removed.unlink(path, digest, None)?;
            } else {
                // A legacy mask can be based on this page's historical enlarged canvas.
                let matched = display::Matches {
                    masks: [path.clone()].into_iter().collect(),
                    ..Default::default()
                };
                display::remember_retained(&matched, digest, &request.modes[0])?;
            }
        }
        Ok(())
    }

    pub(crate) async fn chapter_cache(&self, value: &Value) -> Result<Value> {
        let request: Request = serde_json::from_value(value.clone())?;
        ensure!(
            request.pages.iter().all(|p| !p.is_empty()),
            "漫画图片路径无效"
        );
        if value["op"] == "inspect_chapter_cache" {
            let _activity = self.cache_policy.activity().await?;
            return self.inspect_summary(&request);
        }
        ensure!(
            !request.modes.is_empty() && request.modes.iter().all(|m| MODES.contains(&m.as_str())),
            "请选择需要清除的翻译模式"
        );
        if let Some(hashes) = &request.expected_hashes {
            ensure!(
                hashes.len() == request.pages.len() && hashes.iter().flatten().all(|h| hex_key(h)),
                "原图核对信息无效"
            );
        }
        let _exclusive = self.cache_policy.exclusive_activity().await?;
        let index = display::Index::read(&self.display, display::Search::AllMatches)?;
        let mut aliases = HashMap::<String, usize>::new();
        let mut removed = Removed::default();
        for (i, image) in request.pages.iter().enumerate() {
            let result = (|| -> Result<()> {
                let bytes = original_bytes(&self.original_path(image)?)?;
                let digest = format!("{:x}", Sha256::digest(&bytes));
                ensure!(
                    request
                        .expected_hashes
                        .as_ref()
                        .is_none_or(|hashes| hashes[i].as_ref() == Some(&digest)),
                    "确认后原图已变更，请重新检查。"
                );
                let count = aliases.entry(digest.clone()).or_default();
                *count += 1;
                if *count > 1 {
                    return Ok(());
                }
                let mut original = PageImage::new(Original::Bytes(&bytes), &digest);
                let files = self.inspect_files(&mut original, &index)?;
                let mut writers = Vec::new();
                // The exclusive maintenance lock excludes all daemon activities. Also
                // coordinate standalone page writers, using the usual vision/text order.
                // An uncached page or unchecked mode needs no new lock sidecar.
                for (mode, state) in MODES.into_iter().zip(&files.modes).rev() {
                    if request.modes.iter().any(|m| m == mode) && state.has_data() {
                        writers.push(
                            self.cache_policy
                                .try_lock_page(&state.cache)?
                                .context("页面正在写入，请稍后重试。")?,
                        );
                    }
                }
                self.clear_files(files, &digest, &request, &mut removed)
            })();
            if let Err(e) = result {
                removed.errors.push(format!("{image}：{e:#}"));
            }
        }
        // Keep receipts for committed changes even if a subsequent scan fails.
        let summary = self.inspect_summary(&request).unwrap_or_else(|error| {
            let rows = request
                .pages
                .iter()
                .map(|p| Self::unreadable_row(p))
                .collect::<Vec<_>>();
            let message = format!("无法重新检查章节缓存：{error:#}");
            removed.errors.push(message.clone());
            json!({"pages":rows,"cached_pages":{"text":0,"vision":0},"errors":[message]})
        });
        Ok(
            json!({"removed_pages":removed.pages.iter().filter_map(|d|aliases.get(d)).sum::<usize>(),"removed_entries":removed.entries,"affected_cache_paths":removed.paths,
            "summary":summary,"errors":removed.errors}),
        )
    }
}

#[cfg(test)]
mod tests;
