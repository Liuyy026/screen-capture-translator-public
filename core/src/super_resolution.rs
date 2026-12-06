//! Optional image preparation. The source is immutable; only validated private PNGs are published.
mod verification;
#[cfg(test)]
mod cache_tests;

use anyhow::{Result,ensure,Context};
use serde::{Deserialize,Serialize};
use serde_json::{Value,json};
use std::{fs, io, path::{Path,PathBuf},process::Stdio};
use crate::store::{cache_policy, persistence::{self, FileStamp}};
use verification::{CacheFiles, StampedDigest, Verification, check_output, digest, ensure_current};

#[derive(Clone,Debug,Deserialize,Serialize)]
#[serde(default,deny_unknown_fields)]
pub struct Settings{pub engine:String,pub target:u32,pub axis:String,pub preset:String}
impl Default for Settings{fn default()->Self{Self{engine:"off".into(),target:1440,axis:"long_edge".into(),preset:"standard".into()}}}
pub fn dimensions(w:u32,h:u32,s:&Settings)->Result<Option<(u32,u32)>>{
    ensure!(["off","metalfx","realcugan"].contains(&s.engine.as_str()),"未知增强引擎");
    // Older targets are also used to validate the geometry of cached OCR results.
    ensure!(
        ["long_edge", "height"].contains(&s.axis.as_str())
            && [1440, 2160, 2560, 3840].contains(&s.target),
        "无效增强尺寸设置"
    );
    ensure!(w>0&&h>0,"无效图片尺寸");
    let edge=if s.axis=="height"{h}else{w.max(h)};
    if s.engine=="off"||edge>=s.target{return Ok(None)}
    let scale=s.target as f64/edge as f64;
    let result=((w as f64*scale).round() as u32,(h as f64*scale).round() as u32);
    ensure!(result.0<=16384&&result.1<=16384,"增强尺寸超过限制");Ok(Some(result))
}
// A dedicated process group prevents helper descendants surviving cancellation.
struct Group{pid:i32}
impl Drop for Group{fn drop(&mut self){unsafe{libc::kill(-self.pid,libc::SIGKILL);}}}
async fn invoke(exe:&Path,args:&[String])->Result<Value>{
    let mut cmd=tokio::process::Command::new(exe);
    cmd.env_remove("KOMA_TRANSLATION_API_KEY").args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
    #[cfg(unix)] {cmd.process_group(0);}
    let child=cmd.spawn().context("增强工具尚未准备，请先构建所选后端")?;
    let _group=Group{pid:child.id().context("missing helper pid")? as i32};
    let output=tokio::time::timeout(std::time::Duration::from_secs(180),child.wait_with_output()).await.context("增强工具超时")??;
    ensure!(output.status.success(),"增强失败：{}",String::from_utf8_lossy(&output.stderr).chars().take(2000).collect::<String>());
    ensure!(output.stdout.len()<65536,"增强工具响应过大");
    Ok(serde_json::from_slice(&output.stdout).context("无效增强工具响应")?)
}
pub struct Store {
    pub root: PathBuf,
    pub helpers: PathBuf,
    verification: tokio::sync::Mutex<Verification>,
}

impl Store{
    pub fn new(root: PathBuf, helpers: PathBuf) -> Self {
        Self { root, helpers, verification: Default::default() }
    }

    pub async fn capabilities(&self,engine:&str)->Value{
        if !["metalfx","realcugan"].contains(&engine){return json!({"engine":engine,"available":false,"presets":[],"reason":"unknown engine"})}
        match invoke(&self.helpers.join(format!("koma-sr-{engine}")),&["--capabilities".into()]).await{
            Ok(v)=>v,Err(e)=>json!({"engine":engine,"available":false,"presets":[],"reason":e.to_string()}),
        }
    }
    pub async fn prepare(&self, input: &Path, s: &Settings) -> Result<PathBuf> {
        self.prepare_image(input, s, false).await
    }

    pub async fn prepare_read_only(&self, input: &Path, s: &Settings) -> Result<PathBuf> {
        self.prepare_image(input, s, true).await
    }

