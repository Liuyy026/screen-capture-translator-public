use super::*;
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
    time::{Duration, timeout},
};

fn page() -> Value {
    json!({"width":100, "height":400, "model":"old", "translation_config":{"model":"old"},
    "blocks":[
        {"id":"a","box":[3,3,20,30],"source":"ただいま","translation":"旧一"},
        {"id":"b","box":[3,150,20,180],"source":"お帰り","translation":"旧二"},
        {"id":"c","box":[3,300,20,330],"source":"ありがとう","translation":"旧三"}
    ]})
}

fn options() -> Options<'static> {
    Options {
        model: "new",
        unit: "blocks",
        batch_size: 1,
        block_id: None,
        image: None,
    }
}

async fn mock() -> Result<(TcpListener, TranslationService)> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let service = TranslationService::new(
        "omlx",
        Some(&format!("http://{}/v1", listener.local_addr()?)),
        Some(""),
    )?;
    Ok((listener, service))
}

async fn receive(listener: &TcpListener, route: &str) -> Result<(TcpStream, Vec<u8>)> {
    let (mut socket, _) = listener.accept().await?;
    let mut reader = BufReader::new(&mut socket);
    let mut line = String::new();
    reader.read_line(&mut line).await?;
    assert_eq!(line.trim_end(), format!("{route} HTTP/1.1"));
    let mut length = 0;
    loop {
        line.clear();
        reader.read_line(&mut line).await?;
        if line.trim().is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            if name.eq_ignore_ascii_case("content-length") {
                length = value.trim().parse()?;
            }
        }
    }
    let mut body = vec![0; length];
    reader.read_exact(&mut body).await?;
    Ok((socket, body))
}

async fn reply(mut socket: TcpStream, status: u16, body: Value) -> Result<()> {
    let body = body.to_string();
    let response = format!(
        "HTTP/1.1 {status} Mock\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    socket.write_all(response.as_bytes()).await?;
    Ok(())
}

async fn models(listener: &TcpListener) -> Result<()> {
    let (socket, _) = receive(listener, "GET /v1/models").await?;
    reply(socket, 200, json!({"data":[{"id":"new"}]})).await
}

async fn batch(listener: &TcpListener) -> Result<(String, TcpStream)> {
    let (socket, body) = receive(listener, "POST /v1/chat/completions").await?;
    let request: Value = serde_json::from_slice(&body)?;
    let prompt = request["messages"][1]["content"]
        .as_str()
        .unwrap()
        .strip_suffix("\n/no_think")
        .unwrap();
    let input: Value = serde_json::from_str(prompt)?;
    let ids = input["target_ids"].as_array().unwrap();
    assert_eq!(ids.len(), 1);
    Ok((text(&ids[0]), socket))
}

async fn first_pair(listener: &TcpListener) -> Result<HashMap<String, TcpStream>> {
    models(listener).await?;
    let sockets = HashMap::from([batch(listener).await?, batch(listener).await?]);
    assert!(sockets.contains_key("a") && sockets.contains_key("b"));
    Ok(sockets)
}

fn translation(id: &str, translated: &str) -> Value {
    let body = json!({"translations":{id:translated}});
    json!({"choices":[{"finish_reason":"stop","message":{"content":body.to_string()}}]})
}

#[tokio::test]
async fn reversed_responses_checkpoint_in_order_and_isolate_http_failure() -> Result<()> {
    let (listener, service) = mock().await?;
    let mut page = page();
    let mut trace = Trace::default();
    let options = options();
    let simulate = async {
        let mut sockets = first_pair(&listener).await?;
        // Both requests are live and the third must still be waiting.
        assert!(
            timeout(Duration::from_millis(50), listener.accept())
                .await
                .is_err()
        );
        reply(sockets.remove("b").unwrap(), 503, json!({})).await?;
        reply(sockets.remove("a").unwrap(), 200, translation("a", "新一")).await?;
        let (id, socket) = batch(&listener).await?;
        assert_eq!(id, "c");
        reply(socket, 200, translation("c", "新三")).await
    };
    timeout(Duration::from_secs(5), async {
        tokio::try_join!(
            simulate,
            translate_with_concurrency(&mut page, &service, &options, &mut trace, 2)
        )
    })
    .await??;
    assert_eq!(
        trace
            .metrics
            .iter()
            .map(|m| text(&m["batch_ids"][0]))
            .collect::<Vec<_>>(),
        ["a", "b", "c"]
    );
    assert_eq!(trace.saves.len(), 4);
    assert_eq!(trace.saves[0]["blocks"][0]["translation"], "新一");
    assert!(
        trace.saves[0]["blocks"][1]
            .get("retranslation_error")
            .is_none()
    );
    assert!(text(&trace.saves[1]["blocks"][1]["retranslation_error"]).contains("503"));
    assert_eq!(trace.saves[1]["blocks"][2]["translation"], "旧三");
    assert_eq!(page["blocks"][1]["translation"], "旧二");
    assert_eq!(page["blocks"][2]["translation"], "新三");
    assert_eq!(page["translation_config"]["model"], "old");
    Ok(())
}

#[tokio::test]
async fn dropping_page_closes_both_pending_connections() -> Result<()> {
    let (listener, service) = mock().await?;
    let mut page = page();
    let mut trace = Trace::default();
    let options = options();
    let sockets = {
        let job = translate_with_concurrency(&mut page, &service, &options, &mut trace, 2);
        tokio::select! {
            result = job => panic!("translation finished before cancellation: {result:?}"),
            sockets = timeout(Duration::from_secs(5), first_pair(&listener)) => sockets??,
        }
    };
    timeout(Duration::from_secs(2), async {
        for mut socket in sockets.into_values() {
            let closed = socket.read(&mut [0]).await;
            assert!(
                matches!(closed, Ok(0))
                    || closed.is_err_and(|e| matches!(
                        e.kind(),
                        std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionAborted
                    ))
            );
        }
    })
    .await?;
    assert!(trace.saves.is_empty() && trace.metrics.is_empty());
    assert!(
        timeout(Duration::from_millis(50), listener.accept())
            .await
            .is_err()
    );
    Ok(())
}

#[tokio::test]
async fn later_preparation_error_keeps_the_earlier_checkpoint() -> Result<()> {
    #[derive(Default)]
    struct StopAtSecond(Trace);
    impl Observer for StopAtSecond {
        fn progress(&mut self, message: &str) -> Result<()> {
            self.0.progress(message)?;
            ensure!(self.0.progress.len() == 1, "stop at second");
            Ok(())
        }
        fn save(&mut self, page: &Value) -> Result<()> {
            self.0.save(page)
        }
        fn metrics(&mut self, event: &Value) -> Result<()> {
            self.0.metrics(event)
        }
    }
    let (listener, service) = mock().await?;
    let mut page = page();
    let mut observer = StopAtSecond::default();
    let options = options();
    let simulate = async {
        models(&listener).await?;
        let (id, socket) = batch(&listener).await?;
        assert_eq!(id, "a");
        reply(socket, 200, translation("a", "新一")).await
    };
    let (server, result) = timeout(Duration::from_secs(5), async {
        tokio::join!(
            simulate,
            translate_with_concurrency(&mut page, &service, &options, &mut observer, 2)
        )
    })
    .await?;
    server?;
    assert_eq!(result.unwrap_err().to_string(), "stop at second");
    assert_eq!(observer.0.saves.len(), 1);
    assert_eq!(observer.0.saves[0]["blocks"][0]["translation"], "新一");
    assert_eq!(observer.0.saves[0]["blocks"][1]["translation"], "旧二");
    Ok(())
}
