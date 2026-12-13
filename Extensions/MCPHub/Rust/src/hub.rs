use super::*;
use peer::{Peer, RpcError, LISTS};
use rusqlite::{params, Connection};
use sha2::{Digest, Sha256};
use std::sync::atomic::Ordering::Relaxed;

pub fn enabled(v: &V) -> bool {
    v["enabled"] != false && v["until"].as_f64().unwrap_or_default() <= now()
}
fn fingerprint(cfg: &V) -> String {
    let mut hash = Sha256::new();
    hash.update(cfg.to_string());
    for path in std::iter::once(&cfg["command"])
        .chain(rows(&cfg["args"]))
        .filter_map(V::as_str)
        .filter(|s| s.starts_with('/'))
    {
        if let Ok(t) = fs::metadata(path).and_then(|m| m.modified()) {
            hash.update(format!("{t:?}"));
        }
    }
    format!("{:x}", hash.finalize())
}
pub struct Client {
    pub id: String,
    pub params: V,
    pub events: broadcast::Sender<V>,
    pub local: bool,
    cwd: Option<PathBuf>,
    pub last: Mutex<Instant>,
}
impl Client {
    #[cfg(test)]
    pub fn new(params: V, local: bool) -> Arc<Self> {
        Self::at(params, local, None)
    }
    pub fn at(params: V, local: bool, cwd: Option<&str>) -> Arc<Self> {
        Arc::new(Self {
            cwd: cwd
                .map(Path::new)
                .filter(|p| p.is_absolute())
                .and_then(|p| p.canonicalize().ok()),
            id: id(),
            params,
            events: broadcast::channel(256).0,
            local,
            last: Mutex::new(Instant::now()),
        })
    }
    fn allowed(&self, opts: &V) -> bool {
        enabled(opts)
            && (opts.get("paths").is_none()
                || self.cwd.as_ref().is_some_and(|cwd| {
                    rows(&opts["paths"])
                        .filter_map(V::as_str)
                        .map(Path::new)
                        .filter(|p| p.is_absolute())
                        .any(|p| p.canonicalize().is_ok_and(|root| cwd.starts_with(root)))
                }))
    }
    fn name(&self) -> &str {
        self.params["clientInfo"]["name"]
            .as_str()
            .unwrap_or("unknown")
    }
}
type Key = (String, String);
struct Slot {
    ready: OnceCell<(Peer, V)>,
    last: Mutex<Instant>,
}
impl Slot {
    fn idle(&self) -> Duration {
        self.last.lock().unwrap().elapsed()
    }
    fn dead(&self) -> bool {
        self.ready.get().is_some_and(|(p, _)| p.dead.load(Relaxed))
    }
}
struct Lease(Arc<Slot>);
impl Drop for Lease {
    fn drop(&mut self) {
        *self.0.last.lock().unwrap() = Instant::now()
    }
}
struct State {
    root: PathBuf,
    servers: V,
    launch: HashMap<String, V>,
    catalog: HashMap<String, V>,
    remotes: HashMap<String, Arc<oauth::Remote>>,
    failures: HashMap<String, (Instant, u32)>,
    clients: HashMap<String, Arc<Client>>,
    pool: HashMap<Key, Arc<Slot>>,
    limit: usize,
    asks: HashMap<String, (V, oneshot::Sender<bool>)>,
    errors: std::collections::HashSet<String>,
    db: Connection,
    activity: u64,
    lock_until: f64,
    restore: std::collections::HashSet<Key>,
}
#[derive(Clone)]
pub struct Hub(Arc<Mutex<State>>);
impl State {
    fn broadcast(&self) {
        for c in self.clients.values() {
            let _ = c
                .events
                .send(json!({"jsonrpc":"2.0","method":"notifications/tools/list_changed"}));
        }
    }
    fn path(&self, name: &str) -> PathBuf {
        self.root.join(format!("{:x}.json", Sha256::digest(name)))
    }
    fn cached(&mut self, name: &str) -> bool {
        let data = self
            .catalog
            .remove(name)
            .or_else(|| serde_json::from_slice(&fs::read(self.path(name)).ok()?).ok());
        if let (Some(data), Some(cfg)) = (data, self.launch.get(name)) {
            if now() - data["saved"].as_f64().unwrap_or(0.) < 604800.
                && data["key"] == fingerprint(cfg)
            {
                self.catalog.insert(name.into(), data);
                return true;
            }
        }
        false
    }
    fn audit(&self, name: &str, tool: &str, action: &str, sid: &str) -> Result<()> {
        self.db.execute(
            "INSERT INTO audit VALUES(?,?,?,?,?)",
            params![now(), name, tool, action, sid],
        )?;
        Ok(())
    }
    fn listing(&self, kind: &str, c: &Client) -> V {
        let mut items = vec![];
        for (name, opts) in map(&self.servers).filter(|(_, v)| c.allowed(v)) {
            let Some(data) = self.catalog.get(name) else {
                continue;
            };
            for mut item in rows(&data["lists"][kind]).cloned() {
                if matches!(kind, "tools" | "prompts") {
                    let Some(tool) = item["name"].as_str() else {
                        continue;
                    };
                    if kind == "tools" && !tool_enabled(opts, tool) {
                        continue;
                    }
                    item["name"] = json!(format!("{name}__{tool}"));
                } else {
                    let field = if kind == "resources" {
                        "uri"
                    } else {
                        "uriTemplate"
                    };
                    item[field] = json!(format!(
                        "xnotch://{name}/{}",
                        item[field].as_str().unwrap_or("")
                    ));
                }
                items.push(item);
            }
        }
        json!({(kind):items})
    }
}
impl Hub {
    pub fn open(root: PathBuf, vault: Arc<dyn migrate::Vault>, limit: usize) -> Result<Self> {
        let path = root.join("servers.json");
        let servers: V = if path.exists() {
            serde_json::from_slice(&fs::read(path)?)?
        } else {
            json!({})
        };
        let db = Connection::open(root.join("usage.sqlite"))?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS calls(at REAL,server TEXT,tool TEXT,client TEXT,session TEXT,milliseconds INTEGER,ok INTEGER,bytes INTEGER);
        CREATE INDEX IF NOT EXISTS by_time ON calls(at);
        CREATE TABLE IF NOT EXISTS audit(at REAL,server TEXT,tool TEXT,action TEXT,session TEXT);")?;
        let mut remotes = HashMap::new();
        let mut launch = HashMap::new();
        let mut errors = std::collections::HashSet::new();
        for (name, cfg) in map(&servers) {
            let value = if let Some(key) = cfg["keychain"].as_str() {
                vault.get(key)
            } else {
                cfg.get("launch").cloned().context("missing launch")
            };
            match value {
                Ok(v) => {
                    if v["url"].is_string() {
                        match oauth::Remote::new(
                            name,
                            &v,
                            cfg["keychain"].as_str().unwrap_or(name),
                            vault.clone(),
                        ) {
                            Ok(r) => {
                                remotes.insert(name.clone(), r);
                            }
                            Err(_) => {
                                errors.insert(name.clone());
                                continue;
                            }
                        }
                    }
                    launch.insert(name.clone(), v);
                }
                Err(_) => {
                    errors.insert(name.clone());
                }
            }
        }
        Ok(Self(Arc::new(Mutex::new(State {
            root,
            servers,
            launch,
            remotes,
            failures: HashMap::new(),
            db,
            limit,
            errors,
            catalog: HashMap::new(),
            clients: HashMap::new(),
            pool: HashMap::new(),
            asks: HashMap::new(),
            activity: 0,
            lock_until: 0.,
            restore: Default::default(),
        }))))
    }
    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.0.lock().unwrap()
    }
    fn catalog(&self, key: &Key, slot: &Arc<Slot>, init: &V, lists: V) -> Result<()> {
        let mut s = self.state();
        let name = &key.0;
        ensure!(
            s.pool.get(key).is_some_and(|v| Arc::ptr_eq(v, slot)),
            "instance removed"
        );
        let data =
            json!({"key":fingerprint(&s.launch[name]),"saved":now(),"init":init,"lists":lists});
        save(&s.path(name), &serde_json::to_vec(&data)?)?;
        if s.catalog
            .get(name)
            .is_some_and(|prev| prev["lists"]["tools"] != lists["tools"])
        {
            s.broadcast();
        }
        s.catalog.insert(name.clone(), data);
        s.errors.remove(name);
        s.failures.remove(name);
        Ok(())
    }
    async fn acquire(&self, name: &str, client: &Client) -> Result<Lease> {
        let (key, slot, cfg, remote, delay) = {
            let mut s = self.state();
            ensure!(
                client.allowed(&s.servers[name]) && s.clients.contains_key(&client.id),
                "disabled"
            );
            let cfg = s.launch.get(name).context("unavailable")?.clone();
            let key = (
                name.to_owned(),
                if s.servers[name]["shared"] == true && !cfg["url"].is_string() {
                    String::new()
                } else {
                    client.id.clone()
                },
            );
            if s.pool.get(&key).is_some_and(|p| p.dead()) && s.remotes.contains_key(name) {
                s.failures.insert(name.into(), (Instant::now(), 1));
            }
            s.pool.retain(|_, p| !p.dead());
            if !cfg["url"].is_string()
                && !s.pool.contains_key(&key)
                && s.pool
                    .keys()
                    .filter(|(n, _)| !s.remotes.contains_key(n))
                    .count()
                    >= s.limit
            {
                let target = s
                    .pool
                    .iter()
                    .filter(|(k, p)| {
                        !s.remotes.contains_key(&k.0)
                            && s.servers[&k.0]["always"] != true
                            && Arc::strong_count(p) == 1
                    })
                    .max_by_key(|(_, p)| p.idle())
                    .map(|(k, _)| k.clone())
                    .context("at capacity")?;
                s.pool.remove(&target);
            }
            let slot = s
                .pool
                .entry(key.clone())
                .or_insert_with(|| {
                    Arc::new(Slot {
                        ready: OnceCell::new(),
                        last: Mutex::new(Instant::now()),
                    })
                })
                .clone();
            let delay = s
                .failures
                .get(name)
                .map(|(last, n)| {
                    Duration::from_millis(50 << (*n).min(4)).saturating_sub(last.elapsed())
                })
                .unwrap_or_default();
            (key, slot, cfg, s.remotes.get(name).cloned(), delay)
        };
        let startup = peer::timeout(
            &cfg,
            "startup_timeout_sec",
            if remote.is_some() { 8. } else { 120. },
        );
        let res = slot
            .ready
            .get_or_try_init(|| async {
                let (events, mut rx) = mpsc::unbounded_channel();
                if !delay.is_zero() {
                    tokio::time::sleep(delay).await;
                }
                let (peer, init, lists) = tokio::time::timeout(startup, async {
                    let (peer, init) = Peer::start(&cfg, remote, &client.params, events).await?;
                    let lists = peer.lists(&init).await?;
                    Ok::<_, anyhow::Error>((peer, init, lists))
                })
                .await??;
                self.catalog(&key, &slot, &init, lists)?;
                let weak = Arc::downgrade(&slot);
                let hub = Arc::downgrade(&self.0);
                let owner = key.clone();
                tokio::spawn(async move {
                    while let Some(msg) = rx.recv().await {
                        let (Some(slot), Some(h)) = (weak.upgrade(), hub.upgrade()) else {
                            break;
                        };
                        let hub = Hub(h);
                        let Some((p, init)) = slot.ready.get() else {
                            continue;
                        };
                        *slot.last.lock().unwrap() = Instant::now();
                        if msg.get("id").is_some() {
                            let error = json!({"code":-32601,"message":"Unsupported"});
                            let _ = p
                                .send(json!({"id":msg["id"],"jsonrpc":"2.0","error":error}))
                                .await;
                        } else if msg["method"] == "notifications/tools/list_changed" {
                            if let Ok(lists) = p.lists(init).await {
                                let _ = hub.catalog(&owner, &slot, init, lists);
                            }
                        } else if let Some(client) = hub.state().clients.get(&owner.1) {
                            let _ = client.events.send(msg);
                        }
                    }
                });
                Ok::<_, anyhow::Error>((peer, init))
            })
            .await;
        if let Err(e) = res {
            let mut s = self.state();
            s.errors.insert(name.to_owned());
            if s.remotes.contains_key(name) && e.downcast_ref::<RpcError>().is_none() {
                let failures = s.failures.entry(name.into()).or_insert((Instant::now(), 0));
                *failures = (Instant::now(), failures.1.saturating_add(1));
            }
            if s.pool.get(&key).is_some_and(|p| Arc::ptr_eq(p, &slot)) {
                s.pool.remove(&key);
            }
            return Err(e);
        }
        Ok(Lease(slot))
    }
    async fn warm(&self, name: &str, c: &Client) {
        let start = {
            let mut s = self.state();
            c.allowed(&s.servers[name]) && (!s.cached(name) || s.servers[name]["always"] == true)
        };
        if start {
            let _ = self.acquire(name, c).await;
        }
    }
    pub fn client(&self, id: &str) -> Option<Arc<Client>> {
        self.state().clients.get(id).cloned()
    }
    pub fn disconnect(&self, id: &str) {
        let mut s = self.state();
        s.clients.remove(id);
        s.pool.retain(|(_, sid), _| sid != id);
    }
    async fn init(&self, c: Arc<Client>) -> V {
        let names = {
            let mut s = self.state();
            s.clients.insert(c.id.clone(), c.clone());
            map(&s.servers).map(|(n, _)| n.clone()).collect::<Vec<_>>()
        };
        futures_util::future::join_all(names.iter().map(|n| async {
            if self.state().remotes.contains_key(n) {
                let (hub, name, c) = (self.clone(), n.clone(), c.clone());
                let mut task = tokio::spawn(async move {
                    hub.warm(&name, &c).await;
                });
                if tokio::time::timeout(Duration::from_millis(500), &mut task)
                    .await
                    .is_err()
                {
                    let hub = self.clone();
                    tokio::spawn(async move {
                        let _ = task.await;
                        hub.state().broadcast();
                    });
                }
            } else {
                self.warm(n, &c).await;
            }
        }))
        .await;
        let s = self.state();
        let instructions = names
            .iter()
            .filter(|n| c.allowed(&s.servers[*n]))
            .filter_map(|n| {
                Some(format!(
                    "[{n}] {}",
                    s.catalog.get(n)?["init"]["instructions"].as_str()?
                ))
            })
            .collect::<Vec<_>>()
            .join("\n\n");
        json!({"protocolVersion":c.params["protocolVersion"].as_str().unwrap_or("2025-06-18"),"serverInfo":{"name":"XNotch","version":"2"},"instructions":instructions,"capabilities":{"tools":{"listChanged":true},"resources":{},"prompts":{}}})
    }
    pub async fn policy(&self, name: &str, tool: &str, action: &str) -> Result<()> {
        let clients = {
            let mut s = self.state();
            let mut servers = s.servers.clone();
            let opts = servers.get_mut(name).context("unknown server")?;
            let p = if tool.is_empty() {
                &mut *opts
            } else {
                &mut opts["tools"][tool]
            };
            match action {
                "hour" => {
                    p["until"] = json!(now() + 3600.);
                    p["enabled"] = json!(true);
                }
                "on" | "off" | "ask" => {
                    ensure!(action != "ask" || !tool.is_empty(), "tool required");
                    p["until"] = json!(0);
                    p["enabled"] = json!(action != "off");
                    p["ask"] = json!(action == "ask");
                }
                _ => bail!("unknown policy"),
            }
            let on = enabled(opts);
            save(
                &s.root.join("servers.json"),
                &serde_json::to_vec_pretty(&servers)?,
            )?;
            s.servers = servers;
            s.audit(name, tool, action, "")?;
            if !on {
                s.pool.retain(|(n, _), _| n != name);
            }
            s.clients
                .values()
                .filter(|_| on && tool.is_empty())
                .cloned()
                .collect::<Vec<_>>()
        };
        for c in clients {
            self.warm(name, &c).await;
        }
        self.state().broadcast();
        Ok(())
    }
    pub fn decide(&self, id: &str, allow: bool) {
        if let Some((_, tx)) = self.state().asks.remove(id) {
            let _ = tx.send(allow);
        }
    }
    async fn invoke(&self, c: &Client, method: &str, mut params: V) -> Result<V> {
        let (field, sep) = if method == "resources/read" {
            ("uri", "/")
        } else {
            ("name", "__")
        };
        let raw = text(&params[field])?;
        let raw = if field == "uri" {
            raw.strip_prefix("xnotch://").context("unknown URI")?
        } else {
            raw
        };
        let (name, tool) = raw.split_once(sep).context("missing namespace")?;
        let (name, tool) = (name.to_string(), tool.to_string());
        params[field] = json!(tool);
        let call = method == "tools/call";
        let start = now();
        let check = || -> Result<bool> {
            let s = self.state();
            let opts = s.servers.get(&name).context("unknown server")?;
            let p = &opts["tools"][&tool];
            if !c.allowed(opts) || (call && !tool_enabled(opts, &tool)) {
                return Err(blocked());
            }
            if let Some(r) = s.remotes.get(&name) {
                r.check()?;
            }
            Ok(call && p["ask"] == true)
        };
        let result = async {
            let asked = check()?;
            if asked {
                let uid = id();
                let (tx, rx) = oneshot::channel();
                self.state().asks.insert(
                    uid.clone(),
                    (
                        json!({"id":uid,"server":name,"tool":tool,"client":c.name()}),
                        tx,
                    ),
                );
                let ok = matches!(
                    tokio::time::timeout(Duration::from_secs(60), rx).await,
                    Ok(Ok(true))
                );
                self.state().asks.remove(&uid);
                self.state()
                    .audit(&name, &tool, if ok { "approved" } else { "denied" }, &c.id)?;
                if !ok {
                    return Err(blocked());
                }
            }
            let lease = self.acquire(&name, c).await?;
            if check()? && !asked {
                return Err(blocked());
            }
            let reply = lease.0.ready.get().unwrap().0.call(method, params).await;
            if reply
                .as_ref()
                .is_err_and(|e| e.downcast_ref::<RpcError>().is_none())
            {
                let mut s = self.state();
                if s.remotes.contains_key(&name) {
                    s.errors.insert(name.clone());
                }
            } else if reply.is_ok() {
                self.state().errors.remove(&name);
            }
            reply
        }
        .await;
        if call {
            let mut s = self.state();
            s.activity += 1;
            let ok = result.as_ref().is_ok_and(|v| v["isError"] != true);
            let bytes = result.as_ref().map_or(0, |v| v.to_string().len());
            s.db.execute(
                "INSERT INTO calls VALUES(?,?,?,?,?,?,?,?)",
                params![
                    start,
                    name,
                    tool,
                    c.name(),
                    c.id,
                    ((now() - start) * 1000.) as i64,
                    ok,
                    bytes
                ],
            )?;
        }
        result
    }
    pub async fn handle(&self, c: Arc<Client>, msg: V) -> V {
        *c.last.lock().unwrap() = Instant::now();
        let method = msg["method"].as_str().unwrap_or("");
        let result = match method {
            "initialize" if self.client(&c.id).is_none() => Ok(self.init(c).await),
            "ping" | "logging/setLevel" => Ok(json!({})),
            "tools/call" | "resources/read" | "prompts/get" => {
                self.invoke(&c, method, msg["params"].clone()).await
            }
            _ => match LISTS.iter().find(|(m, _)| *m == method) {
                Some((_, kind)) => Ok(self.state().listing(kind, &c)),
                None => Err(RpcError(json!({"code":-32601,"message":"Method not found"})).into()),
            },
        };
        let mut reply = json!({"id":msg["id"],"jsonrpc":"2.0"});
        match result {
            Ok(v) => reply["result"] = v,
            Err(e) => {
                reply["error"] = e.downcast_ref::<RpcError>().map(|e| e.0.clone()).unwrap_or(
                    json!({"code":-32603,"message":"Server unavailable or invalid request"}),
                )
            }
        }
        reply
    }
    pub fn lock(&self, on: bool) {
        self.state().lock_until = if on { now() + 15. } else { 0. };
    }
    pub fn trim(&self, force: bool) -> Vec<String> {
        let mut s = self.state();
        let locked = s.lock_until > now();
        let mut stopped = vec![];
        let State {
            errors,
            remotes,
            servers,
            pool,
            restore,
            ..
        } = &mut *s;
        pool.retain(|key, p| {
            let name = &key.0;
            let opts = &servers[name];
            let mut idle = opts["idle"].as_f64().unwrap_or(0.);
            if locked && (idle == 0. || idle > 20.) {
                idle = 20.;
            }
            if p.dead() && remotes.contains_key(name) {
                errors.insert(name.clone());
            }
            let drop = p.dead()
                || opts["always"] != true
                    && Arc::strong_count(p) == 1
                    && (force || idle > 0. && p.idle().as_secs_f64() >= idle);
            if drop {
                if locked && !p.dead() {
                    restore.insert(key.clone());
                }
                stopped.push(name.clone());
            }
            !drop
        });
        stopped
    }
    // Resume only sessions which Lock-in trimmed and which still have a client.
    // Never evict another instance to do this.
    pub async fn restore(&self) {
        let pending = {
            let mut s = self.state();
            if s.lock_until > now() {
                return;
            }
            std::mem::take(&mut s.restore)
        };
        for key in pending {
            let client = {
                let mut s = self.state();
                if s.pool.contains_key(&key) || !enabled(&s.servers[&key.0]) {
                    continue;
                }
                if s.lock_until > now()
                    || (!s.remotes.contains_key(&key.0)
                        && s.pool
                            .keys()
                            .filter(|(n, _)| !s.remotes.contains_key(n))
                            .count()
                            >= s.limit)
                {
                    s.restore.insert(key);
                    continue;
                }
                if key.1.is_empty() {
                    s.clients.values().next().cloned()
                } else {
                    s.clients.get(&key.1).cloned()
                }
            };
            if let Some(client) = client {
                let _ = self.acquire(&key.0, &client).await;
            }
        }
    }
    pub async fn tick(&self) {
        self.trim(false);
        self.restore().await;
        let mut expired = vec![];
        let mut restart = vec![];
        let mut gone = vec![];
        {
            let s = self.state();
            for c in s.clients.values() {
                if !c.local
                    && c.events.receiver_count() == 0
                    && c.last.lock().unwrap().elapsed().as_secs() > 3600
                {
                    gone.push(c.id.clone());
                }
            }
            for (name, opts) in map(&s.servers) {
                if enabled(opts) {
                    if let Some(r) = s.remotes.get(name) {
                        r.maintain();
                    }
                }
                for (tool, p) in std::iter::once(("", opts))
                    .chain(map(&opts["tools"]).map(|(k, v)| (k.as_str(), v)))
                {
                    if p["until"].as_f64().is_some_and(|t| t > 0. && t <= now()) {
                        expired.push((
                            name.clone(),
                            tool.to_owned(),
                            if p["ask"] == true { "ask" } else { "on" },
                        ));
                    }
                }
                if opts["always"] == true && enabled(opts) {
                    for c in s.clients.values() {
                        if !s.pool.contains_key(&(name.clone(), c.id.clone())) {
                            restart.push((name.clone(), c.clone()));
                        }
                    }
                }
            }
        }
        for sid in gone {
            self.disconnect(&sid);
        }
        for (n, t, a) in expired {
            let _ = self.policy(&n, &t, a).await;
        }
        for (n, c) in restart {
            self.warm(&n, &c).await;
        }
    }
    pub fn remote(&self, name: &str) -> Result<(Arc<oauth::Remote>, Option<u16>)> {
        let s = self.state();
        let r = s.remotes.get(name).context("unknown remote")?;
        let port = s.launch[name]["oauth"]["callback_port"]
            .as_u64()
            .map(u16::try_from)
            .transpose()?;
        Ok((r.clone(), port))
    }
    pub async fn logout(&self, name: &str) -> Result<()> {
        let (r, _) = self.remote(name)?;
        r.logout().await?;
        let mut s = self.state();
        s.pool.retain(|(n, _), _| n != name);
        s.catalog.remove(name);
        let _ = fs::remove_file(s.path(name));
        s.broadcast();
        Ok(())
    }
    pub async fn callback(&self, q: HashMap<String, String>, port: u16) -> Result<()> {
        let state = q.get("state").context("missing state")?;
        let (name, r) = self
            .state()
            .remotes
            .iter()
            .find(|(_, r)| r.matches(state, port))
            .map(|(n, r)| (n.clone(), r.clone()))
            .context("invalid state")?;
        r.callback(&q, port).await?;
        let c = {
            let mut s = self.state();
            s.pool.retain(|(n, _), _| n != &name);
            s.errors.remove(&name);
            s.clients
                .values()
                .find(|c| c.allowed(&s.servers[&name]))
                .cloned()
        };
        let hub = self.clone();
        tokio::spawn(async move {
            if let Some(c) = c {
                let _ = hub.acquire(&name, &c).await;
            }
            hub.state().broadcast();
        });
        Ok(())
    }
    pub fn status(&self) -> V {
        let s = self.state();
        let mut servers = vec![];
        for (name, opts) in map(&s.servers) {
            let peers = s
                .pool
                .iter()
                .filter(|(k, p)| k.0 == *name && !p.dead())
                .filter_map(|(_, p)| p.ready.get())
                .collect::<Vec<_>>();
            let (rss, cpu) = peers
                .iter()
                .map(|(p, _)| p.usage())
                .fold((0, 0.), |(a, b), (x, y)| (a + x, b + y));
            let auth = s.remotes.get(name).map(|r| r.status()).unwrap_or_default();
            let state = if !enabled(opts) {
                "stopped"
            } else if s.errors.contains(name)
                || auth["state"] == "required"
                || s.pool.iter().any(|(k, p)| k.0 == *name && p.dead())
            {
                "error"
            } else if !peers.is_empty() {
                "running"
            } else if s.catalog.contains_key(name) {
                "cached"
            } else {
                "idle"
            };
            let calls:i64=s.db.query_row("SELECT count(*) FROM calls WHERE server=? AND at>=unixepoch('now','localtime','start of day','utc')",[name],|r|r.get(0)).unwrap_or_default();
            let mut tools = vec![];
            if let Some(data) = s.catalog.get(name) {
                for item in rows(&data["lists"]["tools"]) {
                    if let Some(t) = item["name"].as_str() {
                        let p = &opts["tools"][t];
                        tools.push(
                            json!({"name":t,"enabled":tool_enabled(opts,t),"ask":p["ask"]==true}),
                        );
                    }
                }
            }
            servers.push(json!({
                "name":name,"auth":auth,"state":state,"cpu":cpu,"rss":rss,
                "calls":calls,"enabled":enabled(opts),"until":opts["until"].as_f64().unwrap_or(0.),"tools":tools
            }));
        }
        // Each connected client is one agent session (Claude Code, Codex, ...); `idle` is
        // seconds since its last tool call or connect, so the notch can tell busy from waiting.
        let agents = s
            .clients
            .values()
            .map(|c| json!({"name":c.name(),"idle":c.last.lock().unwrap().elapsed().as_secs()}))
            .collect::<Vec<_>>();
        json!({"servers":servers,"asks":s.asks.values().map(|(v,_)|v).collect::<Vec<_>>(),"activity":s.activity,"agents":agents})
    }
}
fn tool_enabled(opts: &V, name: &str) -> bool {
    let p = &opts["tools"][name];
    enabled(p)
        && (p.get("enabled").is_some()
            || !opts["enabled_tools"].is_array()
            || rows(&opts["enabled_tools"]).any(|v| v == name))
}
fn blocked() -> anyhow::Error {
    RpcError(json!({"code":-32001,"message":"Blocked by XNotch policy"})).into()
}

