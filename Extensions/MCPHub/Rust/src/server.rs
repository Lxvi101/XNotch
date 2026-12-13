use super::*;
use axum::{
    extract::{DefaultBodyLimit, Query, State},
    http::{HeaderMap, StatusCode},
    response::{
        sse::{Event, KeepAlive},
        IntoResponse, Response, Sse,
    },
    routing::post,
    Json, Router,
};
use hub::{Client, Hub};
use std::future::IntoFuture;
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, UnixListener, UnixStream},
    signal::unix::{signal, SignalKind},
};

#[derive(Clone)]
pub struct Api {
    pub hub: Hub,
    pub token: String,
    pub admin: String,
}
type Reply = std::result::Result<Response, StatusCode>;
impl Api {
    fn auth(&self, headers: &HeaderMap, admin: bool) -> std::result::Result<(), StatusCode> {
        let token = if admin { &self.admin } else { &self.token };
        if headers.contains_key("origin")
            || headers
                .get("authorization")
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.strip_prefix("Bearer "))
                != Some(token.as_str())
        {
            return Err(StatusCode::FORBIDDEN);
        }
        Ok(())
    }
    fn session(&self, h: &HeaderMap) -> std::result::Result<Arc<Client>, StatusCode> {
        self.auth(h, false)?;
        let sid = h
            .get("mcp-session-id")
            .and_then(|v| v.to_str().ok())
            .ok_or(StatusCode::BAD_REQUEST)?;
        self.hub
            .client(sid)
            .filter(|c| !c.local)
            .ok_or(StatusCode::NOT_FOUND)
    }
    pub fn router(self) -> Router {
        Router::new()
            .route("/control", post(control))
            .route(
                "/oauth/callback",
                axum::routing::get(
                    |State(api): State<Api>, Query(q): Query<HashMap<String, String>>| {
                        callback(api.hub, q, PORT)
                    },
                ),
            )
            .route("/mcp", post(rpc).get(stream).delete(end))
            .layer(DefaultBodyLimit::max(16 << 20))
            .with_state(self)
    }
}
pub const PORT: u16 = 48721;
async fn callback(hub: Hub, q: HashMap<String, String>, port: u16) -> Reply {
    hub.callback(q, port)
        .await
        .map_err(|_| StatusCode::BAD_REQUEST)?;
    let headers = [
        ("cache-control", "no-store"),
        ("referrer-policy", "no-referrer"),
    ];
    let page =
        "<!doctype html><title>XNotch</title><h2>Signed in to XNotch</h2>You can close this tab.";
    Ok((headers, axum::response::Html(page)).into_response())
}
async fn login(hub: Hub, name: &str) -> Result<V> {
    let (remote, port) = hub.remote(name)?;
    let port = port.unwrap_or(PORT);
    let listener = if port != PORT {
        Some(TcpListener::bind(("127.0.0.1", port)).await?)
    } else {
        None
    };
    let login = remote.login(port).await?;
    if let Some(listener) = listener {
        let state = text(&login["flow"])?.to_owned();
        let app = Router::new().route(
            "/oauth/callback",
            axum::routing::get(move |Query(q): Query<HashMap<String, String>>| {
                callback(hub.clone(), q, port)
            }),
        );
        tokio::spawn(async move {
            let _ = axum::serve(listener, app)
                .with_graceful_shutdown(async move {
                    while remote.matches(&state, port) {
                        tokio::time::sleep(Duration::from_millis(250)).await;
                    }
                })
                .await;
        });
    }
    Ok(login)
}
async fn control(State(api): State<Api>, h: HeaderMap, Json(data): Json<V>) -> Reply {
    api.auth(&h, true)?;
    let hub = api.hub;
    if let Some(on) = data["lock"].as_bool() {
        hub.lock(on);
        if !on {
            let hub = hub.clone();
            tokio::spawn(async move {
                hub.restore().await;
            });
        }
    }
    if let Some(id) = data["decision"].as_str() {
        hub.decide(id, data["allow"] == true);
    }
    if let Some(n) = data["server"].as_str() {
        match data["action"].as_str() {
            Some("login_status") => {
                let (remote, _) = hub.remote(n).map_err(|_| StatusCode::BAD_REQUEST)?;
                let flow = data["flow"].as_str().ok_or(StatusCode::BAD_REQUEST)?;
                return Ok(Json(json!({"outcome":remote.outcome(flow)})).into_response());
            }
            Some("login") => {
                return Ok(
                    Json(login(hub, n).await.map_err(|_| StatusCode::BAD_REQUEST)?).into_response(),
                )
            }
            Some("logout") => hub.logout(n).await.map_err(|_| StatusCode::BAD_REQUEST)?,
            _ => hub
                .policy(
                    n,
                    data["tool"].as_str().unwrap_or(""),
                    data["action"].as_str().unwrap_or(""),
                )
                .await
                .map_err(|_| StatusCode::BAD_REQUEST)?,
        }
    }
    let stopped = (data["trim"] == true).then(|| hub.trim(true));
    let mut status = hub.status();
    if let Some(items) = stopped {
        status["trimmed"] = json!(items);
    }
    Ok(Json(status).into_response())
}
async fn rpc(State(api): State<Api>, h: HeaderMap, Json(msg): Json<V>) -> Reply {
    api.auth(&h, false)?;
    let c = if !h.contains_key("mcp-session-id")
        && msg["method"] == "initialize"
        && msg["params"].is_object()
    {
        Client::at(
            msg["params"].clone(),
            false,
            h.get("x-xnotch-cwd").and_then(|v| v.to_str().ok()),
        )
    } else {
        api.session(&h)?
    };
    *c.last.lock().unwrap() = Instant::now();
    if msg.get("id").is_none() {
        return Ok(StatusCode::ACCEPTED.into_response());
    }
    let result = api.hub.handle(c.clone(), msg).await;
    Ok(([("mcp-session-id", c.id.clone())], Json(result)).into_response())
}
async fn end(State(api): State<Api>, h: HeaderMap) -> Reply {
    let c = api.session(&h)?;
    api.hub.disconnect(&c.id);
    Ok(StatusCode::NO_CONTENT.into_response())
}
async fn stream(State(api): State<Api>, h: HeaderMap) -> Reply {
    let c = api.session(&h)?;
    let mut rx = c.events.subscribe();
    drop(c);
    let events = async_stream::stream! {
        loop{
            match rx.recv().await{
                Ok(v)=>yield Ok::<_,std::convert::Infallible>(Event::default().data(v.to_string())),
                Err(broadcast::error::RecvError::Lagged(_))=>continue,
                Err(_)=>break
            }
        }
    };
    Ok(Sse::new(events)
        .keep_alive(KeepAlive::default())
        .into_response())
}
struct Session(Hub, String);
impl Drop for Session {
    fn drop(&mut self) {
        self.0.disconnect(&self.1);
    }
}

