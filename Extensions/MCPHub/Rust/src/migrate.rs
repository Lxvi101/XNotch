use super::*;
use security_framework::passwords::{get_generic_password, set_generic_password};
use std::os::unix::fs::OpenOptionsExt;
use toml_edit::{DocumentMut, Item, Table};
pub trait Vault {
    fn put(&self, key: &str, value: &V) -> Result<()>;
    fn get(&self, key: &str) -> Result<V>;
}
pub struct Keychain;
const SERVICE: &str = "dev.levi.XNotch.MCP";
impl Vault for Keychain {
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
    let enabled = t.remove("enabled").unwrap_or(json!(true)) == true
        && t.remove("disabled").unwrap_or(json!(false)) == false;
    if let Some(kind) = t.remove("type") {
        ensure!(
            kind == "stdio" || kind == "http",
            "unsupported transport for {name}"
        );
    }
    if let Some(headers) = t.remove("http_headers") {
        t.insert("headers".into(), headers);
    }
    for k in t.keys() {
        ensure!(
            matches!(
                k.as_str(),
                "url"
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
    let shared = name != "slay" && (http || matches!(name, "disko" | "dokploy"));
    let mut idle = if shared { 300 } else { 0 };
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
    Ok((
        cfg,
        json!({"enabled":enabled,"shared":shared,"always":name=="slay","idle":if name=="slay"{0}else{idle}}),
    ))
}

pub fn run(
    home: &Path,
    root: &Path,
    vault: &dyn Vault,
    write: impl Fn(&Path, &[u8]) -> Result<()>,
) -> Result<()> {
    let a = home.join(".claude.json");
    let b = home.join(".codex/config.toml");
    let registry = root.join("servers.json");
    ensure!(
        !registry.exists() && !a.is_symlink() && !b.is_symlink(),
        "existing registry or linked client config"
    );
    let old_a = fs::read(&a)?;
    let old_b = fs::read(&b)?;
    let mut claude: V = serde_json::from_slice(&old_a)?;
    let mut codex = std::str::from_utf8(&old_b)?.parse::<DocumentMut>()?;
    let mut defs = BTreeMap::new();
    let mut servers = json!({});
    let mut add = |entries: &V, project: Option<&str>| -> Result<()> {
        ensure!(
            entries.is_object() || entries.is_null(),
            "expected server table"
        );
        for (name, entry) in map(entries) {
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
            if let Some(prev) = defs.get(name) {
                ensure!(prev == &def, "conflicting definition for {name}");
                continue;
            }
            servers[name] = def.1.clone();
            if let Some(path) = project {
                servers[name]["enabled"] = json!(false);
                servers[name]["project"] = json!(path);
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
    let binary = root.join("xnotch-mcp-shim");
    claude["mcpServers"] = json!({"xnotch":{"command":binary,"args":["shim"]}});
    let mut table = Table::new();
    table["xnotch"] = Item::Table(Table::new());
    table["xnotch"]["command"] = toml_edit::value(binary.to_string_lossy().to_string());
    table["xnotch"]["args"] = toml_edit::value(["shim"].into_iter().collect::<toml_edit::Array>());
    codex["mcp_servers"] = Item::Table(table);
    let new_b = codex.to_string();
    new_b.parse::<DocumentMut>()?;
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH)?.as_micros();
    for (p, bytes) in [(&a, &old_a), (&b, &old_b)] {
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
    write(&registry, &serde_json::to_vec_pretty(&servers)?)?;
    if let Err(e) =
        write(&a, &serde_json::to_vec_pretty(&claude)?).and_then(|_| write(&b, new_b.as_bytes()))
    {
        save(&a, &old_a)?;
        fs::remove_file(registry)?;
        return Err(e);
    }
    Ok(())
}
