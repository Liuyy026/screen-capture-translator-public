//! A work owns its glossary through an explicitly created marker in its folder.
//! Reading a chapter without a marker has no filesystem side effects.
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs::{File, OpenOptions},
    io::{ErrorKind, Read},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::Duration,
};
use unicode_normalization::UnicodeNormalization;

const MARKER: &str = ".koma-glossary.json";
const ENTRY_LIMIT: usize = 2048;
const TERM_LIMIT: usize = 128;
const FILE_LIMIT: u64 = 4 * 1024 * 1024;

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Entry {
    pub source: String,
    pub target: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Document {
    version: u32,
    entries: Vec<Entry>,
}

#[derive(Serialize)]
pub struct Scope {
    pub chapter: PathBuf,
    pub work: PathBuf,
    pub exists: bool,
    pub entries: Vec<Entry>,
}

fn normalized(text: &str) -> String {
    // Japanese OCR can wrap a name between its characters. Keep ordinary
    // spaces so that two separate words cannot accidentally form one name.
    text.nfkc().filter(|&c| c != '\n' && c != '\r').collect()
}

fn checked_term(value: &str) -> Result<&str> {
    let term = value.trim();
    ensure!(
        !term.is_empty()
            && term.chars().count() <= TERM_LIMIT
            && !term.chars().any(char::is_control)
            && term.chars().any(char::is_alphanumeric),
        "请填写 1 至 {TERM_LIMIT} 个字符的单行词条，至少包含一个文字或数字。"
    );
    Ok(term)
}

pub fn chapter_for(image: &Path) -> Result<&Path> {
    let parent = image.parent().context("缺少漫画页面的章节目录。")?;
    Ok(if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    })
}

fn directory(path: &Path) -> Result<PathBuf> {
    let path = path.canonicalize().context("无法打开漫画目录。")?;
    ensure!(path.is_dir(), "请选择漫画目录。");
    Ok(path)
}

fn read_marker(work: &Path) -> Result<Option<Vec<Entry>>> {
    let path = work.join(MARKER);
    let file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&path)
    {
        Ok(file) => file,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => {
            return Err(error).with_context(|| format!("无法读取译名表 {}", path.display()));
        }
    };
    let meta = file.metadata()?;
    ensure!(
        meta.is_file() && meta.len() <= FILE_LIMIT,
        "译名表文件类型或大小无效。"
    );
    let mut bytes = Vec::new();
    file.take(FILE_LIMIT + 1).read_to_end(&mut bytes)?;
    ensure!((bytes.len() as u64) <= FILE_LIMIT, "译名表文件过大。");
    let doc: Document = serde_json::from_slice(&bytes)
        .with_context(|| format!("译名表内容无效，请检查 {}", path.display()))?;
    ensure!(
        doc.version == 1 && doc.entries.len() <= ENTRY_LIMIT,
        "译名表版本或词条数量不受支持。"
    );
    let mut keys = HashSet::new();
    for entry in &doc.entries {
        ensure!(
            checked_term(&entry.source)? == entry.source
                && checked_term(&entry.target)? == entry.target,
            "译名表词条含首尾空白。"
        );
        ensure!(
            keys.insert(normalized(&entry.source)),
            "译名表中存在重复日文词条。"
        );
    }
    Ok(Some(doc.entries))
}

pub fn list(chapter: &Path) -> Result<Scope> {
    let chapter = directory(chapter)?;
    for ancestor in chapter.ancestors() {
        if let Some(entries) = read_marker(ancestor)? {
            return Ok(Scope {
                work: ancestor.to_owned(),
                chapter,
                exists: true,
                entries,
            });
        }
    }
    Ok(Scope {
        work: chapter.clone(),
        chapter,
        exists: false,
        entries: vec![],
    })
}

pub fn for_image(image: &Path) -> Result<Vec<Entry>> {
    Ok(list(chapter_for(image)?)?.entries)
}