async fn relay(hub: Hub, socket: UnixStream) -> Result<()> {
    let (read, mut write) = socket.into_split();
    let mut read = BufReader::new(read);
    // Old shims begin directly with JSON. A NUL introduces a length-prefixed UTF-8 path.
    let cwd = if read.fill_buf().await?.first() == Some(&0) {
        read.consume(1);
        let len = read.read_u32().await? as usize;
        ensure!(len <= 65536, "invalid path");
        let mut buf = vec![0; len];
        read.read_exact(&mut buf).await?;
        String::from_utf8(buf).ok()
    } else {
        None
    };
    let mut lines = read.lines();
    let msg: V = serde_json::from_str(&lines.next_line().await?.context("no init")?)?;
    ensure!(
        msg["method"] == "initialize" && msg["params"].is_object(),
        "expected initialize"
    );
    let c = Client::at(msg["params"].clone(), true, cwd.as_deref());
    let mut events = c.events.subscribe();
    let _session = Session(hub.clone(), c.id.clone());
    let first = hub.handle(c.clone(), msg).await;
    write.write_all(format!("{first}\n").as_bytes()).await?;
    let mut calls = tokio::task::JoinSet::new();
    loop {
        let out: V = tokio::select! {
            line=lines.next_line()=>{
                let Some(line)=line? else{break};
                let msg:V=serde_json::from_str(&line)?;
                if msg.get("id").is_some(){
                    let (hub,c)=(hub.clone(),c.clone());calls.spawn(async move{hub.handle(c,msg).await});
                }
                continue
            }
            reply=calls.join_next(),if !calls.is_empty()=>reply.unwrap()?,
            event=events.recv()=>match event{Ok(v)=>v,Err(_)=>continue}
        };
        write.write_all(format!("{out}\n").as_bytes()).await?;
    }
    Ok(())
}

