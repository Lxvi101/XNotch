"""Render a release-notes hero on a real device: XNotch on a MacBook Pro's screen,
dropping from the notch, seen up close with very shallow depth of field.

Run headless (one render at a time on this Mac):

    blender -b --factory-startup -P scripts/hero/render_device.py -- shot.json

The shot file (paths relative to it):

    {
      "output": "../../releases/0.18.0/walkie.jpg",
      "device": "macbook-pro-16",
      "screen": {
        "items": [
          {"image": "panel.png", "x": 0.5, "y": 0.0}
        ]
      },
      "focus": [0.5, 0.12],
      "camera": {"yaw": -28, "pitch": 12, "distance": 26, "lens": 85, "roll": -3},
      "fstop": 0.35
    }

`device` names a model in ~/.xnotch-hero/devices/<name>/ (macbook.blend and its
textures/): third-party models stay out of the repository. The screen is a macOS
desktop built at 3x the display's points: the device's own wallpaper (or
`screen.wallpaper`), a menu bar from `screen.menubar` (left and right halves of a
still, at 3x), and `items`, UI images at 3x placed by their top centre (`x`, `y` as
fractions of the screen), so a notch panel at y 0 hangs from the notch. The camera
looks at `focus` (a point on the screen, same fractions) from `distance`, turned
`yaw` degrees to the side and `pitch` above the screen's normal, and focuses there.
"""
import json
import math
import pathlib
import subprocess
import sys

import bpy
import numpy as np
from mathutils import Quaternion, Vector

DEVICES = pathlib.Path.home() / ".xnotch-hero" / "devices"

# Where the display is in each model, measured once (world space): its bottom-left
# corner, the vectors along its width and height, the object carrying it, and its
# size in points.
SCREENS = {
    "macbook-pro-16": {
        "object": "VQmfhbMzfNAuKAD",
        "origin": (-17.193, 13.155, 1.292),
        "right": (34.386, 0.0, 0.0),
        "up": (0.0, 7.603, 20.915),
        "points": (1728, 1117),
        "wallpaper": "ZbkxTwJvUxtZsLy.png",
        "menubar": 37,
    },
}


def argv_spec() -> tuple[dict, pathlib.Path]:
    args = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    if not args:
        sys.exit("usage: blender -b --factory-startup -P render_device.py -- shot.json")
    path = pathlib.Path(args[0]).resolve()
    return json.loads(path.read_text()), path.parent


