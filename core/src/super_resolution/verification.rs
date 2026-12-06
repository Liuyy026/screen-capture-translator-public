use anyhow::{Result, ensure};
use opencv::{imgcodecs::IMREAD_COLOR, prelude::*};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::VecDeque,
    fs::{self, File, OpenOptions},
    io::{self, Read},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

use crate::store::persistence::{FileStamp, read_only_digest};

const VERIFIED_LIMIT: usize = 128;
const SIDECAR_LIMIT: u64 = 1024 * 1024;

pub(super) fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn read_stable<T>(
    path: &Path,
    read: impl FnOnce(&mut File, u64) -> Result<T>,
) -> Result<(T, FileStamp)> {
    let stamp = FileStamp::read(path)?;
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let metadata = file.metadata()?;
    ensure!(
        FileStamp::from_metadata(&metadata)? == stamp,
        "校验期间文件发生变化"
    );
    let result = read(&mut file, metadata.len())?;
    ensure!(
        FileStamp::from_metadata(&file.metadata()?)? == stamp && FileStamp::read(path)? == stamp,
        "校验期间文件发生变化"
    );
    Ok((result, stamp))
}

fn file_bytes(path: &Path, limit: Option<u64>) -> Result<(Vec<u8>, FileStamp)> {
    read_stable(path, |file, length| {
        ensure!(
            limit.is_none_or(|limit| length <= limit),
            "增强缓存清单超过大小限制"
        );
        let mut bytes = Vec::new();
        file.take(length).read_to_end(&mut bytes)?;
        ensure!(bytes.len() as u64 == length, "校验期间文件长度发生变化");
        Ok(bytes)
    })
}

fn image_size(bytes: &[u8]) -> Result<(u32, u32)> {
    let pixels = crate::image::codec::decode_bytes(bytes, IMREAD_COLOR)?;
    Ok((pixels.cols() as u32, pixels.rows() as u32))
}

pub(super) fn check_output(path: &Path, size: (u32, u32)) -> Result<(String, FileStamp)> {
    let (bytes, stamp) = file_bytes(path, None)?;
    ensure!(image_size(&bytes)? == size, "增强输出尺寸不匹配");
    Ok((digest(&bytes), stamp))
}

#[derive(Clone, PartialEq, Eq)]
pub(super) struct StampedDigest {
    pub(super) stamp: FileStamp,
    pub(super) sha256: String,
}

impl StampedDigest {
    pub(super) fn read(path: &Path, read_only: bool) -> Result<Self> {
        let (sha256, stamp) = if read_only {
            let stamp = FileStamp::read(path)?;
            let sha256 = read_only_digest(path)?;
            ensure!(FileStamp::read(path)? == stamp, "校验期间增强工具发生变化");
            (sha256, stamp)
        } else {
            read_stable(path, |file, length| {
                let mut hash = Sha256::new();
                ensure!(
                    io::copy(&mut file.take(length), &mut hash)? == length,
                    "校验期间文件长度发生变化"
                );
                Ok(format!("{:x}", hash.finalize()))
            })?
        };
        Ok(Self { stamp, sha256 })
    }
}

#[derive(Clone, PartialEq, Eq)]
pub(super) struct Source {
    pub(super) file: StampedDigest,
    pub(super) size: (u32, u32),
}

impl Source {
    pub(super) fn read(path: &Path) -> Result<Self> {
        let (bytes, stamp) = file_bytes(path, None)?;
        let size = image_size(&bytes)?;
        let sha256 = digest(&bytes);
        Ok(Self {
            file: StampedDigest { stamp, sha256 },
            size,
        })
    }
}

#[derive(PartialEq, Eq)]
pub(super) struct CacheFiles {
    target: FileStamp,
    sidecar: FileStamp,
}

impl CacheFiles {
    fn read(target: &Path, sidecar: &Path) -> Result<Self> {
        Ok(Self {
            target: FileStamp::read(target)?,
            sidecar: FileStamp::read(sidecar)?,
        })
    }

    pub(super) fn validate(
        target: &Path,
        sidecar: &Path,
        identity: &Value,
        size: (u32, u32),
    ) -> Result<Self> {
        let (bytes, sidecar_stamp) = file_bytes(sidecar, Some(SIDECAR_LIMIT))?;
        let metadata: Value = serde_json::from_slice(&bytes)?;
        ensure!(metadata["identity"] == *identity, "增强缓存身份不匹配");
        let (bytes, target_stamp) = file_bytes(target, None)?;
        ensure!(
            metadata["output_sha256"] == digest(&bytes),
            "增强缓存校验失败"
        );
        ensure!(image_size(&bytes)? == size, "增强缓存尺寸不匹配");
        let verified = Self {
            target: target_stamp,
            sidecar: sidecar_stamp,
        };
        ensure!(
            Self::read(target, sidecar)? == verified,
            "增强缓存校验期间发生变化"
        );
        Ok(verified)
    }
}

#[derive(Default)]
pub(super) struct Verification {
    sources: VecDeque<(PathBuf, Source)>,
    targets: VecDeque<(String, CacheFiles)>,
}

fn remember<K: PartialEq, V>(entries: &mut VecDeque<(K, V)>, key: K, value: V) {
    entries.retain(|(old, _)| old != &key);
    if entries.len() == VERIFIED_LIMIT {
        entries.pop_front();
    }
    entries.push_back((key, value));
}

impl Verification {
    pub(super) fn source(&mut self, path: &Path, read_only: bool) -> Result<Source> {
        if read_only {
            let stamp = FileStamp::read(path)?;
            if let Some((_, source)) = self
                .sources
                .iter()
                .find(|(cached, source)| cached == path && source.file.stamp == stamp)
            {
                return Ok(source.clone());
            }
        }
        let source = Source::read(path)?;
        remember(&mut self.sources, path.to_owned(), source.clone());
        Ok(source)
    }

    pub(super) fn target_hit(&self, key: &str, target: &Path, sidecar: &Path) -> bool {
        self.targets
            .iter()
            .find(|(cached, _)| cached == key)
            .is_some_and(|(_, files)| {
                CacheFiles::read(target, sidecar).is_ok_and(|current| current == *files)
            })
    }

    pub(super) fn remember_target(&mut self, key: String, files: CacheFiles) {
        remember(&mut self.targets, key, files);
    }
}

pub(super) fn ensure_current(path: &Path, resolved: &Path, stamp: &FileStamp) -> Result<()> {
    ensure!(
        fs::canonicalize(path)? == resolved && FileStamp::read(resolved)? == *stamp,
        "增强期间输入文件或工具发生变化，请重试"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validation_rejects_replacement_while_an_open_file_is_read() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("data");
        let replacement = dir.path().join("replacement");
        fs::write(&path, b"before")?;
        fs::write(&replacement, b"after!")?;
        let result = read_stable(&path, |opened, _| {
            fs::rename(&replacement, &path)?;
            let mut bytes = Vec::new();
            opened.read_to_end(&mut bytes)?;
            assert_eq!(bytes, b"before");
            Ok(())
        });
        assert!(result.is_err());
        Ok(())
    }

    #[test]
    fn verification_entries_have_a_fixed_limit() {
        let mut entries = VecDeque::new();
        for key in 0..=VERIFIED_LIMIT {
            remember(&mut entries, key, ());
        }
        assert_eq!(entries.len(), VERIFIED_LIMIT);
        assert_eq!(entries.front(), Some(&(1, ())));
    }
}
