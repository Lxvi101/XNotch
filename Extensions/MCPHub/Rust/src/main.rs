use anyhow::{bail, ensure, Context, Result};
use serde_json::{json, Value as V};
use std::{
    collections::{BTreeMap, HashMap},
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::{broadcast, mpsc, oneshot, OnceCell};

mod hub;
mod migrate;
mod oauth;
mod peer;
mod relay;
mod server;
#[cfg(test)]
mod tests;

fn now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}
fn id() -> String {
    uuid::Uuid::new_v4().simple().to_string()
}
fn save(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut tmp = tempfile::NamedTempFile::new_in(path.parent().context("missing parent")?)?;
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    tmp.persist(path)?;
    Ok(())
}
fn text(v: &V) -> Result<&str> {
    v.as_str().context("expected string")
}
fn map(v: &V) -> impl Iterator<Item = (&String, &V)> {
    v.as_object().into_iter().flatten()
}
fn rows(v: &V) -> impl Iterator<Item = &V> {
    v.as_array().into_iter().flatten()
}

fn main() -> Result<()> {
    unsafe {
        libc::umask(0o077);
    }
    let home = PathBuf::from(std::env::var_os("HOME").context("HOME missing")?);
    let root = home.join("Library/Application Support/XNotch/mcp");
    let args: Vec<_> = std::env::args().skip(1).collect();
    let runtime = || {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
    };
    match args.first().map(String::as_str) {
        None | Some("shim") => Ok(relay::shim(&root)?),
        Some("login" | "logout") if args.len() == 2 => {
            runtime()?.block_on(server::cli(&root, &args[0], &args[1]))
        }
        Some("daemon") => runtime()?.block_on(server::run(root)),
        Some("migrate") if args == ["migrate", "--apply", "--merge"] => {
            migrate::import(&home, &root, &migrate::Keychain, save, true)
        }
        Some("migrate") if args == ["migrate", "--apply"] => {
            migrate::run(&home, &root, &migrate::Keychain, save)
        }
        _ => bail!("usage: xnotch-mcp daemon | shim | login <server> | logout <server> | migrate --apply [--merge]"),
    }
}
