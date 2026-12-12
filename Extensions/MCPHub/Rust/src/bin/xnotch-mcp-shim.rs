#[path = "../relay.rs"]
mod relay;
fn main() -> std::io::Result<()> {
    let home = std::env::var_os("HOME").ok_or_else(|| std::io::Error::other("HOME missing"))?;
    relay::shim(&std::path::PathBuf::from(home).join("Library/Application Support/XNotch/mcp"))
}
