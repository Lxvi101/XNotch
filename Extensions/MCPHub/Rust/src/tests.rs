use super::*;
use hub::{Client, Hub};
use migrate::Vault;
use tempfile::TempDir;
#[derive(Default)]
struct Memory(Mutex<HashMap<String, V>>);
impl Vault for Memory {
    fn delete(&self, k: &str) -> Result<()> {
        self.0.lock().unwrap().remove(k);
        Ok(())
    }
    fn put(&self, k: &str, v: &V) -> Result<()> {
        self.0.lock().unwrap().insert(k.into(), v.clone());
        Ok(())
    }
    fn get(&self, k: &str) -> Result<V> {
        self.0.lock().unwrap().get(k).cloned().context("missing")
    }
}
fn inputs() -> (TempDir, PathBuf, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    fs::create_dir(root.join(".codex")).unwrap();
    let a = root.join(".claude.json");
    let b = root.join(".codex/config.toml");
    fs::write(&a,json!({"projects":{"demo":{"mcpServers":{"private":{"command":"abc"}}}},"mcpServers":{"disko":{"command":"node","args":["/x/mcp-lazy.mjs","--idle","42","--","real"]}}}).to_string()).unwrap();
    fs::write(&b,"# Keep\nmodel='demo'\n[mcp_servers.slay]\ncommand='slay'\n[mcp_servers.test]\nurl='https://example.invalid'\nhttp_headers={ Authorization='secret' }").unwrap();
    (temp, a, b)
}
#[test]
fn import() -> Result<()> {
    let (temp, a, b) = inputs();
    let root = temp.path();
    let vault = Memory::default();
    let old = [fs::read(&a)?, fs::read(&b)?];
    migrate::run(root, root, &vault, save)?;
    let registry = fs::read_to_string(root.join("servers.json"))?;
    assert!(!registry.contains("secret"));
    let v: V = serde_json::from_str(&registry)?;
    assert_eq!(v["slay"]["always"], true);
    assert_eq!(v["private"]["enabled"], false);
    assert_eq!(v["disko"]["idle"], 42);
    assert_eq!(
        vault.get(text(&v["disko"]["keychain"])?)?["command"],
        "real"
    );
    for (p, bytes) in [(&a, &old[0]), (&b, &old[1])] {
        let backup = fs::read_dir(p.parent().unwrap())?
            .flatten()
            .find(|f| f.file_name().to_string_lossy().contains("before-xnotch"))
            .unwrap();
        assert_eq!(&fs::read(backup.path())?, bytes);
    }
    let claude: V = serde_json::from_slice(&fs::read(a)?)?;
    let toml = fs::read_to_string(b)?;
    assert!(toml.contains("# Keep"));
    let codex: V = toml_edit::de::from_str(&toml)?;
    assert_eq!(claude["mcpServers"], codex["mcp_servers"]);
    assert_eq!(map(&claude["mcpServers"]).count(), 1);
    assert!(migrate::run(root, root, &vault, save).is_err());
    Ok(())
}
#[test]
fn conflict_and_rollback() -> Result<()> {
    let (temp, a, b) = inputs();
    let root = temp.path();
    let vault = Memory::default();
    fs::write(&b, "[mcp_servers.disko]\ncommand='other'")?;
    assert!(migrate::run(root, root, &vault, save).is_err());
    assert_eq!(fs::read_dir(root)?.count(), 2);
    fs::write(&b, "model='demo'")?;
    let old = fs::read(&a)?;
    assert!(migrate::run(root, root, &vault, |p, d| {
        ensure!(p != b, "fixture write error");
        save(p, d)
    })
    .is_err());
    assert_eq!(fs::read(a)?, old);
    assert!(!root.join("servers.json").exists());
    Ok(())
}
fn fixture(shared: bool, always: bool) -> V {
    json!({"demo":{"enabled":true,"shared":shared,"always":always,"idle":5,"launch":{"command":"/bin/zsh","args":[concat!(env!("CARGO_MANIFEST_DIR"),"/fixture.zsh")]}}})
}
fn hub(data: V, limit: usize) -> (TempDir, Hub) {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("servers.json"), data.to_string()).unwrap();
    let hub = Hub::open(dir.path().to_owned(), Arc::new(Memory::default()), limit).unwrap();
    (dir, hub)
}
fn init() -> V {
    json!({"id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"fixture"}}})
}
fn call(value: &str) -> V {
    json!({"id":7,"method":"tools/call","params":{"name":"demo__echo","arguments":{"value":value}}})
}
async fn connect(h: &Hub) -> Arc<Client> {
    let c = Client::new(init()["params"].clone(), true);
    h.handle(c.clone(), init()).await;
    c
}
#[tokio::test]
async fn lazy() {
    let (dir, h) = hub(fixture(true, false), 16);
    let _c = connect(&h).await;
    assert_eq!(h.trim(true), ["demo"]);
    let h = Hub::open(dir.path().to_owned(), Arc::new(Memory::default()), 16).unwrap();
    let c = connect(&h).await;
    for (m, k) in peer::LISTS {
        assert!(h.handle(c.clone(), json!({"id":2,"method":m})).await["result"][k].is_array());
    }
    assert!(h.trim(true).is_empty());
    assert!(h.handle(c, call("hello")).await["result"].is_object());
    assert_eq!(h.trim(true), ["demo"]);
}
#[tokio::test]
async fn multiplex() {
    let (_d, h) = hub(fixture(true, false), 16);
    let a = connect(&h).await;
    let b = connect(&h).await;
    let (x, y) = tokio::join!(h.handle(a, call("hello")), h.handle(b, call("world")));
    assert_eq!(x["result"]["text"], "hello");
    assert_eq!(y["result"]["text"], "world");
    assert_eq!(x["result"]["pid"], y["result"]["pid"]);
    assert_eq!(h.status()["servers"][0]["calls"], 2);
}
#[tokio::test]
async fn policies() -> Result<()> {
    let (_d, h) = hub(fixture(true, false), 16);
    let a = connect(&h).await;
    let mut events = a.events.subscribe();
    h.policy("demo", "echo", "hour").await?;
    assert_eq!(h.status()["servers"][0]["tools"][0]["enabled"], false);
    assert_eq!(
        h.handle(a.clone(), call("x")).await["error"]["code"],
        -32001
    );
    assert_eq!(
        events.recv().await?["method"],
        "notifications/tools/list_changed"
    );
    h.policy("demo", "echo", "ask").await?;
    let confirm = async {
        tokio::task::yield_now().await;
        h.decide(text(&h.status()["asks"][0]["id"]).unwrap(), true);
    };
    let (r, _) = tokio::join!(h.handle(a.clone(), call("ok")), confirm);
    assert_eq!(r["result"]["text"], "ok");
    h.policy("demo", "", "off").await?;
    assert!(h.trim(true).is_empty());
    assert!(h.handle(a, call("no")).await.get("error").is_some());
    Ok(())
}
#[tokio::test]
async fn session_and_pressure() {
    let (_d, h) = hub(fixture(false, true), 16);
    let a = connect(&h).await;
    let b = connect(&h).await;
    let x = h.handle(a, call("1")).await;
    let y = h.handle(b.clone(), call("2")).await;
    assert_ne!(x["result"]["pid"], y["result"]["pid"]);
    assert!(h.trim(true).is_empty());
    let agents = h.status()["agents"].as_array().unwrap().len();
    assert_eq!(agents, 2);
    h.disconnect(&b.id);
    assert!(h.client(&b.id).is_none());
    assert_eq!(h.status()["agents"].as_array().unwrap().len(), 1);
    assert_eq!(h.status()["agents"][0]["name"], "fixture");
}
#[tokio::test]
async fn cap_and_idle() {
    let mut cfg = fixture(false, false);
    cfg["demo"]["idle"] = json!(0.001);
    let (_d, h) = hub(cfg, 1);
    let a = connect(&h).await;
    let b = connect(&h).await;
    let original = h.handle(a.clone(), call("1")).await;
    h.handle(b, call("2")).await;
    assert_ne!(
        h.handle(a, call("3")).await["result"]["pid"],
        original["result"]["pid"]
    );
    tokio::time::sleep(Duration::from_millis(5)).await;
    assert_eq!(h.trim(false), ["demo"]);
}
#[tokio::test]
async fn timeout_preserves_ask() {
    let mut cfg = fixture(true, false);
    cfg["demo"]["tools"]["echo"] = json!({"until":now()-1.,"ask":true});
    let (_d, h) = hub(cfg, 16);
    let _a = connect(&h).await;
    h.tick().await;
    assert_eq!(h.status()["servers"][0]["tools"][0]["ask"], true);
}
#[tokio::test]
async fn changed_catalog_and_expiry() -> Result<()> {
    let (dir, h) = hub(fixture(true, false), 16);
    let _a = connect(&h).await;
    h.trim(true);
    let path = fs::read_dir(dir.path())?
        .flatten()
        .find(|e| e.file_name().len() > 60)
        .unwrap()
        .path();
    let mut data: V = serde_json::from_slice(&fs::read(&path)?)?;
    data["lists"]["tools"] = json!([]);
    save(&path, &serde_json::to_vec(&data)?)?;
    let restart = || Hub::open(dir.path().to_owned(), Arc::new(Memory::default()), 16).unwrap();
    let h = restart();
    let c = connect(&h).await;
    let mut events = c.events.subscribe();
    h.handle(c, call("change")).await;
    assert_eq!(
        events.try_recv()?["method"],
        "notifications/tools/list_changed"
    );
    data["saved"] = json!(1);
    save(&path, &serde_json::to_vec(&data)?)?;
    let h = restart();
    connect(&h).await;
    assert_eq!(h.trim(true), ["demo"]);
    Ok(())
}
#[tokio::test]
async fn lock_trim() {
    let (_d, h) = hub(fixture(false, false), 16);
    let c = connect(&h).await;
    h.lock(true);
    assert_eq!(h.trim(true), ["demo"]);
    h.handle(c, call("hello")).await;
    h.lock(false);
    assert_eq!(h.status()["servers"][0]["state"], "running");
}
async fn serve(app: axum::Router) -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    url
}
#[tokio::test]
async fn http() -> Result<()> {
    let (_d, h) = hub(fixture(true, false), 16);
    let url = serve(
        server::Api {
            hub: h,
            token: "client".into(),
            admin: "admin".into(),
        }
        .router(),
    )
    .await;
    let http = reqwest::Client::new();
    assert_eq!(
        http.post(format!("{url}/control"))
            .bearer_auth("client")
            .json(&json!({}))
            .send()
            .await?
            .status(),
        403
    );
    let url = format!("{url}/mcp");
    let r = http
        .post(&url)
        .bearer_auth("client")
        .json(&init())
        .send()
        .await?;
    let sid = r.headers()["mcp-session-id"].clone();
    let r: V = http
        .post(&url)
        .bearer_auth("client")
        .header("mcp-session-id", sid.clone())
        .json(&call("hi"))
        .send()
        .await?
        .json()
        .await?;
    assert_eq!(r["result"]["text"], "hi");
    assert_eq!(
        http.delete(&url)
            .bearer_auth("client")
            .header("mcp-session-id", sid)
            .send()
            .await?
            .status(),
        204
    );
    Ok(())
}
#[tokio::test]
async fn http_upstream() {
    use axum::{
        http::{HeaderMap, StatusCode},
        response::IntoResponse,
        Json,
    };
    async fn handler(h: HeaderMap, Json(v): Json<V>) -> axum::response::Response {
        if v["method"] == "initialize" {
            return ([("mcp-session-id","fixture")],Json(json!({"id":v["id"],"result":{"capabilities":{"tools":{}},"protocolVersion":"2025-06-18"}}))).into_response();
        }
        assert_eq!(h["mcp-session-id"], "fixture");
        if v.get("id").is_none() {
            return StatusCode::ACCEPTED.into_response();
        }
        (
            [("content-type", "text/event-stream")],
            format!(
                "data: {}\n\n",
                json!({"id":v["id"],"result":{"tools":[{"name":"echo"}]}})
            ),
        )
            .into_response()
    }
    let url = serve(axum::Router::new().route("/", axum::routing::post(handler))).await;
    let mut cfg = fixture(true, false);
    cfg["demo"]["launch"] = json!({"url":url});
    let (_d, h) = hub(cfg, 16);
    connect(&h).await;
    assert_eq!(h.status()["servers"][0]["tools"][0]["name"], "echo");
}
mod remote;
