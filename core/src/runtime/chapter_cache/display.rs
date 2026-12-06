//! Ownership travels with the disposable file, including when the quota sweep evicts it.
//! The original flat hash names and versioned display renderer remain compatible.
use super::{PageImage, directory, regular_file};
use crate::runtime::{display_cache::Store, page_source};
use crate::store::cache_policy::hex_key;
use anyhow::Result;
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    ffi::CStr,
    fs::{self, File},
    io::Read,
    os::fd::AsRawFd,
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};

const TEXT: &CStr = c"user.koma.source.text";
const VISION: &CStr = c"user.koma.source.vision";

fn attribute(mode: &str) -> &'static CStr {
    if mode == "vision" { VISION } else { TEXT }
}

fn owner(file: &File, name: &CStr) -> Option<String> {
    let mut value = [0u8; 64];
    // The buffer lives through the call; the descriptor was opened with O_NOFOLLOW.
    #[cfg(target_os = "macos")]
    let size = unsafe {
        libc::fgetxattr(
            file.as_raw_fd(),
            name.as_ptr(),
            value.as_mut_ptr().cast(),
            value.len(),
            0,
            0,
        )
    };
    #[cfg(not(target_os = "macos"))]
    let size = unsafe {
        libc::fgetxattr(
            file.as_raw_fd(),
            name.as_ptr(),
            value.as_mut_ptr().cast(),
            value.len(),
        )
    };
    if size != 64 {
        return None;
    }
    std::str::from_utf8(&value)
        .ok()
        .filter(|s| hex_key(s))
        .map(str::to_owned)
}

fn tag(path: &Path, digest: &str, mode: &str) -> Result<()> {
    let Some(file) = regular_file(path)? else {
        return Ok(());
    };
    let name = attribute(mode);
    if owner(&file, name).as_deref() == Some(digest) {
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    let code = unsafe {
        libc::fsetxattr(
            file.as_raw_fd(),
            name.as_ptr(),
            digest.as_ptr().cast(),
            digest.len(),
            0,
            0,
        )
    };
    #[cfg(not(target_os = "macos"))]
    let code = unsafe {
        libc::fsetxattr(
            file.as_raw_fd(),
            name.as_ptr(),
            digest.as_ptr().cast(),
            digest.len(),
            0,
        )
    };
    if code != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}

// Frozen legacy detector identity from display_cache.rs. That source itself is
// part of every display JSON key. The parity test uses Store::save_mask.
fn mask_key(store: &Store, image: &[u8]) -> Result<String> {
    let mut digest = Sha256::new();
    digest.update(b"koma-native-ctd-mask-v1\0");
    digest.update(image);
    digest.update(include_bytes!("../../models/images.rs"));
    digest.update(include_bytes!("../../../python/model_worker.py"));
    digest.update(include_bytes!("../../image/codec.rs"));
    let model = store.weights.join("comictextdetector.pt").canonicalize()?;
    let metadata = fs::metadata(&model)?;
    digest.update(model.to_string_lossy().as_bytes());
    digest.update(metadata.len().to_le_bytes());
    digest.update(
        metadata
            .modified()?
            .duration_since(UNIX_EPOCH)?
            .as_nanos()
            .to_le_bytes(),
    );
    Ok(format!("{:x}", digest.finalize()))
}

fn mode(cache: &Path) -> &'static str {
    if cache
        .parent()
        .and_then(Path::file_name)
        .is_some_and(|name| name == "vision-v1")
    {
        "vision"
    } else {
        "text"
    }
}
impl Store {
    pub(crate) fn remember_page(&self, key: &str, cache: &Path) {
        if let Some(digest) = cache
            .file_stem()
            .and_then(|s| s.to_str())
            .filter(|s| hex_key(s))
        {
            let _ = tag(
                &self.root.join("pages").join(format!("{key}.json")),
                digest,
                mode(cache),
            );
        }
    }
    pub(crate) fn remember_mask(&self, pixels: &[u8], cache: &Path) {
        if let Some(digest) = cache
            .file_stem()
            .and_then(|s| s.to_str())
            .filter(|s| hex_key(s))
            && let Ok(key) = mask_key(self, pixels)
        {
            let _ = tag(
                &self.root.join("masks").join(format!("{key}.png")),
                digest,
                mode(cache),
            );
        }
    }
}

#[derive(Default, Clone)]
pub(super) struct Matches {
    pub pages: HashSet<PathBuf>,
    pub masks: HashSet<PathBuf>,
}

#[derive(Clone, Copy, Default, PartialEq)]
pub(super) enum Search {
    #[default]
    Presence,
    AllMatches,
}