// Lock directories instead of marker files: atomic rename changes the marker
// inode, and a read-only scan should never need a lock file in the manga root.
// Hold shared locks on the path between the chapter and proposed owner so that
// overlapping first-save operations cannot publish a hidden glossary.
pub async fn scope_locks(chapter: &Path, work: &Path) -> Result<Vec<File>> {
    ensure!(
        chapter.starts_with(work),
        "作品目录必须是当前章节或它的上级目录。"
    );
    let mut chain: Vec<_> = chapter.ancestors().take_while(|p| *p != work).collect();
    chain.push(work);
    let mut locks = Vec::new();
    for path in chain.into_iter().rev() {
        let file = File::open(path).context("无法锁定作品译名表目录。")?;
        while !crate::store::cache_policy::try_lock(&file, path == work)? {
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        locks.push(file);
    }
    Ok(locks)
}

pub async fn change(request: &Value, remove: bool) -> Result<Value> {
    let string = |key: &str| {
        request[key]
            .as_str()
            .with_context(|| format!("缺少译名表参数 {key}"))
    };
    let chapter = directory(Path::new(string("chapter")?))?;
    let work = directory(Path::new(string("work")?))?;
    let source = checked_term(string("source")?)?;
    let target = if remove {
        None
    } else {
        Some(checked_term(string("target")?)?)
    };
    let expected = request
        .get("expected_target")
        .context("缺少原译名，请重新打开译名表。")?;
    ensure!(
        expected.is_string() || (!remove && expected.is_null()),
        "无效的原译名。"
    );
    let _locks = scope_locks(&chapter, &work).await?;
    let mut scope = list(&chapter)?;
    ensure!(
        !scope.exists || scope.work == work,
        "该章节已使用另一作品译名表，请刷新后再保存。"
    );
    let key = normalized(source);
    let index = scope
        .entries
        .iter()
        .position(|entry| normalized(&entry.source) == key);
    ensure!(
        index.map(|i| scope.entries[i].target.as_str()) == expected.as_str(),
        "该日文词条已更改，请刷新译名表后再保存。"
    );
    match (index, target) {
        (Some(i), Some(target)) => scope.entries[i].target = target.to_owned(),
        (Some(i), None) => {
            scope.entries.remove(i);
        }
        (None, Some(target)) => {
            ensure!(
                scope.entries.len() < ENTRY_LIMIT,
                "本作品译名表已达到 {ENTRY_LIMIT} 条。"
            );
            scope.entries.push(Entry {
                source: source.to_owned(),
                target: target.to_owned(),
            });
        }
        (None, None) => anyhow::bail!("该词条已删除。"),
    }
    scope.work = work;
    scope.exists = true;
    crate::store::persistence::atomic_json(
        &scope.work.join(MARKER),
        &json!({"version":1, "entries":scope.entries}),
    )
    .context("写入作品译名表失败。")?;
    Ok(serde_json::to_value(scope)?)
}

fn han(c: char) -> bool {
    matches!(c, '\u{3400}'..='\u{4dbf}' | '\u{4e00}'..='\u{9fff}' |
        '\u{f900}'..='\u{faff}' | '\u{20000}'..='\u{323af}' | '々')
}

fn katakana(c: char) -> bool {
    matches!(c, 'ァ'..='ヺ' | 'ー'..='ヿ' | '\u{31f0}'..='\u{31ff}')
}

fn word_edge(a: char, b: char) -> bool {
    let latin = |c: char| c.is_ascii_alphanumeric() || c == '_';
    (latin(a) && latin(b)) || (katakana(a) && katakana(b)) || (han(a) && han(b))
}

const HAN_TITLES: [&str; 7] = ["先生", "先輩", "様", "君", "氏", "殿", "嬢"];

fn fits(text: &str, start: usize, term: &str) -> bool {
    let after = &text[start + term.len()..];
    let first = term.chars().next().unwrap();
    let last = term.chars().last().unwrap();
    // The multi-kanji titles can follow an unknown surname. A single
    // character such as 君/様/殿 also ends ordinary words (暴君/模様/宮殿).
    if !matches!(term, "先生" | "先輩")
        && text[..start]
            .chars()
            .next_back()
            .is_some_and(|c| word_edge(c, first))
    {
        return false;
    }
    let honorific = HAN_TITLES.iter().any(|s| after.starts_with(s));
    !after
        .chars()
        .next()
        .is_some_and(|c| word_edge(last, c) && !(han(last) && honorific))
}

// Find the longest non-overlapping spellings first. A separate occurrence of
// the short name still counts. Width differences and OCR newlines are benign.
pub fn matching<'a>(entries: &'a [Entry], source: &str) -> Vec<&'a Entry> {
    let text = normalized(source);
    let mut candidates = Vec::new();
    for (i, entry) in entries.iter().enumerate() {
        let term = normalized(&entry.source);
        if term.is_empty() {
            continue;
        }
        for (start, _) in text.match_indices(&term) {
            if fits(&text, start, &term) {
                candidates.push((start, start + term.len(), term.chars().count(), i));
            }
        }
    }
    candidates.sort_unstable_by_key(|&(start, _, len, i)| (std::cmp::Reverse(len), start, i));
    let mut occupied = vec![false; text.len()];
    let mut hits = vec![];
    let mut seen = HashSet::new();
    for (start, end, _, i) in candidates {
        if occupied[start..end].iter().any(|&used| used) {
            continue;
        }
        occupied[start..end].fill(true);
        if seen.insert(i) {
            hits.push((start, i));
        }
    }
    hits.sort_unstable();
    hits.into_iter().map(|(_, i)| &entries[i]).collect()
}

