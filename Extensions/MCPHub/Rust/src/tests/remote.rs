use super::*;
use axum::{
    extract::{Query, State},
    http::{HeaderMap, StatusCode},
    response::{
        sse::{Event, Sse},
        IntoResponse, Response,
    },
    routing::{get, post},
    Form, Json, Router,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};

#[derive(Default)]
struct Mock {
    base: String,
    challenge: Mutex<String>,
    refreshes: AtomicUsize,
    reject: AtomicUsize,
    revokes: AtomicUsize,
    registrations: AtomicUsize,
}
type Params = HashMap<String, String>;
async fn token(State(m): State<Arc<Mock>>, Form(form): Form<Params>) -> Response {
    assert_eq!(form["resource"], format!("{}/api/mcp", m.base));
    assert_eq!(form["client_id"], "client");
    assert_eq!(form["client_secret"], "private");
    let n = if form["grant_type"] == "refresh_token" {
        let n = m.refreshes.fetch_add(1, SeqCst);
        assert_eq!(form["refresh_token"], format!("rotation{n}"));
        tokio::time::sleep(Duration::from_millis(40)).await;
        if m.reject.load(SeqCst) == 3 {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({"error":"invalid_grant","error_description":"rotation2"})),
            )
                .into_response();
        }
        n + 1
    } else {
        assert_eq!(form["grant_type"], "authorization_code");
        assert_eq!(form["code"], "fixture");
        assert_eq!(
            *m.challenge.lock().unwrap(),
            URL_SAFE_NO_PAD.encode(Sha256::digest(&form["code_verifier"]))
        );
        0
    };
    Json(json!({"access_token":format!("sensitive{n}"),"refresh_token":format!("rotation{n}"),"expires_in":if n==0{1}else{3600}})).into_response()
}
async fn resource(State(m): State<Arc<Mock>>, h: HeaderMap, Json(v): Json<V>) -> Response {
    assert_eq!(h["x-posthog-mcp-consumer"], "plugin");
    let auth = h.get("authorization").and_then(|v| v.to_str().ok());
    let reject = m.reject.load(SeqCst);
    if reject == 4 {
        return (
            StatusCode::FORBIDDEN,
            [(
                "www-authenticate",
                "Bearer error=\"insufficient_scope\", scope=\"admin\"",
            )],
        )
            .into_response();
    }
    if auth.is_none() || (reject > 0 && auth == Some(&format!("Bearer sensitive{}", reject - 1))) {
        return (
            StatusCode::UNAUTHORIZED,
            [(
                "www-authenticate",
                format!(
                    "Bearer resource_metadata=\"{}/custom\", scope=\"read write\"",
                    m.base
                ),
            )],
        )
            .into_response();
    }
    let id = &v["id"];
    if v["method"] == "initialize" {
        return ([("mcp-session-id",super::id())],Json(json!({"id":id,"result":{"capabilities":{"tools":{}},"protocolVersion":"2025-06-18"}}))).into_response();
    }
    let session = h["mcp-session-id"].to_str().unwrap();
    if v.get("id").is_none() {
        return StatusCode::ACCEPTED.into_response();
    }
    Json(json!({"id":id,"result":{"session":session,"tools":[{"name":"echo"}]}})).into_response()
}
async fn mock() -> Arc<Mock> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let m = Arc::new(Mock {
        base: format!("http://{}", listener.local_addr().unwrap()),
        ..Default::default()
    });
    let prm = |State(m): State<Arc<Mock>>| async move {
        Json(
            json!({"resource":format!("{}/api/mcp",m.base),"authorization_servers":[format!("{}/tenant",m.base)],"scopes_supported":["default"]}),
        )
    };
    let app=Router::new()
        .route("/custom",get(prm))
        .route("/.well-known/oauth-protected-resource/api/mcp",get(prm))
        .route("/.well-known/oauth-authorization-server/tenant",get(|State(m):State<Arc<Mock>>|async move{
            let u=&m.base;
            Json(json!({"issuer":format!("{u}/tenant"),"registration_endpoint":format!("{u}/register"),"authorization_endpoint":format!("{u}/authorize"),"token_endpoint":format!("{u}/token"),"revocation_endpoint":format!("{u}/revoke"),"token_endpoint_auth_methods_supported":["client_secret_post"],"code_challenge_methods_supported":["S256"],"authorization_response_iss_parameter_supported":true}))
        }))
        .route("/register",post(|State(m):State<Arc<Mock>>,Json(body):Json<V>|async move{
            assert_eq!(body["token_endpoint_auth_method"],"client_secret_post");
            assert!(body["redirect_uris"][0].as_str().unwrap().starts_with("http://127.0.0.1:"));
            m.registrations.fetch_add(1,SeqCst);
            Json(json!({"client_id":"client","client_secret":"private"}))
        }))
        .route("/authorize",get(|State(m):State<Arc<Mock>>,Query(q):Query<Params>|async move{
            assert_eq!(q["resource"],format!("{}/api/mcp",m.base));
            assert_eq!(q["code_challenge_method"],"S256");
            *m.challenge.lock().unwrap()=q["code_challenge"].clone();
            Json(json!({"state":q["state"],"iss":format!("{}/tenant",m.base),"code":"fixture"}))
        }))
        .route("/token",post(token))
        .route("/revoke",post(|State(m):State<Arc<Mock>>,Form(q):Form<Params>|async move{
            assert!(q.contains_key("token"));m.revokes.fetch_add(1,SeqCst);StatusCode::OK
        }))
        .route("/api/mcp",post(resource)).with_state(m.clone());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    m
}
fn config(m: &Mock) -> V {
    json!({"demo":{"shared":true,"launch":{"url":format!("{}/api/mcp",m.base),"headers":{"x-posthog-mcp-consumer":"plugin"}}}})
}
async fn dashboard(h: &Hub) -> String {
    serve(
        server::Api {
            hub: h.clone(),
            admin: "test".into(),
            token: "agent".into(),
        }
        .router(),
    )
    .await
}
async fn login(base: &str, scope: &str) -> Result<Params> {
    let http = reqwest::Client::new();
    let login: V = http
        .post(format!("{base}/control"))
        .bearer_auth("test")
        .json(&json!({"action":"login","server":"demo"}))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let u = oauth::url(text(&login["url"])?)?;
    assert!(u.query_pairs().any(|(k, v)| k == "scope" && v == scope));
    Ok(http.get(u).send().await?.json().await?)
}
#[tokio::test]
async fn oauth_sessions_rotation_and_reauth() -> Result<()> {
    let m = mock().await;
    let (dir, h) = hub(config(&m), 16);
    let base = dashboard(&h).await;
    let a = connect(&h).await;
    let mut events = a.events.subscribe();
    assert_eq!(h.status()["servers"][0]["auth"]["state"], "required");
    let q = login(&base, "read write").await?;
    let callback = |q: &Params| {
        reqwest::Client::new()
            .get(format!("{base}/oauth/callback"))
            .query(q)
            .send()
    };
    let mut bad = q.clone();
    bad.insert("state".into(), "mismatch".into());
    assert_eq!(callback(&bad).await?.status(), 400);
    assert_eq!(callback(&q).await?.status(), 200);
    assert_eq!(callback(&q).await?.status(), 400);
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(3), events.recv()).await??["method"],
        "notifications/tools/list_changed"
    );
    assert_eq!(m.refreshes.load(SeqCst), 1);
    let b = connect(&h).await;
    let calls = || async {
        tokio::join!(
            h.handle(a.clone(), call("a")),
            h.handle(b.clone(), call("b"))
        )
    };
    let (x, y) = calls().await;
    assert!(x["result"]["session"].is_string() && y["result"]["session"].is_string());
    assert_ne!(x["result"]["session"], y["result"]["session"]);
    m.reject.store(2, SeqCst);
    let (x, y) = calls().await;
    assert!(x["result"]["session"].is_string() && y["result"]["session"].is_string());
    assert_eq!(m.refreshes.load(SeqCst), 2);
    m.reject.store(3, SeqCst);
    let (x, y) = calls().await;
    for reply in [x, y] {
        assert!(text(&reply["error"]["message"])?.contains("sign in to demo in XNotch"));
        assert!(!reply.to_string().contains("rotation"));
    }
    assert_eq!(m.refreshes.load(SeqCst), 3);
    assert_eq!(h.status()["servers"][0]["auth"]["state"], "required");
    for secret in ["sensitive", "rotation", "private"] {
        assert!(!h.status().to_string().contains(secret));
        for file in fs::read_dir(dir.path())? {
            assert!(!String::from_utf8_lossy(&fs::read(file?.path())?).contains(secret));
        }
    }
    h.logout("demo").await?;
    assert_eq!(m.revokes.load(SeqCst), 2);
    Ok(())
}
#[tokio::test]
async fn preregistered_fixed_port_step_up_and_issuer() -> Result<()> {
    let m = mock().await;
    let mut cfg = config(&m);
    let port = std::net::TcpListener::bind("127.0.0.1:0")?
        .local_addr()?
        .port();
    cfg["demo"]["launch"]["oauth"] =
        json!({"client_id":"client","client_secret":"private","callback_port":port});
    let (_dir, h) = hub(cfg, 16);
    let base = dashboard(&h).await;
    let q = login(&base, "read write").await?;
    assert_eq!(m.registrations.load(SeqCst), 0);
    assert_eq!(
        reqwest::Client::new()
            .get(format!("http://127.0.0.1:{port}/oauth/callback"))
            .query(&q)
            .send()
            .await?
            .status(),
        200
    );
    let c = connect(&h).await;
    m.reject.store(4, SeqCst);
    assert_eq!(h.handle(c, call("step")).await["error"]["code"], -32002);
    let (r, _) = h.remote("demo")?;
    let reply = r.login(12345).await?;
    assert!(text(&reply["url"])?.contains("scope=admin"));
    let mut bad = q;
    bad.insert("state".into(), text(&reply["flow"])?.into());
    bad.insert("iss".into(), "wrong".into());
    assert!(r.callback(&bad, 12345).await.is_err());
    Ok(())
}
#[tokio::test]
async fn legacy_and_fallback() -> Result<()> {
    for fallback in [None, Some(400), Some(404), Some(405)] {
        let (tx, _) = broadcast::channel::<String>(10);
        let app=Router::new().route("/sse",get(|State(tx):State<broadcast::Sender<String>>|async move{
            let mut rx=tx.subscribe();
            Sse::new(async_stream::stream!{
                yield Ok::<_,std::convert::Infallible>(Event::default().event("endpoint").data("/messages?session=one"));
                while let Ok(data)=rx.recv().await{yield Ok(Event::default().event("message").data(data));}
            })
        }).post(move||async move{StatusCode::from_u16(fallback.unwrap()).unwrap()}))
        .route("/messages",post(|State(tx):State<broadcast::Sender<String>>,Query(q):Query<Params>,Json(v):Json<V>|async move{
            assert_eq!(q["session"],"one");
            if let Some(id)=v.get("id"){
                tx.send(json!({"id":id,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"tools":[{"name":"echo"}],"value":v["params"]["arguments"]["value"]}}).to_string()).unwrap();
            }
            StatusCode::ACCEPTED
        })).with_state(tx);
        let base = serve(app).await;
        let (_d, h) = hub(
            json!({"demo":{"launch":{"url":format!("{base}/sse"),"type":if fallback.is_none(){"sse"}else{"http"}}}}),
            16,
        );
        let c = connect(&h).await;
        let (a, b) = tokio::join!(h.handle(c.clone(), call("a")), h.handle(c, call("b")));
        assert_eq!(a["result"]["value"], "a");
        assert_eq!(b["result"]["value"], "b");
    }
    Ok(())
}
#[tokio::test]
async fn unreachable_sse() -> Result<()> {
    let addr = std::net::TcpListener::bind("127.0.0.1:0")?.local_addr()?;
    let (_dir, h) = hub(
        json!({"demo":{"launch":{"type":"sse","url":format!("http://{addr}/sse")}}}),
        16,
    );
    let a = connect(&h).await;
    assert_eq!(h.status()["servers"][0]["state"], "error");
    assert!(
        tokio::time::timeout(Duration::from_secs(2), h.handle(a, call("x"))).await?["error"]
            .is_object()
    );
    Ok(())
}