#[derive(Default)]
pub(super) struct Index {
    search: Search,
    owners: HashMap<(String, &'static str), Matches>,
    untagged_pages: HashSet<PathBuf>,
    untagged_masks: HashSet<PathBuf>,
}

impl Index {
    pub fn read(store: &Store, search: Search) -> Result<Self> {
        anyhow::ensure!(directory(&store.root)?, "显示缓存目录不可用");
        let mut index = Self {
            search,
            ..Default::default()
        };
        for (folder, ext) in [("pages", "json"), ("masks", "png")] {
            let root = store.root.join(folder);
            if !directory(&root)? {
                continue;
            }
            for entry in fs::read_dir(root)? {
                let entry = entry?;
                let path = entry.path();
                if path.extension().and_then(|s| s.to_str()) != Some(ext)
                    || !path
                        .file_stem()
                        .and_then(|s| s.to_str())
                        .is_some_and(hex_key)
                    || !entry.file_type()?.is_file()
                {
                    continue;
                }
                let Some(file) = regular_file(&path)? else {
                    continue;
                };
                let mut claimed = false;
                for mode in ["text", "vision"] {
                    if let Some(digest) = owner(&file, attribute(mode)) {
                        let matched = index.owners.entry((digest, mode)).or_default();
                        if folder == "pages" {
                            matched.pages.insert(path.clone());
                        } else {
                            matched.masks.insert(path.clone());
                        }
                        claimed = true;
                    }
                }
                if !claimed {
                    if folder == "pages" {
                        index.untagged_pages.insert(path);
                    } else {
                        index.untagged_masks.insert(path);
                    }
                }
            }
        }
        Ok(index)
    }

    pub fn owned(&self, digest: &str, mode: &'static str) -> Matches {
        self.owners
            .get(&(digest.to_owned(), mode))
            .cloned()
            .unwrap_or_default()
    }

    pub fn needs_mask_match(&self, digest: &str) -> bool {
        !self.untagged_masks.is_empty()
            && (self.search == Search::AllMatches
                || ["text", "vision"].iter().all(|mode| {
                    self.owners
                        .get(&(digest.to_owned(), *mode))
                        .is_none_or(|m| m.masks.is_empty())
                }))
    }

    pub fn raw_mask(&self, store: &Store, pixels: &[u8], result: &mut Matches) -> Result<()> {
        if self.untagged_masks.is_empty() {
            return Ok(());
        }
        let Ok(key) = mask_key(store, pixels) else {
            return Ok(());
        };
        let path = store.root.join("masks").join(format!("{key}.png"));
        if self.untagged_masks.contains(&path) {
            result.masks.insert(path);
        }
        Ok(())
    }

    pub fn revision(
        &self,
        store: &Store,
        image: &mut PageImage<'_>,
        mut file: File,
        result: &mut Matches,
    ) -> Result<()> {
        let other = ["text", "vision"].map(|m| self.owners.get(&(image.digest.to_owned(), m)));
        let unmatched_pages = (self.search == Search::AllMatches || result.pages.is_empty())
            && (!self.untagged_pages.is_empty()
                || other
                    .iter()
                    .flatten()
                    .any(|m| !m.pages.is_subset(&result.pages)));
        let unmatched_masks = self.needs_mask_match(image.digest);
        if !unmatched_pages && !unmatched_masks {
            return Ok(());
        }
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)?;
        if unmatched_pages && let Ok(key) = store.key(image.bytes()?, &bytes) {
            let path = store.root.join("pages").join(format!("{key}.json"));
            if self.untagged_pages.contains(&path)
                || other.iter().flatten().any(|m| m.pages.contains(&path))
            {
                result.pages.insert(path);
            }
        }
        if unmatched_masks
            && let Ok(page) = serde_json::from_slice::<serde_json::Value>(&bytes)
            && page["layout_provenance"]["version"] == 1
            && let Ok(canvas) = page_source::source_canvas(&page, image.bytes()?)
        {
            self.raw_mask(store, &canvas, result)?;
        }
        Ok(())
    }
}

pub(super) fn remember_retained(matches: &Matches, digest: &str, mode: &str) -> Result<()> {
    for path in matches.pages.iter().chain(&matches.masks) {
        tag(path, digest, mode)?;
    }
    Ok(())
}

/// Keep the other mode's shared render reachable when its input bytes match.
pub(super) fn keep_shared(path: &Path, digest: &str, kept: &str, cleared: &str) -> Result<()> {
    tag(path, digest, kept)?;
    let Some(file) = regular_file(path)? else {
        return Ok(());
    };
    let name = attribute(cleared);
    if owner(&file, name).as_deref() == Some(digest) {
        #[cfg(target_os = "macos")]
        let code = unsafe { libc::fremovexattr(file.as_raw_fd(), name.as_ptr(), 0) };
        #[cfg(not(target_os = "macos"))]
        let code = unsafe { libc::fremovexattr(file.as_raw_fd(), name.as_ptr()) };
        if code != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
    }
    Ok(())
}