pub fn contains_target(translation: &str, entry: &Entry) -> bool {
    normalized(translation).contains(&normalized(&entry.target))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn pair(source: &str, target: &str) -> Entry {
        Entry {
            source: source.into(),
            target: target.into(),
        }
    }

    #[test]
    fn longest_names_width_latin_boundaries_and_honorifics() {
        let terms = [
            pair("ユキ", "小雪"),
            pair("山田", "山田"),
            pair("山田さん", "山田小姐"),
            pair("AI", "人工智能"),
        ];
        let hits = |s| {
            matching(&terms, s)
                .into_iter()
                .map(|e| e.source.as_str())
                .collect::<Vec<_>>()
        };
        assert_eq!(hits("山\n田さん、ﾕｷ！"), ["山田さん", "ユキ"]);
        assert_eq!(hits("山田さんと山田先生と山田！"), ["山田さん", "山田"]);
        assert_eq!(hits("小山田、ユキオ、TRAIN"), Vec::<&str>::new());
        assert_eq!(hits("ＡＩとAI"), ["AI"]);
    }

    #[test]
    fn standalone_titles_apply_after_names_but_never_overlap_a_more_specific_entry() {
        let entries = [
            pair("山田", "山田"),
            pair("先生", "老师"),
            pair("先輩", "学长"),
            pair("鈴木先生", "铃木医生"),
            pair("田中", "老田"),
        ];
        let hits = |text| {
            matching(&entries, text)
                .into_iter()
                .map(|e| e.source.as_str())
                .collect::<Vec<_>>()
        };
        assert_eq!(hits("山田先生、山田先輩に会った"), ["山田", "先生", "先輩"]);
        assert_eq!(hits("鈴木先生と田中、秋田中央"), ["鈴木先生", "田中"]);
        assert!(hits("秋田中央").is_empty());
        let ambiguous = [pair("君", "你"), pair("様", "大人"), pair("殿", "阁下")];
        assert!(matching(&ambiguous, "暴君の宮殿の模様").is_empty());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 3)]
    async fn concurrent_writers_share_the_directory_lock_across_renames() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path().canonicalize()?;
        let lock = File::open(&root)?;
        assert!(crate::store::cache_policy::try_lock(&lock, true)?);
        let mut tasks = tokio::task::JoinSet::new();
        for i in 0..12 {
            let request = json!({"chapter": root, "work": root, "source":format!("キャラ{i}"),
                "target":format!("人物{i}"),"expected_target":null});
            tasks.spawn(async move { change(&request, false).await });
        }
        tokio::time::sleep(Duration::from_millis(35)).await;
        assert!(tasks.try_join_next().is_none() && !root.join(MARKER).exists());
        drop(lock);
        while let Some(res) = tasks.join_next().await {
            res??;
        }
        assert_eq!(list(&root)?.entries.len(), 12);
        Ok(())
    }

    #[tokio::test]
    async fn explicit_scope_atomic_edits_and_conflicting_target() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let work = temp.path().join("作品A");
        let first = work.join("1");
        let next = work.join("2");
        let other = temp.path().join("作品B").join("1");
        for path in [&first, &next, &other] {
            fs::create_dir_all(path)?;
        }
        let first = directory(&first)?;
        let work = directory(&work)?;
        let other = directory(&other)?;
        assert!(!list(&first)?.exists);
        assert!(for_image(&other.join("1.png"))?.is_empty());
        assert_eq!(fs::read_dir(&first)?.count(), 0);
        let save = |s, t| json!({"chapter":first,"work":work,"source":s,"target":t,"expected_target":null});
        let a = save("星野", "星野");
        let b = save("ユキ", "小雪");
        let (a, b) = tokio::join!(change(&a, false), change(&b, false));
        a?;
        b?;
        assert_eq!(for_image(&next.join("1.png"))?.len(), 2);
        assert!(for_image(&other.join("same.png"))?.is_empty());
        let mut bad = save("ユキ", "雪");
        bad["work"] = json!(first);
        assert!(
            change(&bad, false).await.is_err(),
            "cannot replace parent scope"
        );
        bad["work"] = json!(other);
        assert!(
            change(&bad, false).await.is_err(),
            "cannot write another work"
        );
        let mut updated = save("ユキ", "雪乃");
        assert!(
            change(&updated, false).await.is_err(),
            "cannot silently overwrite a concurrent add"
        );
        updated["expected_target"] = json!("小雪");
        change(&updated, false).await?;
        assert!(change(&updated, true).await.is_err(), "stale delete");
        updated["expected_target"] = json!("雪乃");
        change(&updated, true).await?;
        assert_eq!(list(&next)?.entries, vec![pair("星野", "星野")]);
        let mut last = save("星野", "");
        last["expected_target"] = json!("星野");
        change(&last, true).await?;
        assert!(list(&next)?.exists && list(&next)?.entries.is_empty());
        Ok(())
    }

    #[test]
    fn inner_marker_shadows_parent_and_invalid_markers_never_reveal_ancestor() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let chapter = temp.path().join("chapter");
        fs::create_dir(&chapter)?;
        fs::write(
            temp.path().join(MARKER),
            br#"{"version":1,"entries":[{"source":"A","target":"B"}]}"#,
        )?;
        fs::write(chapter.join(MARKER), br#"{"version":1,"entries":[]}"#)?;
        assert!(list(&chapter)?.entries.is_empty());
        fs::write(chapter.join(MARKER), b"broken")?;
        assert!(list(&chapter).is_err());
        Ok(())
    }
}
