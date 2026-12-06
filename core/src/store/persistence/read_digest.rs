use anyhow::{Context, Result, ensure};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, VecDeque},
    fs::{self, File, Metadata, OpenOptions},
    io::{self, Read},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
};

const CAPACITY: usize = 2048;
static DIGESTS: LazyLock<Mutex<DigestCache>> = LazyLock::new(Mutex::default);

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct FileStamp {
    device: u64,
    inode: u64,
    size: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl FileStamp {
    pub(crate) fn read(path: &Path) -> Result<Self> {
        Self::from_metadata(&fs::symlink_metadata(path)?)
            .with_context(|| format!("无法读取文件标识：{}", path.display()))
    }

    pub(crate) fn from_metadata(metadata: &Metadata) -> Result<Self> {
        ensure!(metadata.is_file(), "目标不是普通文件");
        Ok(Self {
            device: metadata.dev(),
            inode: metadata.ino(),
            size: metadata.len(),
            modified: (metadata.mtime(), metadata.mtime_nsec()),
            changed: (metadata.ctime(), metadata.ctime_nsec()),
        })
    }
}

#[derive(Default)]
struct DigestCache {
    entries: HashMap<PathBuf, (FileStamp, String)>,
    order: VecDeque<PathBuf>,
}

impl DigestCache {
    fn get(&self, path: &Path, stamp: &FileStamp) -> Option<String> {
        self.entries
            .get(path)
            .and_then(|(saved, digest)| (saved == stamp).then(|| digest.clone()))
    }

    fn insert(&mut self, path: PathBuf, stamp: FileStamp, digest: String) {
        if !self.entries.contains_key(&path) {
            if self.entries.len() == CAPACITY {
                let oldest = self
                    .order
                    .pop_front()
                    .expect("full cache has an oldest entry");
                self.entries.remove(&oldest);
            }
            self.order.push_back(path.clone());
        }
        self.entries.insert(path, (stamp, digest));
    }
}

/// Reuse read-only content digests while the opened file and path still match.
pub(crate) fn read_only_digest(path: &Path) -> Result<String> {
    digest_with(path, &DIGESTS, hash_file)
}

fn digest_with(
    path: &Path,
    cache: &Mutex<DigestCache>,
    hash: impl FnOnce(&mut File, u64) -> Result<String>,
) -> Result<String> {
    let stamp = FileStamp::read(path)?;
    let key = path.canonicalize()?;
    // O_NONBLOCK avoids blocking if a racing replacement is a named pipe.
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    ensure!(
        FileStamp::from_metadata(&file.metadata()?)? == stamp,
        "读取期间文件发生变化：{}",
        path.display()
    );

    let cached = cache.lock().unwrap().get(&key, &stamp);
    let (digest, computed) = match cached {
        Some(digest) => (digest, false),
        None => (hash(&mut file, stamp.size)?, true),
    };

    // Hashing leaves the cache unlocked. Serialize final validation and insertion
    // so a concurrent lookup cannot displace a newer value with an old digest.
    let mut cache = cache.lock().unwrap();
    ensure!(
        FileStamp::read(path)? == stamp
            && (path == key || FileStamp::read(&key)? == stamp)
            && FileStamp::from_metadata(&file.metadata()?)? == stamp,
        "读取期间文件发生变化：{}",
        path.display()
    );
    if computed {
        cache.insert(key, stamp, digest.clone());
    }
    Ok(digest)
}

fn hash_file(file: &mut File, size: u64) -> Result<String> {
    let mut digest = Sha256::new();
    let bytes = io::copy(&mut file.take(size), &mut digest)?;
    ensure!(bytes == size, "读取期间文件长度发生变化");
    Ok(format!("{:x}", digest.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs::FileTimes, io::Write, os::unix::fs::symlink};

    #[test]
    fn canonical_path_hit_skips_content_read() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let real_parent = dir.path().join("real");
        let alias = dir.path().join("alias");
        fs::create_dir(&real_parent)?;
        symlink(&real_parent, &alias)?;
        let path = alias.join("source");
        fs::write(&path, b"komadata")?;
        let cache = Mutex::default();
        let original = digest_with(&path, &cache, hash_file)?;
        let canonical = path.canonicalize()?;
        assert_eq!(original, format!("{:x}", Sha256::digest(b"komadata")));
        assert_eq!(
            digest_with(&canonical, &cache, |_, _| panic!(
                "cache hit attempted a content read"
            ))?,
            original
        );
        assert_eq!(cache.lock().unwrap().entries.len(), 1);
        Ok(())
    }

    #[test]
    fn same_length_replacement_with_preserved_mtime_invalidates_digest() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("source");
        let replacement = dir.path().join("replacement");
        fs::write(&path, b"AAAA")?;
        let initial = FileStamp::read(&path)?;
        let mtime = fs::metadata(&path)?.modified()?;
        let old = read_only_digest(&path)?;

        fs::write(&replacement, b"BBBB")?;
        File::open(&replacement)?.set_times(FileTimes::new().set_modified(mtime))?;
        fs::rename(&replacement, &path)?;
        let current = FileStamp::read(&path)?;
        assert_eq!(current.size, initial.size);
        assert_eq!(current.modified, initial.modified);
        assert_ne!(current.inode, initial.inode);
        let changed = read_only_digest(&path)?;
        assert_ne!(changed, old);
        assert_eq!(changed, format!("{:x}", Sha256::digest(b"BBBB")));
        Ok(())
    }

    #[test]
    fn same_inode_rewrite_with_preserved_mtime_invalidates_digest() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("source");
        fs::write(&path, b"AAAA")?;
        let initial = FileStamp::read(&path)?;
        let mtime = fs::metadata(&path)?.modified()?;
        let old = read_only_digest(&path)?;

        let mut file = OpenOptions::new().write(true).open(&path)?;
        file.write_all(b"BBBB")?;
        file.set_times(FileTimes::new().set_modified(mtime))?;
        let current = FileStamp::read(&path)?;
        assert_eq!(current.inode, initial.inode);
        assert_eq!(current.size, initial.size);
        assert_eq!(current.modified, initial.modified);
        assert_ne!(current.changed, initial.changed);
        let changed = read_only_digest(&path)?;
        assert_ne!(changed, old);
        assert_eq!(changed, format!("{:x}", Sha256::digest(b"BBBB")));
        Ok(())
    }

    #[test]
    fn replacement_during_hash_never_enters_cache() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("source");
        let replacement = dir.path().join("replacement");
        fs::write(&path, b"AAAA")?;
        fs::write(&replacement, b"BBBB")?;
        let cache = Mutex::default();
        let result = digest_with(&path, &cache, |file, size| {
            let digest = hash_file(file, size)?;
            fs::rename(&replacement, &path)?;
            Ok(digest)
        });
        assert!(result.is_err());
        assert!(cache.lock().unwrap().entries.is_empty());
        assert_eq!(
            digest_with(&path, &cache, hash_file)?,
            format!("{:x}", Sha256::digest(b"BBBB"))
        );
        Ok(())
    }

    #[test]
    fn rejects_last_component_symlinks_and_directories() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("source");
        let link = dir.path().join("symlink");
        fs::write(&path, b"AAAA")?;
        symlink(&path, &link)?;
        let digest = read_only_digest(&path)?;
        assert!(FileStamp::read(&link).is_err());
        assert!(read_only_digest(&link).is_err());
        assert!(read_only_digest(dir.path()).is_err());
        assert_eq!(read_only_digest(&link.canonicalize()?)?, digest);
        Ok(())
    }

    #[test]
    fn cache_evicts_oldest_path_at_capacity() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let cache = Mutex::default();
        for index in 0..=CAPACITY {
            let file = dir.path().join(index.to_string());
            fs::write(&file, [])?;
            digest_with(&file, &cache, hash_file)?;
        }
        let cache = cache.into_inner().unwrap();
        assert_eq!(cache.entries.len(), CAPACITY);
        assert_eq!(cache.order.len(), CAPACITY);
        assert!(
            !cache
                .entries
                .contains_key(&dir.path().join("0").canonicalize()?)
        );
        assert!(
            cache
                .entries
                .contains_key(&dir.path().join(CAPACITY.to_string()).canonicalize()?)
        );
        Ok(())
    }
}
