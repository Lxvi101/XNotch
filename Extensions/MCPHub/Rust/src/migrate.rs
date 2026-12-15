use super::*;
use security_framework::passwords::{
    delete_generic_password, get_generic_password, set_generic_password,
};
use std::os::unix::fs::OpenOptionsExt;
use toml_edit::{DocumentMut, Item, Table};
pub trait Vault: Send + Sync {
    fn delete(&self, key: &str) -> Result<()>;
    fn put(&self, key: &str, value: &V) -> Result<()>;
    fn get(&self, key: &str) -> Result<V>;
}
pub struct Keychain;
#[cfg(not(test))]
const SERVICE: &str = "dev.levi.XNotch.MCP";
#[cfg(test)]
const SERVICE: &str = "dev.levi.XNotch.MCP.tests";
impl Vault for Keychain {
    fn delete(&self, key: &str) -> Result<()> {
        match delete_generic_password(SERVICE, key) {
            Ok(()) => Ok(()),
            Err(e) if e.code() == -25300 => Ok(()),
            Err(e) => Err(e.into()),
        }
    }
    fn put(&self, key: &str, value: &V) -> Result<()> {
        set_generic_password(SERVICE, key, &serde_json::to_vec(value)?)?;
        Ok(())
    }
    fn get(&self, key: &str) -> Result<V> {
        Ok(serde_json::from_slice(&get_generic_password(
            SERVICE, key,
        )?)?)
    }
}

fn normalize(name: &str, mut cfg: V) -> Result<(V, V)> {
    let t = cfg.as_object_mut().context("invalid entry")?;
    let enabled = t.remove("enabled").unwrap_or(json!(true));
    let disabled = t.remove("disabled").unwrap_or(json!(false));
    ensure!(
        enabled.is_boolean() && disabled.is_boolean(),
        "invalid enable flag for {name}"
    );
    let enabled = enabled == true && disabled == false;
    let http = t.contains_key("url");
    if let Some(kind) = t.remove("type") {
        ensure!(
            if http {
                kind == "http" || kind == "sse"
            } else {
                kind == "stdio"
            },
            "unsupported transport for {name}"
        );
        if kind == "sse" {
            t.insert("type".into(), kind);
        }
    }
    ensure!(!t.contains_key("headersHelper"),"headersHelper for {name} would run shell code; replace with headers or env_http_headers before import");
    if let Some(headers) = t.remove("http_headers") {
        ensure!(
            t.insert("headers".into(), headers).is_none(),
            "duplicate headers for {name}"
        );
    }
    let mut policy = json!({});
    for k in ["enabled_tools", "disabled_tools", "scopes"] {
        if let Some(v) = t.get(k) {
            ensure!(
                v.is_array() && rows(v).all(V::is_string),
                "invalid {k} for {name}"
            );
        }
    }
    if let Some(list) = t.remove("enabled_tools") {
        policy["enabled_tools"] = list;
    }
    if let Some(list) = t.remove("disabled_tools") {
        for tool in rows(&list) {
            policy["tools"][text(tool)?] = json!({"enabled":false});
        }
    }
    for k in ["startup_timeout_sec", "tool_timeout_sec"] {
        if let Some(v) = t.get(k) {
            ensure!(
                v.as_f64()
                    .is_some_and(|v| v > 0. && Duration::try_from_secs_f64(v).is_ok()),
                "invalid {k} for {name}"
            );
        }
    }
    if http {
        t.insert("url".into(), json!(oauth::url(text(&t["url"])?)?.as_str()));
        if let Some(v) = t.get("oauth_resource") {
            oauth::url(text(v)?)?;
        }
        for k in ["headers", "env_http_headers"] {
            if let Some(v) = t.get(k) {
                ensure!(
                    v.is_object() && map(v).all(|(_, v)| v.is_string()),
                    "invalid {k} for {name}"
                );
            }
        }
        if let Some(v) = t.get_mut("oauth") {
            if let Some(obj) = v.as_object_mut() {
                for (from, to) in [
                    ("clientId", "client_id"),
                    ("clientSecret", "client_secret"),
                    ("callbackPort", "callback_port"),
                ] {
                    if let Some(v) = obj.remove(from) {
                        ensure!(
                            obj.insert(to.into(), v).is_none(),
                            "duplicate {to} for {name}"
                        );
                    }
                }
                ensure!(
                    !obj.contains_key("client_secret") || obj.contains_key("client_id"),
                    "missing OAuth client ID for {name}"
                );
                for (k, v) in obj {
                    ensure!(
                        match k.as_str() {
                            "client_id" | "client_secret" => v.is_string(),
                            "callback_port" => v.as_u64().is_some_and(|n| (1..=65535).contains(&n)),
                            "scopes" => v.is_array() && rows(v).all(V::is_string),
                            _ => false,
                        },
                        "unsupported or invalid oauth.{k} for {name}"
                    );
                }
            } else {
                ensure!(v.is_boolean(), "invalid oauth for {name}");
            }
        }
    }
    for k in t.keys() {
        ensure!(
            (http && matches!(k.as_str(), "type" | "oauth" | "scopes" | "oauth_resource"))
                || matches!(
                    k.as_str(),
                    "startup_timeout_sec"
                        | "tool_timeout_sec"
                        | "url"
                        | "command"
                        | "args"
                        | "cwd"
                        | "env"
                        | "headers"
                        | "env_vars"
                        | "env_http_headers"
                        | "bearer_token_env_var"
                ),
            "unsupported option for {name}: {k}"
        );
    }
    let http = cfg["url"].is_string();
    ensure!(
        http ^ cfg["command"].is_string(),
        "expected command or URL for {name}"
    );
    let shared = !http && matches!(name, "disko" | "dokploy");
    let mut idle = if shared || http { 300 } else { 0 };
    let lazy = |v: &V| {
        v.as_str()
            .and_then(|s| Path::new(s).file_name())
            .is_some_and(|s| s == "mcp-lazy.mjs" || s == "mcp-lazy")
    };
    if lazy(&cfg["command"]) || lazy(&cfg["args"][0]) {
        let args = cfg["args"].as_array().context("missing arguments")?;
        let sep = args.iter().position(|v| v == "--").context("missing --")?;
        if let Some(i) = args[..sep].iter().position(|v| v == "--idle") {
            idle = text(&args[i + 1])?.parse::<u64>()?;
        }
        let cmd = text(args.get(sep + 1).context("missing command")?)?.to_owned();
        cfg["args"] = json!(&args[sep + 2..]);
        cfg["command"] = json!(cmd);
    }
    for k in ["env_vars", "env_http_headers", "bearer_token_env_var"] {
        if let Some(v) = cfg.as_object_mut().unwrap().remove(k) {
            match k {
                "env_vars" => {
                    for item in rows(&v) {
                        let key = text(item)?;
                        cfg["env"][key] = json!(std::env::var(key)?);
                    }
                }
                "env_http_headers" => {
                    for (key, item) in map(&v) {
                        cfg["headers"][key] = json!(std::env::var(text(item)?)?);
                    }
                }
                _ => {
                    cfg["headers"]["Authorization"] =
                        json!(format!("Bearer {}", std::env::var(text(&v)?)?))
                }
            }
        }
    }
    policy["enabled"] = json!(enabled);
    policy["shared"] = json!(shared);
    policy["always"] = json!(name == "slay" && !http);
    policy["idle"] = json!(if name == "slay" && !http { 0 } else { idle });
    Ok((cfg, policy))
}