#[test]
fn import_remotes_and_merge() -> Result<()> {
    let (temp, a, b) = inputs();
    let root = temp.path();
    let vault = Memory::default();
    let ads = json!({"type":"http","url":"https://gadsmcp.agenticsonar.com/mcp"});
    let ida = json!({"type":"sse","url":"http://localhost:13337/sse"});
    let meta = "/Users/levi/OnDemandAgency/Meta Master";
    fs::write(&a,json!({
        "mcpServers":{"posthog":{"type":"http","url":"https://mcp.posthog.com/mcp","headers":{"x-posthog-mcp-consumer":"plugin"}},"ida-pro":ida},
        "projects":{
            "/Users/levi":{"mcpServers":{"google-ads-mcp":ads}},
            "/Users/levi/OnDemandAgency/GAds Master":{"mcpServers":{"ads-alias":ads}},
            "/Users/levi/Desktop":{"mcpServers":{"ida-pro":ida}},
            (meta):{"mcpServers":{"facebook-ads":{"url":"https://mcp.facebook.com/ads","oauth":{"clientId":"abc","clientSecret":"private","callbackPort":9911}}}}
        }
    }).to_string())?;
    fs::write(
        &b,
        r#"
[mcp_servers.google-ads-mcp]
url = "https://gadsmcp.agenticsonar.com/mcp"
oauth = true
scopes = ["default"]
oauth_resource = "https://gadsmcp.agenticsonar.com/mcp"
startup_timeout_sec = 2.5
tool_timeout_sec = 15
enabled_tools = ["read","write"]
disabled_tools = ["write"]
[mcp_servers.scalable_capital]
url = "https://mcp.scalable.capital/mcp"
[mcp_servers.sentry]
enabled = false
url = "https://mcp.sentry.dev/mcp"
"#,
    )?;
    migrate::run(root, root, &vault, save)?;
    let registry = root.join("servers.json");
    let raw = fs::read_to_string(&registry)?;
    assert!(!raw.contains("private") && !raw.contains("plugin"));
    let v: V = serde_json::from_str(&raw)?;
    assert_eq!(map(&v).count(), 6);
    let launch = |n: &str| vault.get(v[n]["keychain"].as_str().unwrap()).unwrap();
    assert_eq!(
        launch("posthog")["headers"]["x-posthog-mcp-consumer"],
        "plugin"
    );
    assert_eq!(launch("ida-pro")["type"], "sse");
    assert_eq!(launch("facebook-ads")["oauth"]["callback_port"], 9911);
    assert_eq!(launch("google-ads-mcp")["startup_timeout_sec"], 2.5);
    assert_eq!(v["google-ads-mcp"]["tools"]["write"]["enabled"], false);
    assert_eq!(v["sentry"]["enabled"], false);
    assert_eq!(v["facebook-ads"]["paths"], json!([meta]));
    assert!(v["ida-pro"]["paths"].is_null() && v["google-ads-mcp"]["paths"].is_null());
    let mut extra: V = serde_json::from_slice(&fs::read(&a)?)?;
    for path in ["/project/a", "/project/b"] {
        extra["projects"][path]["mcpServers"]["extra"] = json!({"url":"https://example.org/mcp"});
    }
    let relay = root.join("xnotch-mcp-shim").to_string_lossy().to_string();
    extra["mcpServers"]["xnotch"]["timeout"] = json!(150000);
    fs::write(&a, extra.to_string())?;
    let codex = fs::read_to_string(&b)?.replace(
        "[mcp_servers.xnotch]\n",
        "[mcp_servers.xnotch]\n# keep me\ntool_timeout_sec = 150\n",
    );
    assert!(codex.contains("tool_timeout_sec = 150"));
    fs::write(&b, codex)?;
    migrate::import(root, root, &vault, save, true)?;
    let claude: V = serde_json::from_slice(&fs::read(&a)?)?;
    assert_eq!(
        claude["mcpServers"]["xnotch"],
        json!({"command":relay,"timeout":150000})
    );
    let codex = fs::read_to_string(&b)?;
    assert!(codex.contains("tool_timeout_sec = 150") && codex.contains("# keep me"));
    let merged: V = serde_json::from_slice(&fs::read(&registry)?)?;
    assert_eq!(
        merged["extra"]["paths"],
        json!(["/project/a", "/project/b"])
    );
    assert_eq!(merged["posthog"], v["posthog"]);
    Ok(())
}
#[tokio::test]
async fn scoped_calls_and_lists() -> Result<()> {
    let root = tempfile::tempdir()?;
    let project = root.path().join("project");
    fs::create_dir_all(project.join("child"))?;
    let mut cfg = fixture(true, false);
    cfg["demo"]["paths"] = json!([project]);
    cfg["demo"]["enabled_tools"] = json!(["echo"]);
    let (_d, h) = hub(cfg, 16);
    let inside = Client::at(
        init()["params"].clone(),
        true,
        project.join("child").to_str(),
    );
    h.handle(inside.clone(), init()).await;
    let list = json!({"id":2,"method":"tools/list"});
    assert_eq!(
        h.handle(inside.clone(), list.clone()).await["result"]["tools"][0]["name"],
        "demo__echo"
    );
    assert_eq!(
        h.handle(inside.clone(), call("ok")).await["result"]["text"],
        "ok"
    );
    let mut denied = call("denied");
    denied["params"]["name"] = json!("demo__other");
    assert_eq!(h.handle(inside, denied).await["error"]["code"], -32001);
    for path in [
        None,
        root.path().to_str(),
        project.join("child/../..").to_str(),
    ] {
        let outside = Client::at(init()["params"].clone(), false, path);
        h.handle(outside.clone(), init()).await;
        assert_eq!(
            h.handle(outside.clone(), list.clone()).await["result"]["tools"],
            json!([])
        );
        assert_eq!(h.handle(outside, call("no")).await["error"]["code"], -32001);
    }
    Ok(())
}
#[test]
fn reject_unsafe_configuration() -> Result<()> {
    for entry in [
        json!({"url":"http://example.org"}),
        json!({"url":"https://example.org","headersHelper":"exit 0"}),
        json!({"url":"https://example.org","oauth":{"unsupported":true}}),
        json!({"url":"https://example.org","mystery":1}),
    ] {
        let (temp, a, _) = inputs();
        fs::write(a, json!({"mcpServers":{"other":entry}}).to_string())?;
        assert!(migrate::run(temp.path(), temp.path(), &Memory::default(), save).is_err());
    }
    Ok(())
}