    async fn prepare_image(&self,input:&Path,s:&Settings,read_only:bool)->Result<PathBuf>{
        if s.engine=="off"{return Ok(input.to_owned())}
        ensure!(["conservative","standard","denoise"].contains(&s.preset.as_str()),"未知增强预设");
        ensure!(s.engine!="metalfx"||s.preset=="standard","MetalFX 仅支持 standard 预设");
        let mut verification=self.verification.lock().await;
        let source_path = input.canonicalize()?;
        let source = verification.source(&source_path, read_only)?;
        let Some(size @ (w,h))=dimensions(source.size.0,source.size.1,s)? else{return Ok(input.to_owned())};
        let exe=self.helpers.join(format!("koma-sr-{}",s.engine));
        let exe_path = exe.canonicalize().context("增强工具尚未准备，请先构建所选后端")?;
        let executable = StampedDigest::read(&exe_path, read_only)?;
        let capability=invoke(&exe,&["--capabilities".into()]).await?;
        ensure!(capability["engine"]==s.engine&&capability["available"]==true,"增强引擎不可用：{}",capability["reason"]);
        ensure!(capability["presets"].as_array().is_some_and(|p|p.iter().any(|p|p==&s.preset)),"所选增强预设不受支持");
        let identity=json!({"schema":1,"source_sha256":source.file.sha256,"settings":s,"width":w,"height":h,"capability":capability,"executable_sha256":executable.sha256});
        let key = digest(&serde_json::to_vec(&identity)?);
        fs::create_dir_all(&self.root)?;
        ensure!(cache_policy::plain_dir(&self.root), "增强缓存根目录不可用");
        let directory = self.root.join(&key);
        fs::create_dir_all(&directory)?;
        let check_directory = || -> Result<()> {
            ensure!(cache_policy::plain_dir(&self.root) && cache_policy::plain_dir(&directory), "增强缓存目录不可用");
            Ok(())
        };
        let check_inputs = || {
            ensure_current(input, &source_path, &source.file.stamp)?;
            ensure_current(&exe, &exe_path, &executable.stamp)
        };
        check_directory()?;
        let target = directory.join("effective.png");
        let sidecar = directory.join("identity.json");
        if read_only && verification.target_hit(&key, &target, &sidecar) {
            check_inputs()?;
            check_directory()?;
            if verification.target_hit(&key, &target, &sidecar) {
                let _ = cache_policy::touch_sr(&directory);
                return Ok(target);
            }
        }

        // Reuse the retention marker to serialize validation and publication across daemons.
        let lock = cache_policy::open_lock(&directory.join(".last-used"))?;
        while !cache_policy::try_lock(&lock, true)? {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        check_directory()?;
        check_inputs()?;
        if let Ok(files) = CacheFiles::validate(&target, &sidecar, &identity, size) {
            check_inputs()?;
            check_directory()?;
            verification.remember_target(key, files);
            let _ = cache_policy::touch_sr(&directory);
            return Ok(target);
        }
        for file in [&target, &sidecar] {
            match fs::symlink_metadata(file) {
                Ok(metadata) => ensure!(metadata.is_file(), "增强缓存文件不是普通文件"),
                Err(error) if error.kind() == io::ErrorKind::NotFound => (),
                Err(error) => return Err(error.into()),
            }
        }
        if read_only {
            ensure!(StampedDigest::read(&source_path, false)? == source.file
                && StampedDigest::read(&exe_path, false)? == executable,
                "增强期间输入文件或工具发生变化，请重试");
        }
        let temp=tempfile::Builder::new().prefix("inference-").tempdir_in(&directory)?;
        let output=temp.path().join("output.png");
        let result=invoke(&exe,&["--input".into(),source_path.to_string_lossy().into(),"--output".into(),output.to_string_lossy().into(),"--width".into(),w.to_string(),"--height".into(),h.to_string(),"--preset".into(),s.preset.clone()]).await?;
        ensure!(result["engine"]==s.engine&&result["width"]==w&&result["height"]==h&&result["elapsed_ms"].is_number(),"增强响应与请求不匹配");
        if s.engine == "realcugan" {
            for field in ["engine_sha256", "model_sha256"] {
                ensure!(
                    result[field].as_str().is_some() && result[field] == identity["capability"][field],
                    "Real-CUGAN 运行资源在增强期间发生变化，请重试"
                );
            }
        }
        ensure!(StampedDigest::read(&source_path, false)? == source.file, "增强期间原文件发生变化，请重试");
        let (output_sha256, output_stamp) = check_output(&output, size)?;
        check_inputs()?;
        check_directory()?;
        persistence::atomic_json(&sidecar, &json!({"identity":identity,"result":result,"output_sha256":output_sha256}))?;
        ensure!(FileStamp::read(&output)? == output_stamp, "增强输出发布期间发生变化");
        fs::rename(output, &target)?;
        // The next access checks the published pair before recording its fingerprints.
        let _ = cache_policy::touch_sr(&directory);
        Ok(target)
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_and_skip() {
        let mut s = Settings {
            engine: "metalfx".into(),
            target: 2560,
            ..Default::default()
        };
        assert_eq!(dimensions(1280, 1807, &s).unwrap(), Some((1813, 2560)));
        s.target = 3840;
        assert_eq!(dimensions(1280, 1807, &s).unwrap(), Some((2720, 3840)));
        assert_eq!(dimensions(1920, 1080, &s).unwrap(), Some((3840, 2160)));
        assert_eq!(dimensions(3840, 2160, &s).unwrap(), None);
        assert_eq!(dimensions(1280, 4000, &s).unwrap(), None);
        s.axis = "height".into();
        assert_eq!(dimensions(1920, 1080, &s).unwrap(), Some((6827, 3840)));
        s.engine = "off".into();
        assert_eq!(dimensions(1280, 1807, &s).unwrap(), None);
        s.target = 0;
        assert!(dimensions(540, 720, &s).is_err());
    }

    #[test]
    fn legacy_sizes_remain_valid() {
        let mut s = Settings {
            engine: "realcugan".into(),
            target: 1440,
            ..Default::default()
        };
        assert_eq!(dimensions(540, 720, &s).unwrap(), Some((1080, 1440)));
        s.target = 2160;
        s.axis = "height".into();
        assert_eq!(dimensions(2160, 720, &s).unwrap(), Some((6480, 2160)));
    }
}