// The source and its queue live for the daemon lifetime. Signal delivery wakes Tokio.
fn observe_pressure() {
    type Ptr = *mut libc::c_void;
    extern "C" {
        static _dispatch_source_type_memorypressure: u8;
        fn dispatch_get_global_queue(priority: isize, flags: usize) -> Ptr;
        fn dispatch_source_create(kind: *const u8, handle: usize, mask: usize, queue: Ptr) -> Ptr;
        fn dispatch_source_set_event_handler_f(source: Ptr, handler: extern "C" fn(Ptr));
        fn dispatch_resume(source: Ptr);
    }
    extern "C" fn wake(_: Ptr) {
        unsafe {
            libc::kill(libc::getpid(), libc::SIGUSR1);
        }
    }
    unsafe {
        let source = dispatch_source_create(
            &_dispatch_source_type_memorypressure,
            0,
            2 | 4,
            dispatch_get_global_queue(0, 0),
        );
        if !source.is_null() {
            dispatch_source_set_event_handler_f(source, wake);
            dispatch_resume(source);
        }
    }
}
pub async fn run(root: PathBuf) -> Result<()> {
    let hub = Hub::open(
        root.clone(),
        Arc::new(migrate::Keychain),
        std::env::var("XNOTCH_MAX_INSTANCES")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(16),
    )?;
    let token = |name: &str| -> Result<String> {
        let path = root.join(name);
        if !path.exists() {
            save(&path, format!("{}{}", id(), id()).as_bytes())?;
        }
        Ok(fs::read_to_string(path)?)
    };
    let api = Api {
        hub: hub.clone(),
        token: token("client.token")?,
        admin: token("admin.token")?,
    };
    let tcp = TcpListener::bind(("127.0.0.1", PORT)).await?;
    let path = root.join("hub.sock");
    if path.exists() {
        fs::remove_file(&path)?;
    }
    let unix = UnixListener::bind(path)?;
    let mut pressure = signal(SignalKind::user_defined1())?;
    let mut term = signal(SignalKind::terminate())?;
    observe_pressure();
    let maintenance = hub.clone();
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_secs(5)).await;
            maintenance.tick().await;
        }
    });
    let http = axum::serve(tcp, api.router()).into_future();
    tokio::pin!(http);
    loop {
        tokio::select! {
            _=term.recv()=>break,
            _=tokio::signal::ctrl_c()=>break,
            _=pressure.recv()=>{hub.trim(true);}
            res=&mut http=>{res?;break}
            socket=unix.accept()=>{let (socket,_)=socket?;tokio::spawn(relay(hub.clone(),socket));}
        }
    }
    Ok(())
}

pub async fn cli(root: &Path, action: &str, name: &str) -> Result<()> {
    let http = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(30))
        .build()?;
    let token = fs::read_to_string(root.join("admin.token"))?;
    let control = |body: V| {
        http.post(format!("http://127.0.0.1:{PORT}/control"))
            .bearer_auth(token.trim())
            .json(&body)
    };
    let login: V = control(json!({"action":action,"server":name}))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    if action == "logout" {
        return Ok(());
    }
    let url = oauth::url(text(&login["url"])?)?;
    println!("{url}");
    let _ = tokio::process::Command::new("/usr/bin/open")
        .arg(url.as_str())
        .status()
        .await;
    let start = Instant::now();
    while start.elapsed().as_secs() < 310 {
        tokio::time::sleep(Duration::from_secs(1)).await;
        let status: V =
            control(json!({"action":"login_status","server":name,"flow":login["flow"]}))
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
        match status["outcome"].as_str() {
            Some("signedIn") => {
                println!("Signed in to {name}");
                return Ok(());
            }
            Some("pending") => continue,
            _ => bail!("Sign-in failed or expired"),
        }
    }
    bail!("Sign-in timed out")
}