pub fn run(
    home: &Path,
    root: &Path,
    vault: &dyn Vault,
    write: impl Fn(&Path, &[u8]) -> Result<()>,
) -> Result<()> {
    import(home, root, vault, write, false)
}
pub fn import(
    home: &Path,
    root: &Path,
    vault: &dyn Vault,
    write: impl Fn(&Path, &[u8]) -> Result<()>,
    merge: bool,
) -> Result<()> {
    let a = home.join(".claude.json");
    let b = home.join(".codex/config.toml");
    let registry = root.join("servers.json");
    ensure!(
        registry.exists() == merge && !registry.is_symlink() && !a.is_symlink() && !b.is_symlink(),
        "existing registry or linked client config"
    );
    let old_a = fs::read(&a)?;
    let old_b = fs::read(&b)?;
    let mut claude: V = serde_json::from_slice(&old_a)?;
    let mut codex = std::str::from_utf8(&old_b)?.parse::<DocumentMut>()?;
    let binary = root.join("xnotch-mcp-shim");
    let previous = if merge {
        Some(fs::read(&registry)?)
    } else {
        None
    };
    let mut servers: V = if let Some(v) = &previous {
        serde_json::from_slice(v)?
    } else {
        json!({})
    };
    ensure!(servers.is_object(), "invalid registry");
    let mut defs: BTreeMap<String, (V, V)> = BTreeMap::new();
    let mut aliases = HashMap::<String, String>::new();
    let mut urls = HashMap::<String, String>::new();
    let mut add = |entries: &V, project: Option<&str>| -> Result<()> {
        ensure!(
            entries.is_object() || entries.is_null(),
            "expected server table"
        );
        for (name, entry) in map(entries) {
            // The installed relay entry may carry client options (e.g. Codex tool_timeout_sec).
            if merge && name == "xnotch" && entry["command"] == json!(binary) {
                continue;
            }
            ensure!(
                !name.is_empty()
                    && name != "xnotch"
                    && !name.contains("__")
                    && name
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c)),
                "unsupported server name"
            );
            let def = normalize(name, entry.clone())?;
            let canonical = if let Some(url) = def.0["url"].as_str() {
                urls.entry(oauth::url(url)?.to_string())
                    .or_insert_with(|| name.clone())
                    .clone()
            } else {
                name.clone()
            };
            ensure!(
                aliases
                    .insert(name.clone(), canonical.clone())
                    .is_none_or(|old| old == canonical),
                "conflicting definition for {name}"
            );
            let name = &canonical;
            if let Some(prev) = defs.get_mut(name) {
                // Merge complementary options, never silently replace credentials or policy.
                ensure!(
                    prev.0["url"] == def.0["url"] && prev.1["enabled"] == def.1["enabled"],
                    "conflicting definition for {name}"
                );
                if def.0["url"].is_null() {
                    ensure!(prev == &def, "conflicting definition for {name}");
                }
                for (old, new) in [(&mut prev.0, &def.0), (&mut prev.1, &def.1)] {
                    for (k, v) in map(new) {
                        ensure!(
                            old.get(k).is_none() || old[k] == *v,
                            "conflicting {k} for {name}"
                        );
                        old[k] = v.clone();
                    }
                }
                let paths = servers[name]["paths"].clone();
                servers[name] = prev.1.clone();
                if let (Some(path), Some(mut paths)) = (project, paths.as_array().cloned()) {
                    if !paths.contains(&json!(path)) {
                        paths.push(json!(path));
                    }
                    servers[name]["paths"] = V::Array(paths);
                    if prev.0["url"].is_null() {
                        servers[name]["enabled"] = json!(false);
                    }
                }
                continue;
            }
            ensure!(
                servers.get(name).is_none(),
                "existing hub definition for {name}"
            );
            servers[name] = def.1.clone();
            if let Some(path) = project {
                servers[name]["paths"] = json!([path]);
                if def.0["url"].is_null() {
                    servers[name]["enabled"] = json!(false);
                }
            }
            defs.insert(name.clone(), def);
        }
        Ok(())
    };
    add(&claude["mcpServers"], None)?;
    if codex.contains_key("mcp_servers") {
        let doc: V = toml_edit::de::from_str(std::str::from_utf8(&old_b)?)?;
        add(&doc["mcp_servers"], None)?;
    }
    if let Some(projects) = claude.get_mut("projects").and_then(V::as_object_mut) {
        for (path, project) in projects {
            if let Some(entries) = project.as_object_mut().and_then(|p| p.remove("mcpServers")) {
                add(&entries, Some(path))?;
            }
        }
    }
    ensure!(!defs.is_empty(), "no servers to import");

    // Keep options the user set on an existing relay entry instead of resetting it.
    let relay = &claude["mcpServers"]["xnotch"];
    claude["mcpServers"] = json!({"xnotch": if merge && relay["command"] == json!(binary) {
        relay.clone()
    } else {
        json!({"command":binary})
    }});
    let mut table = Table::new();
    match codex
        .get("mcp_servers")
        .and_then(|t| t.get("xnotch"))
        .filter(|e| merge && e.get("command").and_then(|c| c.as_str()) == binary.to_str())
    {
        Some(entry) => table["xnotch"] = entry.clone(),
        None => {
            table["xnotch"] = Item::Table(Table::new());
            table["xnotch"]["command"] = toml_edit::value(binary.to_string_lossy().to_string());
        }
    }
    codex["mcp_servers"] = Item::Table(table);
    let new_b = codex.to_string();
    new_b.parse::<DocumentMut>()?;
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_micros();
    for (p, bytes) in [(&a, &old_a), (&b, &old_b)]
        .into_iter()
        .chain(previous.as_ref().map(|v| (&registry, v)))
    {
        let backup = p.with_file_name(format!(
            "{}.before-xnotch-{stamp}",
            p.file_name().unwrap().to_string_lossy()
        ));
        let mut f = fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(backup)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    for (name, (launch, _)) in defs {
        let key = id();
        vault.put(&key, &launch)?;
        servers[&name]["keychain"] = json!(key);
    }
    ensure!(
        fs::read(&a)? == old_a && fs::read(&b)? == old_b,
        "config changed during import"
    );
    ensure!(
        fs::read(&registry).ok() == previous,
        "registry changed during import"
    );
    write(&registry, &serde_json::to_vec_pretty(&servers)?)?;
    if let Err(e) =
        write(&a, &serde_json::to_vec_pretty(&claude)?).and_then(|_| write(&b, new_b.as_bytes()))
    {
        save(&a, &old_a)?;
        if let Some(prev) = previous {
            save(&registry, &prev)?;
        } else {
            fs::remove_file(registry)?;
        }
        return Err(e);
    }
    Ok(())
}
