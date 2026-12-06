use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{path::Path, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout, Command},
};

// Only locally controlled text crosses the worker boundary. Older workers
// returned exception class names and third-party workers may include paths.
fn operation_error(reply: &Value) -> &'static str {
    let code = reply["error_code"].as_str().or_else(|| reply["error"].as_str());
    match code {
        Some("MISSING_WEIGHTS" | "FileNotFoundError") => "本地图像模型权重缺失，请检查模型安装。",
        Some("INVALID_IMAGE" | "InvalidImage" | "UnidentifiedImageError") => "无法解码图片，请检查文件是否损坏或重新导入。",
        Some("ARRAY_LIMIT_EXCEEDED") => "图像数据超过大小限制，请缩小图片或选区后重试。",
        Some("OUT_OF_MEMORY" | "MemoryError" | "OutOfMemoryError") => "推理内存不足，请关闭占用内存的程序或缩小图片后重试。",
        Some("PROTOCOL_ERROR" | "JSONDecodeError") => "图像工作进程收到无效请求，请检查核心与工作进程版本。",
        _ => "本地图像推理失败，请查看工作进程诊断日志。",
    }
}

/// One serialized model worker. The caller owns the lifetime and job workspace.
/// Aborting an in-flight request poisons the stream; callers must discard it.
pub struct ModelWorker {
    child: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    serial: u64,
    poisoned: bool,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_errors_localize_codes_and_never_echo_worker_details() {
        let private = "/Users/private/weights/file.pt";
        for (code, expected) in [
            ("MISSING_WEIGHTS", "权重缺失"), ("INVALID_IMAGE", "解码"),
            ("ARRAY_LIMIT_EXCEEDED", "大小限制"), ("OUT_OF_MEMORY", "内存不足"),
            ("PROTOCOL_ERROR", "无效请求"), ("INFERENCE_FAILED", "推理失败"),
            ("unknown", "推理失败"),
        ] {
            let message = operation_error(&json!({"error_code":code, "error":private}));
            assert!(message.contains(expected));
            assert!(!message.contains(private));
        }
        assert!(operation_error(&json!({"error":"InvalidImage"})).contains("解码"));
        assert!(!operation_error(&json!({"error":private})).contains(private));
    }

    #[tokio::test]
    async fn timed_out_worker_cannot_deliver_a_stale_reply_to_a_new_request() -> Result<()> {
        let directory = tempfile::tempdir()?;
        let script = directory.path().join("worker.py");
        std::fs::write(
            &script,
            r#"
import json, sys, time
for line in sys.stdin:
    request = json.loads(line)
    if request['op'] == 'slow': time.sleep(2)
    print(json.dumps({'id': request['id'], 'ok': True, 'result': {'protocol': 1}}), flush=True)
"#,
        )?;
        let mut worker = ModelWorker::spawn(
            Path::new("python3"),
            &script,
            directory.path(),
            directory.path(),
        )
        .await?;
        assert!(
            worker
                .request(json!({"op": "slow"}), Duration::from_millis(20))
                .await
                .is_err()
        );
        let error = worker
            .request(json!({"op": "health"}), Duration::from_secs(1))
            .await
            .unwrap_err();
        assert!(error.to_string().contains("interrupted"));
        Ok(())
    }
}

impl ModelWorker {
    pub fn interrupted(&self)->bool{self.poisoned}
    pub async fn spawn(
        python: &Path,
        script: &Path,
        workspace: &Path,
        weights: &Path,
    ) -> Result<Self> {
        let mut child = Command::new(python)
            .arg(script)
            .args([
                "--workspace",
                &workspace.to_string_lossy(),
                "--weights",
                &weights.to_string_lossy(),
            ])
            .env_remove("KOMA_TRANSLATION_API_KEY")
            .env("PYTHONUNBUFFERED", "1")
            .env("PYTHONDONTWRITEBYTECODE", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .kill_on_drop(true)
            .spawn()
            .context("start model worker")?;
        let input = child.stdin.take().context("model stdin")?;
        let output = BufReader::new(child.stdout.take().context("model stdout")?);
        let mut worker = Self {
            child,
            input,
            output,
            serial: 0,
            poisoned: false,
        };
        let health = worker
            .request(json!({"op": "health"}), Duration::from_secs(10))
            .await?;
        if health["protocol"] != 1 {
            bail!("unsupported model protocol")
        }
        Ok(worker)
    }

    pub async fn request(&mut self, mut value: Value, timeout: Duration) -> Result<Value> {
        if self.poisoned {
            bail!("model stream was interrupted; restart worker")
        }
        self.serial += 1;
        let serial = self.serial;
        let object = value
            .as_object_mut()
            .context("model request must be an object")?;
        object.insert("id".into(), json!(serial));
        object.insert("protocol".into(), json!(1));
        let mut encoded = serde_json::to_vec(&value)?;
        encoded.push(b'\n');
        // Set before awaiting so cancellation cannot reuse a half-consumed reply.
        self.poisoned = true;
        let result = tokio::time::timeout(timeout, async {
            self.input.write_all(&encoded).await?;
            self.input.flush().await?;
            let line=crate::jsonl::line(&mut self.output,16*1024*1024).await?.context("model process closed output")?;
            let reply: Value = serde_json::from_slice(&line).context("invalid model reply")?;
            if reply["id"] != serial {
                bail!("model reply does not match request")
            }
            Ok::<Value, anyhow::Error>(reply)
        })
        .await
        .context("model request timed out")??;
        self.poisoned = false;
        if result["ok"] != true {
            bail!("{}", operation_error(&result));
        }
        Ok(result["result"].clone())
    }

    pub async fn shutdown(mut self) -> Result<()> {
        if self.poisoned {
            self.child.start_kill()?;
            tokio::time::timeout(Duration::from_secs(5),self.child.wait()).await??;
            return Ok(());
        }
        self.request(json!({"op": "shutdown"}), Duration::from_secs(5))
            .await?;
        tokio::time::timeout(Duration::from_secs(5), self.child.wait()).await??;
        Ok(())
    }
}