def hex_color(text: str) -> tuple:
    text = text.lstrip("#")
    srgb = [int(text[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    return (*[c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in srgb], 1.0)


# MARK: Screen

def load_rgba(path: pathlib.Path) -> np.ndarray:
    """An image as straight sRGB floats, top row first."""
    image = bpy.data.images.load(str(path))
    w, h = image.size
    pixels = np.empty(w * h * 4, dtype=np.float32)
    image.pixels.foreach_get(pixels)
    pixels = pixels.reshape(h, w, 4)[::-1].copy()
    if image.is_float:
        rgb = pixels[..., :3]
        pixels[..., :3] = np.where(rgb <= 0.0031308, rgb * 12.92, 1.055 * np.power(np.clip(rgb, 0, None), 1 / 2.4) - 0.055)
    bpy.data.images.remove(image)
    return pixels


def resize(pixels: np.ndarray, width: int, height: int) -> np.ndarray:
    """Bilinear resize, enough for a wallpaper that ends up out of focus anyway."""
    h, w = pixels.shape[:2]
    ys = np.clip((np.arange(height) + 0.5) * h / height - 0.5, 0, h - 1)
    xs = np.clip((np.arange(width) + 0.5) * w / width - 0.5, 0, w - 1)
    y0, x0 = ys.astype(int), xs.astype(int)
    y1, x1 = np.minimum(y0 + 1, h - 1), np.minimum(x0 + 1, w - 1)
    fy, fx = (ys - y0)[:, None, None], (xs - x0)[None, :, None]
    top = pixels[y0][:, x0] * (1 - fx) + pixels[y0][:, x1] * fx
    bottom = pixels[y1][:, x0] * (1 - fx) + pixels[y1][:, x1] * fx
    return top * (1 - fy) + bottom * fy


def paste(canvas: np.ndarray, item: np.ndarray, left: int, top: int) -> None:
    h, w = item.shape[:2]
    H, W = canvas.shape[:2]
    x0, y0 = max(left, 0), max(top, 0)
    x1, y1 = min(left + w, W), min(top + h, H)
    if x0 >= x1 or y0 >= y1:
        return
    part = item[y0 - top:y1 - top, x0 - left:x1 - left]
    alpha = part[..., 3:4]
    canvas[y0:y1, x0:x1, :3] = part[..., :3] * alpha + canvas[y0:y1, x0:x1, :3] * (1 - alpha)


def build_screen(spec: dict, folder: pathlib.Path, device: dict, model: pathlib.Path) -> pathlib.Path:
    """The desktop on the display, at 3x its points, written next to the output."""
    screen = spec.get("screen", {})
    W, H = device["points"][0] * 3, device["points"][1] * 3
    out = (folder / spec["output"]).resolve().with_suffix(".screen.png")
    if "desktop" in screen:
        # A rebuilt macOS desktop (scripts/hero/desktop), rendered by Chromium at 3x.
        desktop = folder / ".desktop.json"
        desktop.write_text(json.dumps({**screen["desktop"], "notch": False}))
        script = pathlib.Path(__file__).resolve().parent / "desktop" / "render_desktop.mjs"
        try:
            subprocess.run(["node", str(script), str(desktop), str(out)], check=True)
        finally:
            desktop.unlink(missing_ok=True)
        return out
    wallpaper_path = folder / screen["wallpaper"] if "wallpaper" in screen else model / "textures" / device["wallpaper"]
    canvas = resize(load_rgba(wallpaper_path), W, H)
    canvas[..., 3] = 1
    bar = device["menubar"] * 3
    # The menu bar: a darker band of the wallpaper with the menus on it.
    canvas[:bar, :, :3] *= 0.55
    if "menubar" in screen:
        for side in ("left", "right"):
            if side in screen["menubar"]:
                strip = load_rgba(folder / screen["menubar"][side])
                top = (bar - strip.shape[0]) // 2
                paste(canvas, strip, 0 if side == "left" else W - strip.shape[1], top)
    for item in screen.get("items", []):
        pixels = load_rgba(folder / item["image"])
        scale = float(item.get("scale", 1.0))
        if scale != 1.0:
            pixels = resize(pixels, int(pixels.shape[1] * scale), int(pixels.shape[0] * scale))
        left = int(float(item.get("x", 0.5)) * W - pixels.shape[1] / 2)
        top = int(float(item.get("y", 0.0)) * H)
        paste(canvas, pixels, left, top)
    image = bpy.data.images.new("Screen", W, H, alpha=False)
    image.pixels.foreach_set(np.ascontiguousarray(canvas[::-1]).ravel())
    image.file_format = "PNG"
    image.save(filepath=str(out))
    bpy.data.images.remove(image)
    return out


# MARK: Scene

def load_device(model: pathlib.Path) -> None:
    with bpy.data.libraries.load(str(model / "macbook.blend"), link=False) as (source, target):
        target.objects = list(source.objects)
    for obj in target.objects:
        if obj is not None:
            bpy.context.scene.collection.objects.link(obj)
    textures = model / "textures"
    for image in bpy.data.images:
        if not image.filepath or image.name == "Render Result":
            continue
        stem = pathlib.Path(image.name).stem
        found = [p for p in textures.iterdir() if p.stem == stem] or [p for p in textures.iterdir() if p.stem.startswith(stem)]
        if found:
            image.filepath = str(found[0])
            image.reload()


def screen_material(path: pathlib.Path, brightness: float, spec: dict) -> bpy.types.Material:
    """The display: the desktop lit from within under a faint glassy reflection."""
    material = bpy.data.materials.new("Display")
    material.use_nodes = True
    tree = material.node_tree
    tree.nodes.clear()
    out = tree.nodes.new("ShaderNodeOutputMaterial")
    uv = tree.nodes.new("ShaderNodeUVMap")
    texture = tree.nodes.new("ShaderNodeTexImage")
    texture.image = bpy.data.images.load(str(path))
    texture.interpolation = "Cubic"
    tree.links.new(uv.outputs["UV"], texture.inputs["Vector"])
    light = tree.nodes.new("ShaderNodeEmission")
    light.inputs["Strength"].default_value = brightness
    tree.links.new(texture.outputs["Color"], light.inputs["Color"])
    glass = tree.nodes.new("ShaderNodeBsdfGlossy")
    glass.inputs["Roughness"].default_value = 0.05
    weight = tree.nodes.new("ShaderNodeLayerWeight")
    # A hint of glass: more and the studio's softboxes show up as blobs on the screen.
    weight.inputs["Blend"].default_value = float(spec.get("glare", 0.025))
    mix = tree.nodes.new("ShaderNodeMixShader")
    tree.links.new(weight.outputs["Fresnel"], mix.inputs["Fac"])
    tree.links.new(light.outputs[0], mix.inputs[1])
    tree.links.new(glass.outputs[0], mix.inputs[2])
    tree.links.new(mix.outputs[0], out.inputs["Surface"])
    return material


def screen_point(device: dict, u: float, v: float) -> Vector:
    """A point on the display, u across from the left, v down from the top."""
    origin, right, up = (Vector(device[k]) for k in ("origin", "right", "up"))
    return origin + right * u + up * (1 - v)


def add_studio(spec: dict) -> None:
    """Dark backdrop for the camera; a soft studio for light and reflections on the metal."""
    scene = bpy.context.scene
    world = bpy.data.worlds.new("World")
    world.use_nodes = True
    tree = world.node_tree
    tree.nodes.clear()
    out = tree.nodes.new("ShaderNodeOutputWorld")
    studio = tree.nodes.new("ShaderNodeBackground")
    studio.inputs["Strength"].default_value = float(spec.get("studio", 0.35))
    hdri = next(iter(pathlib.Path(bpy.utils.resource_path("LOCAL")).glob("datafiles/studiolights/world/studio.exr")), None)
    if hdri:
        env = tree.nodes.new("ShaderNodeTexEnvironment")
        env.image = bpy.data.images.load(str(hdri))
        tree.links.new(env.outputs["Color"], studio.inputs["Color"])
    backdrop = tree.nodes.new("ShaderNodeBackground")
    backdrop.inputs["Color"].default_value = hex_color(spec.get("background", "#050507"))
    path = tree.nodes.new("ShaderNodeLightPath")
    mix = tree.nodes.new("ShaderNodeMixShader")
    tree.links.new(path.outputs["Is Camera Ray"], mix.inputs["Fac"])
    tree.links.new(studio.outputs[0], mix.inputs[1])
    tree.links.new(backdrop.outputs[0], mix.inputs[2])
    tree.links.new(mix.outputs[0], out.inputs["Surface"])
    scene.world = world
    # Up and to the right: it lights the aluminium, and its reflection in the screen
    # glass falls away from a camera on the left instead of across the picture.
    bpy.ops.object.light_add(type="AREA", location=tuple(spec.get("key_at", (45, -15, 70))))
    key = bpy.context.active_object
    key.data.energy = float(spec.get("key", 120000))
    key.data.size = 30
    key.rotation_euler = (Vector((0, 10, 5)) - key.location).to_track_quat("-Z", "Y").to_euler()


def add_camera(spec: dict, device: dict) -> None:
    c = spec.get("camera", {})
    fu, fv = spec.get("focus", [0.5, 0.15])
    target = screen_point(device, fu, fv)
    right = Vector(device["right"]).normalized()
    up = Vector(device["up"]).normalized()
    normal = right.cross(up).normalized()
    if normal.y > 0:
        normal = -normal
    yaw, pitch = math.radians(float(c.get("yaw", -28))), math.radians(float(c.get("pitch", 10)))
    direction = (normal * math.cos(yaw) + right * math.sin(yaw)) * math.cos(pitch) + up * math.sin(pitch)
    bpy.ops.object.camera_add()
    camera = bpy.context.active_object
    camera.data.lens = float(c.get("lens", 85))
    camera.data.sensor_width = 36
    camera.data.clip_end = 2000
    look_u, look_v = spec.get("look", [fu, fv])
    look = screen_point(device, look_u, look_v)
    camera.location = target + direction.normalized() * float(c.get("distance", 26))
    aim = (look - camera.location).to_track_quat("-Z", "Y")
    camera.rotation_euler = (aim @ Quaternion((0, 0, 1), math.radians(float(c.get("roll", 0))))).to_euler()
    focus = bpy.data.objects.new("Focus", None)
    focus.location = target
    bpy.context.scene.collection.objects.link(focus)
    camera.data.dof.use_dof = True
    camera.data.dof.focus_object = focus
    camera.data.dof.aperture_fstop = float(spec.get("fstop", 0.35))
    bpy.context.scene.camera = camera


# MARK: Render

def use_gpu() -> None:
    preferences = bpy.context.preferences.addons["cycles"].preferences
    for kind in ("METAL", "OPTIX", "CUDA", "HIP"):
        try:
            preferences.compute_device_type = kind
            break
        except TypeError:
            continue
    preferences.get_devices()
    for device in preferences.devices:
        device.use = True
    bpy.context.scene.cycles.device = "GPU"


def render(spec: dict, raw: pathlib.Path) -> None:
    scene = bpy.context.scene
    width, height = spec.get("size", [1920, 1080])
    # Rendered larger and scaled down in finish(): crisp edges and text, nothing for a denoiser to smear.
    supersample = int(spec.get("supersample", 2))
    scene.render.resolution_x, scene.render.resolution_y = int(width) * supersample, int(height) * supersample
    scene.render.resolution_percentage = 100
    scene.render.engine = "CYCLES"
    use_gpu()
    scene.cycles.samples = int(spec.get("samples", 160))
    scene.cycles.use_denoising = True
    # Standard, not a filmic transform: a screen should show the screenshot's own colours,
    # and filmic curves wash them out.
    scene.view_settings.view_transform = "Standard"
    scene.view_settings.look = "None"
    scene.render.image_settings.file_format = "PNG"
    scene.render.image_settings.color_depth = "16"
    scene.render.filepath = str(raw)
    bpy.ops.render.render(write_still=True)


def _box(x: np.ndarray, r: int, axis: int) -> np.ndarray:
    pad = [(0, 0)] * x.ndim
    pad[axis] = (r + 1, r)
    c = np.cumsum(np.pad(x, pad, mode="edge"), axis=axis)
    n = x.shape[axis]
    return (np.take(c, np.arange(2 * r + 1, 2 * r + 1 + n), axis=axis) - np.take(c, np.arange(n), axis=axis)) / (2 * r + 1)


def blur(x: np.ndarray, sigma: float) -> np.ndarray:
    """A Gaussian blur, near enough: three box passes on each axis."""
    r = max(1, int(round(sigma * 0.87)))
    for _ in range(3):
        x = _box(_box(x, r, 0), r, 1)
    return x


def finish(source: pathlib.Path, output: pathlib.Path, spec: dict) -> None:
    """Scale the supersampled frame down, then a light finish: vibrance and a vignette."""
    pixels = load_rgba(source)
    factor = int(spec.get("supersample", 2))
    if factor > 1:
        h0, w0 = pixels.shape[:2]
        pixels = pixels[:h0 - h0 % factor, :w0 - w0 % factor]
        pixels = pixels.reshape(h0 // factor, factor, w0 // factor, factor, 4).mean(axis=(1, 3))
    rgb = pixels[..., :3]
    h, w = rgb.shape[:2]
    vibrance = float(spec.get("vibrance", 0.18))
    if vibrance > 0:
        # More colour where there's little: lifts the muted parts without clipping the bright ones.
        grey = rgb.mean(axis=2, keepdims=True)
        chroma = rgb.max(axis=2, keepdims=True) - rgb.min(axis=2, keepdims=True)
        rgb = np.clip(grey + (rgb - grey) * (1 + vibrance * (1 - chroma)), 0, 1)
    bloom = float(spec.get("bloom", 0.0))
    if bloom > 0:
        # Light spills around bright text and lines, as through a real lens: what makes a
        # dark UI glow instead of looking printed.
        luma = rgb.max(axis=2, keepdims=True)
        threshold = float(spec.get("bloom_threshold", 0.55))
        bright = rgb * np.clip((luma - threshold) / (1 - threshold), 0, 1)
        scale = w / 1920
        glow = sum(blur(bright, r * scale) for r in (3, 10, 30, 80)) / 4
        tint = np.array(hex_color(spec.get("bloom_tint", "#ffffff"))[:3], dtype=np.float32)
        rgb = 1 - (1 - rgb) * (1 - np.clip(glow * bloom * tint, 0, 1))  # screen blend
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    cx, cy = (w - 1) / 2, (h - 1) / 2
    radius = np.sqrt(((xs - cx) / cx) ** 2 + ((ys - cy) / cy) ** 2)
    fringe = float(spec.get("fringe", 0.0))
    if fringe > 0:
        for channel, sign in ((0, 1.0), (2, -1.0)):
            scale = 1 + sign * fringe * radius
            sx = np.clip((cx + (xs - cx) * scale).round().astype(int), 0, w - 1)
            sy = np.clip((cy + (ys - cy) * scale).round().astype(int), 0, h - 1)
            rgb[..., channel] = rgb[sy, sx, channel]
    vignette = float(spec.get("vignette", 0.25))
    if vignette > 0:
        rgb *= (1 - vignette * np.clip(radius / 1.42, 0, 1) ** 2.2)[..., None]
    grain = float(spec.get("grain", 0.0))
    if grain > 0:
        noise = np.random.default_rng(7).normal(0, grain, (h, w)).astype(np.float32)
        luma = np.clip(rgb.mean(axis=2), 0, 1)
        rgb += (noise * (0.25 + 3.0 * np.sqrt(luma) * (1 - luma)))[..., None]
    out = np.ones((h, w, 4), dtype=np.float32)
    out[..., :3] = np.clip(rgb, 0, 1)
    final = bpy.data.images.new("Final", w, h, alpha=False)
    final.pixels.foreach_set(np.ascontiguousarray(out[::-1]).ravel())
    final.file_format = "JPEG"
    final.save(filepath=str(output), quality=90)


def main() -> None:
    spec, folder = argv_spec()
    output = (folder / spec["output"]).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    name = spec.get("device", "macbook-pro-16")
    device, model = SCREENS[name], DEVICES / name
    bpy.ops.wm.read_factory_settings(use_empty=True)
    screen_path = build_screen(spec, folder, device, model)
    load_device(model)
    display = bpy.data.objects[device["object"]]
    display.data.materials.clear()
    display.data.materials.append(screen_material(screen_path, float(spec.get("brightness", 1.1)), spec))
    add_studio(spec)
    add_camera(spec, device)
    raw = output.with_suffix(".raw.png")
    render(spec, raw)
    finish(raw, output, spec)
    raw.unlink(missing_ok=True)
    screen_path.unlink(missing_ok=True)
    print(f"render_hero: wrote {output}")


main()
