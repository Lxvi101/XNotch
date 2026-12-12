use super::*;
use futures_util::StreamExt;
use reqwest::header::HeaderMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, Command},
    task::JoinHandle,
};

pub const LISTS: [(&str, &str); 4] = [
    ("tools/list", "tools"),
    ("resources/list", "resources"),
    ("resources/templates/list", "resourceTemplates"),
    ("prompts/list", "prompts"),
];
type Pending = Arc<Mutex<HashMap<u64, oneshot::Sender<V>>>>;
pub type Events = mpsc::UnboundedSender<V>;
enum Transport {
    Process {
        child: Child,
        input: tokio::sync::Mutex<ChildStdin>,
    },
    Http {
        client: reqwest::Client,
        url: String,
        headers: Mutex<HeaderMap>,
    },
}
pub struct Peer {
    transport: Transport,
    seq: AtomicU64,
    pending: Pending,
    events: Events,
    reader: Mutex<Option<JoinHandle<()>>>,
    pub dead: Arc<AtomicBool>,
    sample: Mutex<Option<(Instant, u64)>>,
}
impl Drop for Peer {
    fn drop(&mut self) {
        if let Some(t) = self.reader.lock().unwrap().take() {
            t.abort();
        }
        match &mut self.transport {
            Transport::Process { child, .. } => {
                let _ = child.start_kill();
            }
            Transport::Http {
                client,
                url,
                headers,
            } => {
                let h = headers.get_mut().unwrap().clone();
                if h.contains_key("mcp-session-id") {
                    let req = client
                        .delete(url.as_str())
                        .headers(h)
                        .timeout(Duration::from_secs(3));
                    tokio::spawn(async move {
                        let _ = req.send().await;
                    });
                }
            }
        }
    }
}

fn deliver(msg: V, pending: &Pending, events: &Events) {
    if msg.get("method").is_some() {
        let _ = events.send(msg);
    } else if let Some(id) = msg["id"].as_u64() {
        if let Some(tx) = pending.lock().unwrap().remove(&id) {
            let _ = tx.send(msg);
        }
    }
}
// SSE chunks can split a UTF-8 character, line or event. Decode only complete lines.
async fn consume(
    response: reqwest::Response,
    expected: Option<u64>,
    pending: &Pending,
    events: &Events,
) -> Result<()> {
    ensure!(response.status().is_success(), "upstream HTTP error");
    if response.status() != 200 {
        return Ok(());
    }
    if !response
        .headers()
        .get("content-type")
        .and_then(|h| h.to_str().ok())
        .unwrap_or("")
        .starts_with("text/event-stream")
    {
        deliver(response.json().await?, pending, events);
        return Ok(());
    }
    let mut stream = response.bytes_stream();
    let mut line = Vec::new();
    let mut data = String::new();
    while let Some(chunk) = stream.next().await {
        for b in chunk? {
            if b != b'\n' {
                line.push(b);
                ensure!(line.len() + data.len() < 16 << 20, "event too large");
                continue;
            }
            let s = std::str::from_utf8(&line)?.trim_end_matches('\r');
            if let Some(part) = s.strip_prefix("data:") {
                data.push_str(part.trim_start());
                data.push('\n');
            } else if s.is_empty() && !data.is_empty() {
                let msg: V = serde_json::from_str(&data)?;
                let done = expected.is_some()
                    && msg["id"].as_u64() == expected
                    && msg.get("method").is_none();
                deliver(msg, pending, events);
                data.clear();
                if done {
                    return Ok(());
                }
            }
            line.clear();
        }
    }
    Ok(())
}
struct Waiter<'a>(&'a Peer, u64);
impl Drop for Waiter<'_> {
    fn drop(&mut self) {
        self.0.pending.lock().unwrap().remove(&self.1);
    }
}