#[tokio::test]
async fn oidc_discovery_and_authenticated_sse_reconnection() -> Result<()> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}", listener.local_addr()?);
    let issuer = format!("{base}/identity");
    let prm = json!({"resource":format!("{base}/api/mcp"),"authorization_servers":[issuer],"scopes_supported":["default"]});
    let meta = json!({"issuer":issuer,"code_challenge_methods_supported":["S256"],"authorization_endpoint":format!("{base}/authorize"),"token_endpoint":format!("{base}/token")});
    let (tx, _) = broadcast::channel::<String>(10);
    let count = Arc::new(AtomicUsize::new(0));
    let streams = count.clone();
    let app=Router::new()
        .route("/.well-known/oauth-protected-resource/api/mcp",get(move||async move{Json(prm)}))
        .route("/identity/.well-known/openid-configuration",get(move||async move{Json(meta)}))
        .route("/token",post(||async{Json(json!({"access_token":"sse-access","expires_in":3600}))}))
        .route("/api/mcp",get(move|State(tx):State<broadcast::Sender<String>>,h:HeaderMap|{
            let streams=streams.clone();
            async move{
                if !h.contains_key("authorization"){return StatusCode::UNAUTHORIZED.into_response()}
                assert_eq!(h["authorization"],"Bearer sse-access");
                streams.fetch_add(1,SeqCst);
                let mut rx=tx.subscribe();
                Sse::new(async_stream::stream!{
                    yield Ok::<_,std::convert::Infallible>(Event::default().event("endpoint").data("/messages"));
                    while let Ok(data)=rx.recv().await{
                        let end=data.contains("disconnect");
                        yield Ok(Event::default().data(data));
                        if end{break}
                    }
                }).into_response()
            }
        }))
        .route("/messages",post(|State(tx):State<broadcast::Sender<String>>,h:HeaderMap,Json(v):Json<V>|async move{
            assert_eq!(h["authorization"],"Bearer sse-access");
            if let Some(id)=v.get("id"){
                tx.send(json!({"id":id,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"tools":[{"name":"echo"}],"value":v["params"]["arguments"]["value"]}}).to_string()).unwrap();
            }
            StatusCode::ACCEPTED
        })).with_state(tx);
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let (_d, h) = hub(
        json!({"demo":{"launch":{"url":format!("{base}/api/mcp"),"type":"sse","oauth":{"client_id":"test"}}}}),
        16,
    );
    let c = connect(&h).await;
    let (r, _) = h.remote("demo")?;
    let login = r.login(12345).await?;
    assert!(text(&login["url"])?.contains("scope=default"));
    h.callback(
        HashMap::from([
            ("state".into(), text(&login["flow"])?.into()),
            ("code".into(), "code".into()),
        ]),
        12345,
    )
    .await?;
    assert_eq!(
        h.handle(c.clone(), call("disconnect")).await["result"]["value"],
        "disconnect"
    );
    tokio::time::timeout(Duration::from_secs(2), async {
        while h.status()["servers"][0]["state"] != "error" {
            tokio::task::yield_now().await;
        }
    })
    .await?;
    assert_eq!(h.handle(c, call("again")).await["result"]["value"], "again");
    assert_eq!(count.load(SeqCst), 2);
    Ok(())
}
