use super::*;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use reqwest::{Client, RequestBuilder, Response, Url};
use sha2::{Digest, Sha256};
use tokio::sync::Mutex as AsyncMutex;

pub fn url(raw: &str) -> Result<Url> {
    let u = Url::parse(raw)?;
    ensure!(
        u.host().is_some()
            && u.username().is_empty()
            && u.password().is_none()
            && u.fragment().is_none()
            && (u.scheme() == "https" || u.scheme() == "http" && loopback(&u)),
        "HTTPS required outside loopback"
    );
    Ok(u)
}
fn loopback(u: &Url) -> bool {
    matches!(u.host_str(), Some("localhost" | "[::1]"))
        || u.host_str()
            .and_then(|s| s.parse::<std::net::Ipv4Addr>().ok())
            .is_some_and(|a| a.is_loopback())
}
fn endpoint(base: &Url, raw: &str) -> Result<Url> {
    let u = url(raw)?;
    ensure!(loopback(base) || !loopback(&u), "invalid discovery target");
    Ok(u)
}
fn well_known(base: &Url, kind: &str) -> String {
    format!(
        "{}/.well-known/{}{}",
        base.origin().ascii_serialization(),
        kind,
        base.path().trim_end_matches('/')
    )
}
async fn metadata(http: &Client, base: &Url, candidates: Vec<String>) -> Result<V> {
    for raw in candidates {
        let Ok(u) = endpoint(base, &raw) else {
            continue;
        };
        if let Ok(resp) = http.get(u).timeout(Duration::from_secs(5)).send().await {
            if resp.status().is_success() {
                if let Ok(doc) = resp.json::<V>().await {
                    if doc.is_object() {
                        return Ok(doc);
                    }
                }
            }
        }
    }
    bail!("OAuth discovery failed")
}
#[derive(Clone, Default)]
struct Challenge {
    metadata: Option<String>,
    scope: Option<String>,
}
impl Challenge {
    fn read(response: &Response) -> Self {
        let mut out = Self::default();
        for header in response
            .headers()
            .get_all("www-authenticate")
            .iter()
            .filter_map(|h| h.to_str().ok())
        {
            for part in header.split(',') {
                if let Some((key, val)) = part.trim().split_once('=') {
                    let value = Some(val.trim().trim_matches('"').to_owned());
                    match key.split_whitespace().last() {
                        Some("resource_metadata") => out.metadata = value,
                        Some("scope") => out.scope = value,
                        _ => (),
                    }
                }
            }
        }
        out
    }
}
struct Flow {
    state: String,
    verifier: String,
    redirect: String,
    started: Instant,
    registration: V,
}
#[derive(Default)]
struct State {
    challenge: Challenge,
    credentials: V,
    needs: bool,
    pending: Option<Flow>,
    completed: Option<String>,
    exchanging: Option<String>,
    alert: u64,
}
pub struct Remote {
    pub http: Client,
    name: String,
    cfg: V,
    vault: Arc<dyn migrate::Vault>,
    key: String,
    state: Mutex<State>,
    // Serialize only token changes. Other agents keep using their own HTTP sessions.
    gate: AsyncMutex<()>,
}
impl Remote {
    pub fn new(
        name: &str,
        cfg: &V,
        key: &str,
        vault: Arc<dyn migrate::Vault>,
    ) -> Result<Arc<Self>> {
        let resource = url(text(&cfg["url"])?)?;
        let key = format!("oauth-{key}-{:x}", Sha256::digest(resource.as_str()));
        let credentials = if Self::is_static(cfg) {
            V::Null
        } else {
            vault.get(&key).unwrap_or_default()
        };
        let needs = credentials["needs"] == true
            || !Self::is_static(cfg)
                && credentials.is_null()
                && (cfg["oauth"].is_object()
                    || cfg["oauth"] == true
                    || cfg["scopes"].is_array()
                    || cfg["oauth_resource"].is_string());
        Ok(Arc::new(Self {
            name: name.into(),
            cfg: cfg.clone(),
            key,
            vault,
            http: Client::builder()
                .connect_timeout(Duration::from_secs(4))
                .redirect(reqwest::redirect::Policy::none())
                .build()?,
            state: Mutex::new(State {
                credentials,
                needs,
                ..Default::default()
            }),
            gate: AsyncMutex::new(()),
        }))
    }
    fn is_static(cfg: &V) -> bool {
        cfg["oauth"] == false
            || map(&cfg["headers"]).any(|(key, _)| key.eq_ignore_ascii_case("authorization"))
    }
    pub fn status(&self) -> V {
        let s = self.state.lock().unwrap();
        let state = if s.needs {
            "required"
        } else if s.credentials["access"].is_string() {
            "signedIn"
        } else if Self::is_static(&self.cfg) {
            "static"
        } else {
            "unknown"
        };
        json!({"state":state,"expires":s.credentials["expires"],"alert":s.alert,"hasGrant":s.credentials["access"].is_string()})
    }
    pub fn outcome(&self, flow: &str) -> &'static str {
        let s = self.state.lock().unwrap();
        if s.completed.as_deref() == Some(flow) {
            "signedIn"
        } else if s
            .pending
            .as_ref()
            .is_some_and(|p| p.state == flow && p.started.elapsed().as_secs() < 300)
            || s.exchanging.as_deref() == Some(flow)
        {
            "pending"
        } else {
            "failed"
        }
    }
    pub fn check(&self) -> Result<()> {
        if self.state.lock().unwrap().needs {
            return Err(self.required());
        }
        Ok(())
    }
    pub fn maintain(self: &Arc<Self>) {
        let s = self.state.lock().unwrap();
        if !s.needs
            && s.credentials["expires"]
                .as_f64()
                .is_some_and(|t| t <= now() + 30.)
            && self.gate.try_lock().is_ok()
        {
            let remote = self.clone();
            tokio::spawn(async move {
                let _ = remote.token(None).await;
            });
        }
    }
    // A best-effort DELETE must never trigger a refresh or a sign-in alert.
    pub fn close(&self, mut req: RequestBuilder) {
        let s = self.state.lock().unwrap();
        if s.needs {
            return;
        }
        if let Some(t) = s.credentials["access"].as_str() {
            req = req.bearer_auth(t);
        }
        tokio::spawn(async move {
            let _ = req.send().await;
        });
    }
    fn required(&self) -> anyhow::Error {
        let mut s = self.state.lock().unwrap();
        s.needs = true;
        s.alert += 1;
        peer::RpcError(json!({"code":-32002,"message":format!("The user must sign in to {} in XNotch.",self.name)})).into()
    }
    async fn save(&self, value: V) -> Result<()> {
        let (vault, key, data) = (self.vault.clone(), self.key.clone(), value.clone());
        tokio::task::spawn_blocking(move || {
            if data.is_null() {
                vault.delete(&key)
            } else {
                vault.put(&key, &data)
            }
        })
        .await??;
        self.state.lock().unwrap().credentials = value;
        Ok(())
    }
    fn resource(&self) -> Result<Url> {
        url(text(
            self.cfg.get("oauth_resource").unwrap_or(&self.cfg["url"]),
        )?)
    }
    async fn discover(&self, redirect: &str) -> Result<V> {
        let base = url(text(&self.cfg["url"])?)?;
        let resource = self.resource()?;
        let mut challenge = self.state.lock().unwrap().challenge.clone();
        if challenge.metadata.is_none() && challenge.scope.is_none() {
            // The dashboard may initiate login before any agent has connected.
            let req = if self.cfg["type"] == "sse" {
                self.http
                    .get(base.clone())
                    .header("accept", "text/event-stream")
            } else {
                let params = json!({"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"XNotch","version":"2"}});
                self.http
                    .post(base.clone())
                    .header("accept", "application/json, text/event-stream")
                    .json(&json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":params}))
            };
            let mut req = req;
            for (k, v) in map(&self.cfg["headers"]) {
                req = req.header(k, text(v)?);
            }
            if let Ok(r) = req.timeout(Duration::from_secs(4)).send().await {
                challenge = Challenge::read(&r)
            }
        }
        let mut candidates: Vec<_> = challenge.metadata.into_iter().collect();
        candidates.push(well_known(&base, "oauth-protected-resource"));
        candidates.push(format!(
            "{}/.well-known/oauth-protected-resource",
            base.origin().ascii_serialization()
        ));
        candidates.dedup();
        let prm = metadata(&self.http, &base, candidates).await?;
        let advertised = url(text(&prm["resource"])?)?;
        ensure!(
            advertised.origin() == base.origin()
                && (base.path() == advertised.path()
                    || base
                        .path()
                        .starts_with(&format!("{}/", advertised.path().trim_end_matches('/')))),
            "resource mismatch"
        );
        let issuer = endpoint(&base, text(&prm["authorization_servers"][0])?)?;
        ensure!(issuer.query().is_none(), "invalid issuer");
        let meta = metadata(
            &self.http,
            &base,
            vec![
                well_known(&issuer, "oauth-authorization-server"),
                well_known(&issuer, "openid-configuration"),
                format!(
                    "{}/.well-known/openid-configuration",
                    issuer.as_str().trim_end_matches('/')
                ),
            ],
        )
        .await?;
        ensure!(url(text(&meta["issuer"])?)? == issuer, "issuer mismatch");
        ensure!(
            rows(&meta["code_challenge_methods_supported"]).any(|v| v == "S256"),
            "S256 required"
        );
        let auth = endpoint(&base, text(&meta["authorization_endpoint"])?)?;
        let token = endpoint(&base, text(&meta["token_endpoint"])?)?;
        let revoke = meta["revocation_endpoint"]
            .as_str()
            .map(|s| endpoint(&base, s).map(|u| u.to_string()))
            .transpose()?;
        let scopes = challenge
            .scope
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                for src in [
                    &prm["scopes_supported"],
                    &self.cfg["scopes"],
                    &self.cfg["oauth"]["scopes"],
                ] {
                    let list = rows(src).filter_map(V::as_str).collect::<Vec<_>>();
                    if !list.is_empty() {
                        return list.join(" ");
                    }
                }
                String::new()
            });
        let methods = &meta["token_endpoint_auth_methods_supported"];
        let supports = |m: &str| rows(methods).any(|x| x == m);
        let mut reg = self.cfg["oauth"].clone();
        if !reg["client_id"].is_string() {
            let dcr = endpoint(&base, text(&meta["registration_endpoint"])?)?;
            let method = if supports("none") || methods.is_null() {
                "none"
            } else if supports("client_secret_post") {
                "client_secret_post"
            } else {
                "client_secret_basic"
            };
            let mut body = json!({
                "client_name":"XNotch","redirect_uris":[redirect],
                "grant_types":["authorization_code","refresh_token"],"response_types":["code"],
                "token_endpoint_auth_method":method
            });
            if !scopes.is_empty() {
                body["scope"] = json!(scopes);
            }
            reg = self
                .http
                .post(dcr)
                .timeout(Duration::from_secs(8))
                .json(&body)
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
        }
        let client = text(&reg["client_id"])?;
        let basic = reg["token_endpoint_auth_method"] == "client_secret_basic"
            || (reg["token_endpoint_auth_method"].is_null() && !supports("client_secret_post"));
        Ok(json!({
            "client":client,"secret":reg["client_secret"],"basic":basic,"issuer":meta["issuer"],
            "check_iss":meta["authorization_response_iss_parameter_supported"]==true,
            "auth":auth.as_str(),"token":token.as_str(),"revoke":revoke,
            "resource":resource.as_str(),"scope":scopes
        }))
    }
    pub async fn login(&self, port: u16) -> Result<V> {
        ensure!(!Self::is_static(&self.cfg), "static credentials configured");
        let redirect = format!("http://127.0.0.1:{port}/oauth/callback");
        let reg = tokio::time::timeout(Duration::from_secs(20), self.discover(&redirect)).await??;
        let mut auth = url(text(&reg["auth"])?)?;
        let state = id();
        let verifier = format!("{}{}", id(), id());
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(&verifier));
        auth.query_pairs_mut().extend_pairs([
            ("response_type", "code"),
            ("client_id", text(&reg["client"])?),
            ("redirect_uri", &redirect),
            ("state", &state),
            ("code_challenge", &challenge),
            ("code_challenge_method", "S256"),
            ("resource", text(&reg["resource"])?),
        ]);
        if let Some(scope) = reg["scope"].as_str().filter(|s| !s.is_empty()) {
            auth.query_pairs_mut().append_pair("scope", scope);
        }
        let _guard = self.gate.lock().await;
        let reply = json!({"url":auth.as_str(),"flow":state});
        self.state.lock().unwrap().pending = Some(Flow {
            state,
            verifier,
            redirect,
            registration: reg,
            started: Instant::now(),
        });
        Ok(reply)
    }
    pub fn matches(&self, state: &str, port: u16) -> bool {
        self.state
            .lock()
            .unwrap()
            .pending
            .as_ref()
            .is_some_and(|f| {
                f.state == state
                    && f.started.elapsed().as_secs() < 300
                    && f.redirect == format!("http://127.0.0.1:{port}/oauth/callback")
            })
    }
    pub async fn callback(&self, query: &HashMap<String, String>, port: u16) -> Result<()> {
        let _guard = self.gate.lock().await;
        ensure!(self.matches(&query["state"], port), "invalid state");
        let f = self
            .state
            .lock()
            .unwrap()
            .pending
            .take()
            .context("expired")?;
        let code = query.get("code").context("authorization denied")?;
        if f.registration["check_iss"] == true || query.contains_key("iss") {
            ensure!(
                query.get("iss").map(String::as_str) == f.registration["issuer"].as_str(),
                "issuer mismatch"
            );
        }
        self.state.lock().unwrap().exchanging = Some(f.state.clone());
        let result = self
            .exchange(
                f.registration,
                vec![
                    ("grant_type", "authorization_code"),
                    ("code", code),
                    ("redirect_uri", &f.redirect),
                    ("code_verifier", &f.verifier),
                ],
            )
            .await;
        let mut s = self.state.lock().unwrap();
        s.exchanging = None;
        result?;
        s.needs = false;
        s.completed = Some(f.state);
        s.challenge.scope = None;
        Ok(())
    }
    fn form(&self, reg: &V, target: &str, fields: &[(&str, &str)]) -> Result<RequestBuilder> {
        let client = text(&reg["client"])?;
        let mut req = self
            .http
            .post(url(text(&reg[target])?)?)
            .timeout(Duration::from_secs(8));
        let mut form = fields.to_vec();
        if let Some(secret) = reg["secret"].as_str().filter(|_| reg["basic"] == true) {
            req = req.basic_auth(client, Some(secret));
        } else {
            form.push(("client_id", client));
            if let Some(secret) = reg["secret"].as_str() {
                form.push(("client_secret", secret));
            }
        }
        Ok(req.form(&form))
    }
    async fn exchange(&self, mut reg: V, fields: Vec<(&str, &str)>) -> Result<()> {
        let mut params = fields;
        params.push(("resource", text(&reg["resource"])?));
        let req = self.form(&reg, "token", &params)?;
        let response = req.send().await?;
        let ok = response.status().is_success();
        let data: V = response.json().await?;
        if data["error"] == "invalid_grant" || data["error"] == "invalid_client" {
            if reg["access"].is_string() {
                reg["needs"] = json!(true);
                let _ = self.save(reg).await;
            }
            return Err(self.required());
        }
        ensure!(
            ok && data["access_token"].as_str().is_some_and(|s| !s.is_empty()),
            "token exchange failed"
        );
        reg["access"] = data["access_token"].clone();
        if data["refresh_token"].is_string() {
            reg["refresh"] = data["refresh_token"].clone();
        }
        reg["expires"] = json!(data["expires_in"].as_f64().map(|t| now() + t));
        self.save(reg).await
    }
    async fn token(&self, rejected: Option<&str>) -> Result<Option<String>> {
        self.check()?;
        let _guard = self.gate.lock().await;
        let (needs, reg) = {
            let s = self.state.lock().unwrap();
            (s.needs, s.credentials.clone())
        };
        if needs {
            return Err(self.required());
        }
        let Some(access) = reg["access"].as_str() else {
            return Ok(None);
        };
        if rejected.map_or_else(
            || reg["expires"].as_f64().is_none_or(|t| t > now() + 30.),
            |old| old != access,
        ) {
            return Ok(Some(access.into()));
        }
        let Some(refresh) = reg["refresh"].as_str() else {
            return Err(self.required());
        };
        self.exchange(
            reg.clone(),
            vec![("grant_type", "refresh_token"), ("refresh_token", refresh)],
        )
        .await?;
        Ok(self.state.lock().unwrap().credentials["access"]
            .as_str()
            .map(str::to_owned))
    }
    pub async fn send(&self, req: RequestBuilder) -> Result<Response> {
        let mut token = self.token(None).await?;
        for attempt in 0..2 {
            let mut request = req.try_clone().context("invalid request")?;
            if let Some(t) = &token {
                request = request.bearer_auth(t);
            }
            let response = request.send().await?;
            let step = response.status() == 403
                && response
                    .headers()
                    .get_all("www-authenticate")
                    .iter()
                    .any(|v| v.to_str().is_ok_and(|s| s.contains("insufficient_scope")));
            if response.status() != 401 && !step {
                return Ok(response);
            }
            if Self::is_static(&self.cfg) {
                return Ok(response);
            }
            let mut challenge = Challenge::read(&response);
            if step && challenge.metadata.is_none() {
                challenge.metadata = self.state.lock().unwrap().challenge.metadata.clone();
            }
            self.state.lock().unwrap().challenge = challenge;
            if step || attempt == 1 || token.is_none() {
                return Err(self.required());
            }
            token = self.token(token.as_deref()).await?;
        }
        unreachable!()
    }
    pub async fn logout(&self) -> Result<()> {
        ensure!(!Self::is_static(&self.cfg), "static credentials configured");
        let _guard = self.gate.lock().await;
        let reg = {
            let mut s = self.state.lock().unwrap();
            s.pending = None;
            s.completed = None;
            s.exchanging = None;
            s.needs = true;
            s.credentials.clone()
        };
        self.save(V::Null).await?;
        if reg["revoke"].is_string() {
            for field in ["refresh", "access"] {
                if let Some(t) = reg[field].as_str() {
                    let _ = self.form(&reg, "revoke", &[("token", t)])?.send().await;
                }
            }
        }
        Ok(())
    }
}
