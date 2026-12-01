# Release-notes heroes

Each feature in `releases/<version>.md` can open with a picture (`![alt](<version>/name.jpg)`).
They're rendered in Blender, headless, from small JSON files in `shots/<version>/<name>/`:

```sh
scripts/hero/render.sh 0.18.0
```

## On a MacBook (`device.json`, `render_device.py`)

XNotch on a MacBook Pro's screen, dropping from the notch, close up with very shallow focus.

- **The screen** is a rebuilt macOS desktop (`desktop/desktop.html`), rendered by Chromium at 3x.
  Everything on it comes from the JSON:
  - `wallpaper`: any image, or a system one (`"/System/Library/Desktop Pictures/Sonoma.heic#dark"`
    picks a dynamic wallpaper's dark image); `wallpaperDim` darkens a busy one.
  - `app`, `menus`, `clock`: the menu bar.
  - `dock`: app names, shown with their real icons from this Mac.
  - `windows`: images in window frames.
  - `items`: XNotch's UI, as 3x stills placed by their top centre (`x`, `y` as fractions of the
    screen, `width` in points; `radius` trims a screenshot's corners, `shadow` floats it).
- **The camera** looks at `focus` (a point on the screen, 0–1 from the top left) from `distance`,
  turned `yaw` degrees to the side and `pitch` above the screen. `look` aims elsewhere while
  keeping the focus. The model is about 100× life size, so `fstop` is about 100× smaller than a
  real lens: around 0.05 is a shallow portrait look.
- **The model** is third-party and stays out of the repository: put it in
  `~/.xnotch-hero/devices/macbook-pro-16/` (`macbook.blend` and its `textures/`). Its display
  object and geometry are measured in `SCREENS` in `render_device.py`.

## On a canvas (`shot.json`, `render_hero.py`)

Flat UI cards on a dark dotted canvas, tilted, with floating fragments, dotted links and bokeh.

## UI stills

The Walkie demo saves its real views: in `Extensions/Walkie/Demo`, run
`WALKIE_STILLS_SCALE=3 swift run WalkieDemo <folder> --stills`.