#[cfg(test)]
mod lease_tests {
    use super::*;
    #[tokio::test]
    async fn lock_lease_and_exit_restore_idle_policy() {
        let temp = tempfile::tempdir().unwrap();
        let data = json!({"demo":{"shared":true,"idle":0,"launch":{"command":"/bin/zsh","args":[concat!(env!("CARGO_MANIFEST_DIR"),"/fixture.zsh")]}}});
        save(
            &temp.path().join("servers.json"),
            &serde_json::to_vec(&data).unwrap(),
        )
        .unwrap();
        let hub = Hub::open(temp.path().to_owned(), Arc::new(migrate::Keychain), 16).unwrap();
        let c = Client::new(json!({"protocolVersion":"2025-06-18"}), true);
        hub.init(c).await;
        *hub.state()
            .pool
            .values()
            .next()
            .unwrap()
            .last
            .lock()
            .unwrap() = Instant::now() - Duration::from_secs(30);
        hub.lock(true);
        hub.lock(false);
        assert!(hub.trim(false).is_empty());
        hub.lock(true);
        hub.state().lock_until = now() - 1.;
        assert!(hub.trim(false).is_empty());
        hub.lock(true);
        assert_eq!(hub.trim(false), ["demo"]);
        hub.lock(false);
        hub.restore().await;
        assert_eq!(hub.status()["servers"][0]["state"], "running");
    }
}