impl Peer {
    pub async fn start(cfg: &V, params: &V, events: Events) -> Result<(Self, V)> {
        let pending: Pending = Default::default();
        let dead = Arc::new(AtomicBool::new(false));
        let mut reader = None;
        let transport = if let Some(url) = cfg["url"].as_str() {
            let client = reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .build()?;
            let mut headers = HeaderMap::new();
            for (k, v) in map(&cfg["headers"]) {
                headers.insert(
                    reqwest::header::HeaderName::from_bytes(k.as_bytes())?,
                    text(v)?.parse()?,
                );
            }
            headers.insert("accept", "application/json, text/event-stream".parse()?);
            Transport::Http {
                client,
                url: url.into(),
                headers: Mutex::new(headers),
            }
        } else {
            use std::process::Stdio;
            let mut cmd = Command::new(text(&cfg["command"])?);
            cmd.env_clear()
                .kill_on_drop(true)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null());
            for k in ["PATH", "HOME", "TMPDIR", "LANG", "SHELL", "USER", "LOGNAME"] {
                if let Some(s) = std::env::var_os(k) {
                    cmd.env(k, s);
                }
            }
            for (k, v) in map(&cfg["env"]) {
                cmd.env(k, text(v)?);
            }
            for arg in rows(&cfg["args"]) {
                cmd.arg(text(arg)?);
            }
            if let Some(path) = cfg["cwd"].as_str() {
                cmd.current_dir(path);
            }
            let mut child = cmd.spawn()?;
            let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
            let input = tokio::sync::Mutex::new(child.stdin.take().unwrap());
            let (p, e, d) = (pending.clone(), events.clone(), dead.clone());
            reader = Some(tokio::spawn(async move {
                while let Ok(Some(line)) = lines.next_line().await {
                    if let Ok(msg) = serde_json::from_str(&line) {
                        deliver(msg, &p, &e);
                    }
                }
                d.store(true, Relaxed);
                p.lock().unwrap().clear();
            }));
            Transport::Process { child, input }
        };
        let peer = Self {
            transport,
            seq: AtomicU64::new(1),
            pending,
            events,
            reader: Mutex::new(reader),
            dead,
            sample: Mutex::new(None),
        };
        let mut init = params.clone();
        init["capabilities"] = json!({});
        let result = peer.call("initialize", init).await?;
        ensure!(result["protocolVersion"].is_string(), "no protocol version");
        if let Transport::Http { headers, .. } = &peer.transport {
            headers.lock().unwrap().insert(
                "mcp-protocol-version",
                text(&result["protocolVersion"])?.parse()?,
            );
        }
        peer.send(json!({"jsonrpc":"2.0","method":"notifications/initialized"}))
            .await?;
        if let Transport::Http {
            client,
            url,
            headers,
        } = &peer.transport
        {
            let req = client.get(url).headers(headers.lock().unwrap().clone());
            let (p, e) = (peer.pending.clone(), peer.events.clone());
            *peer.reader.lock().unwrap() = Some(tokio::spawn(async move {
                if let Ok(resp) = req.send().await {
                    let _ = consume(resp, None, &p, &e).await;
                }
            }));
        }
        Ok((peer, result))
    }
    pub async fn send(&self, msg: V) -> Result<()> {
        match &self.transport {
            Transport::Process { input, .. } => {
                let mut data = serde_json::to_vec(&msg)?;
                data.push(b'\n');
                input.lock().await.write_all(&data).await?;
            }
            Transport::Http {
                client,
                url,
                headers,
            } => {
                let req = client
                    .post(url)
                    .headers(headers.lock().unwrap().clone())
                    .json(&msg);
                let resp = req.send().await?;
                if resp.status() == 404 {
                    self.dead.store(true, Relaxed);
                }
                if msg["method"] == "initialize" {
                    if let Some(sid) = resp.headers().get("mcp-session-id") {
                        headers
                            .lock()
                            .unwrap()
                            .insert("mcp-session-id", sid.clone());
                    }
                }
                consume(resp, msg["id"].as_u64(), &self.pending, &self.events).await?;
            }
        }
        Ok(())
    }
    pub async fn call(&self, method: &str, params: V) -> Result<V> {
        let id = self.seq.fetch_add(1, Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending.lock().unwrap().insert(id, tx);
        let _cleanup = Waiter(self, id);
        let reply = tokio::time::timeout(Duration::from_secs(120), async {
            self.send(json!({"jsonrpc":"2.0","method":method,"params":params,"id":id}))
                .await?;
            Ok::<_, anyhow::Error>(rx.await?)
        })
        .await??;
        if let Some(error) = reply.get("error") {
            return Err(RpcError(error.clone()).into());
        }
        Ok(reply["result"].clone())
    }
    pub async fn lists(&self, init: &V) -> Result<V> {
        let mut lists = json!({});
        for (method, key) in LISTS {
            if init["capabilities"]
                .get(method.split('/').next().unwrap())
                .is_none()
            {
                continue;
            }
            let mut params = json!({});
            let mut items = vec![];
            let mut cursors = std::collections::HashSet::new();
            loop {
                let page = match self.call(method, params).await {
                    Ok(v) => v,
                    Err(e)
                        if e.downcast_ref::<RpcError>()
                            .is_some_and(|e| e.0["code"] == -32601) =>
                    {
                        break
                    }
                    Err(e) => return Err(e),
                };
                items.extend(rows(&page[key]).cloned());
                let Some(cursor) = page["nextCursor"].as_str() else {
                    break;
                };
                ensure!(cursors.insert(cursor.to_owned()), "cursor loop");
                params = json!({"cursor":cursor});
            }
            lists[key] = V::Array(items);
        }
        Ok(lists)
    }
    pub fn usage(&self) -> (u64, f64) {
        if let Transport::Process { child, .. } = &self.transport {
            if let Some(pid) = child.id() {
                let mut info: libc::proc_taskinfo = unsafe { std::mem::zeroed() };
                let size = std::mem::size_of_val(&info) as i32;
                if unsafe {
                    libc::proc_pidinfo(
                        pid as _,
                        libc::PROC_PIDTASKINFO,
                        0,
                        (&mut info as *mut libc::proc_taskinfo).cast(),
                        size,
                    )
                } == size
                {
                    let total = info.pti_total_user + info.pti_total_system;
                    let cpu = self
                        .sample
                        .lock()
                        .unwrap()
                        .replace((Instant::now(), total))
                        .map_or(0., |(t, last)| {
                            total.saturating_sub(last) as f64 / 1e7 / t.elapsed().as_secs_f64()
                        });
                    return (info.pti_resident_size, cpu);
                }
            }
        }
        (0, 0.)
    }
}
#[derive(Debug)]
pub struct RpcError(pub V);
impl std::fmt::Display for RpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("RPC rejected")
    }
}
impl std::error::Error for RpcError {}
