// Render desktop.html at 3x from a spec: node render_desktop.mjs desktop.json out.png
//
// The spec's paths are relative to its own folder. `wallpaper` may be any image,
// including the system's .heic wallpapers; Dock entries name an app ("Safari") and
// get that app's real icon from this Mac, or give { "icon": "path.png" }.
// One-time setup: npm install --ignore-scripts (in this folder).
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, readdirSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, extname, isAbsolute, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { chromium } from "playwright-core";

const here = dirname(fileURLToPath(import.meta.url));
const [specPath, outPath] = process.argv.slice(2);
if (!specPath || !outPath) {
  console.error("usage: node render_desktop.mjs desktop.json out.png");
  process.exit(2);
}
const spec = JSON.parse(readFileSync(specPath, "utf8"));
const base = dirname(resolve(specPath));
const cache = join(homedir(), ".xnotch-hero", "cache");
mkdirSync(cache, { recursive: true });

const fileURL = (path) => pathToFileURL(isAbsolute(path) ? path : join(base, path)).href;

/**
 * Chromium can't show HEIC: the system wallpapers become a cached JPEG first.
 * "Mac Purple.heic#dark" picks the dark version a dynamic wallpaper keeps (#1, #2... any image).
 */
function viewable(path) {
  const [file, frame] = path.split("#");
  const full = isAbsolute(file) ? file : join(base, file);
  if (extname(full).toLowerCase() !== ".heic") return pathToFileURL(full).href;
  const index = frame === "dark" ? 1 : Number(frame || 0);
  const out = join(cache, `${full.replace(/[^A-Za-z0-9]+/g, "_")}-${index}.jpg`);
  if (!existsSync(out)) execFileSync("swift", [join(here, "heic_frame.swift"), full, out, String(index)], { stdio: "ignore" });
  return pathToFileURL(out).href;
}

/** An app's own icon, from its bundle, as a cached PNG. */
function appIcon(name) {
  const places = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/System/Library/CoreServices",
                  join(homedir(), "Applications")];
  const bundle = places.map((dir) => join(dir, `${name}.app`)).find((path) => existsSync(path));
  if (!bundle) throw new Error(`no app named ${name}`);
  const out = join(cache, `icon-${name.replace(/[^A-Za-z0-9]+/g, "_")}.png`);
  if (!existsSync(out)) {
    let file = "";
    try {
      file = execFileSync("defaults", ["read", join(bundle, "Contents/Info"), "CFBundleIconFile"], { encoding: "utf8" }).trim();
    } catch {}
    const resources = join(bundle, "Contents/Resources");
    const icns = [file, `${file}.icns`, "AppIcon.icns"].map((f) => join(resources, f)).find((p) => f(p))
      ?? readdirSync(resources).filter((f) => f.endsWith(".icns")).map((f) => join(resources, f))[0];
    if (!icns) throw new Error(`no icon in ${bundle}`);
    execFileSync("sips", ["-s", "format", "png", "--resampleWidth", "256", icns, "--out", out], { stdio: "ignore" });
  }
  return pathToFileURL(out).href;
  function f(path) { return path.endsWith(".icns") && existsSync(path); }
}

function headlessShell() {
  const browsers = join(homedir(), "Library/Caches/ms-playwright");
  for (const dir of readdirSync(browsers).filter((d) => d.startsWith("chromium_headless_shell")).sort().reverse()) {
    for (const sub of ["chrome-headless-shell-mac-arm64", "chrome-mac"]) {
      const path = join(browsers, dir, sub, "chrome-headless-shell");
      if (existsSync(path)) return path;
    }
  }
  throw new Error("no Playwright headless shell in ~/Library/Caches/ms-playwright");
}

const page_spec = {
  ...spec,
  wallpaper: spec.wallpaper && viewable(spec.wallpaper),
  dock: spec.dock === false ? false : (spec.dock ?? []).map((app) =>
    app === "|" ? "|" : typeof app === "string" ? { icon: appIcon(app) }
      : { ...app, icon: app.icon ? fileURL(app.icon) : appIcon(app.app) }),
  windows: (spec.windows ?? []).map((w) => ({ ...w, image: fileURL(w.image) })),
  items: (spec.items ?? []).map((item) => ({ ...item, image: fileURL(item.image) })),
  statusItems: (spec.statusItems ?? []).map(fileURL),
};

const browser = await chromium.launch({ executablePath: headlessShell(), args: ["--allow-file-access-from-files"] });
try {
  const page = await browser.newPage({ viewport: { width: 1728, height: 1117 }, deviceScaleFactor: spec.scale ?? 3 });
  await page.goto(pathToFileURL(join(here, "desktop.html")).href);
  await page.evaluate((s) => setup(s), page_spec);
  await page.screenshot({ path: outPath });
} finally {
  await browser.close();
}
console.log(`render_desktop: wrote ${outPath}`);
