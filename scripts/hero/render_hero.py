"""Render a release-notes hero in 2.5D: flat UI cards on a dark canvas, seen through
a tilted camera with very shallow depth of field, finished like film (bloom,
vignette, a touch of colour fringing and grain).

Run headless (one render at a time on this Mac):

    blender -b --factory-startup -P scripts/hero/render_hero.py -- shot.json

The shot file (paths relative to it):

    {
      "output": "../../releases/0.18.0/walkie.jpg",
      "size": [1920, 1080],
      "layers": [
        {"image": "conversation.png", "width": 2.0},
        {"image": "status.png", "width": 0.9, "at": [0.95, -0.45], "lift": 0.12}
      ],
      "focus": [0.3, -0.1],
      "look": [0.0, 0.0],
      "camera": {"tilt": 52, "yaw": -24, "roll": -6, "distance": 3.0, "lens": 50},
      "fstop": 0.9,
      "accent": "#6E5BFF"
    }

Layers are flat cards lying on the canvas, centred on `at` (x, y in the units of
`width`). `lift` floats one above the canvas with a soft shadow under it: depth
without thickness. `brightness` dims a card (fragments in the background), `flatten`
takes the wallpaper's soft streaks out of a translucent window's screenshot.
`links` draw dotted curves between points (`from`, `to`, `bend`, `color`), and
`orbs` are small lights (`at` with a height, `size`, `color`) that blur into bokeh. `glow` spills the accent colour onto the canvas around a card.
The camera looks at `look` (default: `focus`) from `tilt` degrees off vertical,
turned by `yaw` and rolled by `roll`, and focuses on `focus`; a small `fstop`
blurs more. `bloom`, `grain`, `vignette` and `fringe` set the finish (0 turns one
off).
"""
import json
import math
import pathlib
import sys

import bpy
import numpy as np
from mathutils import Quaternion, Vector


def argv_spec() -> tuple[dict, pathlib.Path]:
    args = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    if not args:
        sys.exit("usage: blender -b --factory-startup -P render_hero.py -- shot.json")
    path = pathlib.Path(args[0]).resolve()
    return json.loads(path.read_text()), path.parent


def hex_color(text: str, alpha: float = 1.0) -> tuple:
    text = text.lstrip("#")
    srgb = [int(text[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    linear = [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in srgb]
    return (*linear, alpha)


def node(tree, kind: str, location=(0, 0)):
    created = tree.nodes.new(kind)
    created.location = location
    return created


def new_material(name: str) -> tuple[bpy.types.Material, bpy.types.NodeTree]:
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    if hasattr(material, "surface_render_method"):
        material.surface_render_method = "BLENDED"
    tree = material.node_tree
    tree.nodes.clear()
    return material, tree


# MARK: Masks

def blur(alpha: np.ndarray, radius: int) -> np.ndarray:
    """Three box-blur passes each way (close to Gaussian), without scipy."""
    size = 2 * radius + 1
    for axis in (0, 1):
        for _ in range(3):
            pad = [(radius, radius) if a == axis else (0, 0) for a in (0, 1)]
            summed = np.cumsum(np.pad(alpha, pad), axis=axis, dtype=np.float64)
            summed = np.insert(summed, 0, 0, axis=axis)
            alpha = (summed[size:] - summed[:-size]) / size if axis == 0 else (summed[:, size:] - summed[:, :-size]) / size
    return alpha.astype(np.float32)


def rounded_mask(w: int, h: int, r: float) -> np.ndarray:
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    dx = np.maximum(np.maximum(r - xs, xs - (w - 1 - r)), 0)
    dy = np.maximum(np.maximum(r - ys, ys - (h - 1 - r)), 0)
    return np.clip(r - np.sqrt(dx * dx + dy * dy) + 0.5, 0, 1)


def soft_mask(name: str, aspect: float, corner: float, softness: float, pad: float) -> bpy.types.Image:
    """A rounded rectangle, blurred, with `pad` (a fraction of its width) around it."""
    w = 512
    h = max(8, int(w / aspect))
    margin = int(pad * w)
    full = np.zeros((h + 2 * margin, w + 2 * margin), dtype=np.float32)
    full[margin:margin + h, margin:margin + w] = rounded_mask(w, h, corner * min(w, h))
    full = blur(full, max(1, int(softness * w)))
    image = bpy.data.images.new(name, full.shape[1], full.shape[0], alpha=True, float_buffer=True)
    pixels = np.zeros((full.shape[0], full.shape[1], 4), dtype=np.float32)
    pixels[..., 3] = full
    image.pixels.foreach_set(pixels.ravel())
    image.update()
    return image


# MARK: Materials

def canvas_material(dots: float) -> bpy.types.Material:
    """The canvas the cards lie on: near-black with a fine grid of faint dots."""
    material, tree = new_material("Canvas")
    out = node(tree, "ShaderNodeOutputMaterial", (900, 0))
    coords = node(tree, "ShaderNodeTexCoord", (-900, 0))
    scale = node(tree, "ShaderNodeVectorMath", (-700, 0))
    scale.operation = "SCALE"
    scale.inputs["Scale"].default_value = dots
    tree.links.new(coords.outputs["Object"], scale.inputs[0])
    cell = node(tree, "ShaderNodeVectorMath", (-520, 0))
    cell.operation = "FRACTION"
    tree.links.new(scale.outputs[0], cell.inputs[0])
    centre = node(tree, "ShaderNodeVectorMath", (-340, 0))
    centre.operation = "SUBTRACT"
    centre.inputs[1].default_value = (0.5, 0.5, 0.0)
    tree.links.new(cell.outputs[0], centre.inputs[0])
    length = node(tree, "ShaderNodeVectorMath", (-160, 0))
    length.operation = "LENGTH"
    tree.links.new(centre.outputs[0], length.inputs[0])
    dot = node(tree, "ShaderNodeMapRange", (20, 0))
    dot.inputs["From Min"].default_value = 0.075
    dot.inputs["From Max"].default_value = 0.045
    tree.links.new(length.outputs["Value"], dot.inputs["Value"])
    strength = node(tree, "ShaderNodeMath", (220, 0))
    strength.operation = "MULTIPLY"
    strength.inputs[1].default_value = 0.05
    tree.links.new(dot.outputs["Result"], strength.inputs[0])
    ground = node(tree, "ShaderNodeEmission", (420, 120))
    ground.inputs["Color"].default_value = hex_color("#08080B")
    sparkle = node(tree, "ShaderNodeEmission", (420, -80))
    sparkle.inputs["Color"].default_value = (0.8, 0.8, 0.9, 1)
    tree.links.new(strength.outputs[0], sparkle.inputs["Strength"])
    both = node(tree, "ShaderNodeAddShader", (650, 0))
    tree.links.new(ground.outputs[0], both.inputs[0])
    tree.links.new(sparkle.outputs[0], both.inputs[1])
    tree.links.new(both.outputs[0], out.inputs["Surface"])
    return material


def card_material(name: str, image: bpy.types.Image, brightness: float) -> bpy.types.Material:
    """The UI itself, lit from within, as on a screen."""
    material, tree = new_material(name)
    out = node(tree, "ShaderNodeOutputMaterial", (700, 0))
    texture = node(tree, "ShaderNodeTexImage", (-500, 0))
    texture.image = image
    texture.interpolation = "Cubic"
    emission = node(tree, "ShaderNodeEmission", (0, -100))
    emission.inputs["Strength"].default_value = brightness
    tree.links.new(texture.outputs["Color"], emission.inputs["Color"])
    clear = node(tree, "ShaderNodeBsdfTransparent", (0, 120))
    mix = node(tree, "ShaderNodeMixShader", (300, 0))
    tree.links.new(texture.outputs["Alpha"], mix.inputs["Fac"])
    tree.links.new(clear.outputs[0], mix.inputs[1])
    tree.links.new(emission.outputs[0], mix.inputs[2])
    tree.links.new(mix.outputs[0], out.inputs["Surface"])
    return material


def masked_material(name: str, mask: bpy.types.Image, color: tuple, strength: float, opacity: float) -> bpy.types.Material:
    """A shadow (black, `opacity`) or a glow (coloured light, `strength`) shaped by a soft mask."""
    material, tree = new_material(name)
    out = node(tree, "ShaderNodeOutputMaterial", (700, 0))
    texture = node(tree, "ShaderNodeTexImage", (-500, 0))
    texture.image = mask
    texture.extension = "CLIP"
    fac = node(tree, "ShaderNodeMath", (-200, 0))
    fac.operation = "MULTIPLY"
    fac.inputs[1].default_value = opacity
    tree.links.new(texture.outputs["Alpha"], fac.inputs[0])
    clear = node(tree, "ShaderNodeBsdfTransparent", (0, 120))
    surface = node(tree, "ShaderNodeEmission", (0, -100))
    surface.inputs["Color"].default_value = color
    surface.inputs["Strength"].default_value = strength
    mix = node(tree, "ShaderNodeMixShader", (300, 0))
    tree.links.new(fac.outputs[0], mix.inputs["Fac"])
    tree.links.new(clear.outputs[0], mix.inputs[1])
    tree.links.new(surface.outputs[0], mix.inputs[2])
    tree.links.new(mix.outputs[0], out.inputs["Surface"])
    return material


# MARK: Scene

def plane(name: str, width: float, height: float, location, turn: float) -> bpy.types.Object:
    bpy.ops.mesh.primitive_plane_add(size=1)
    obj = bpy.context.active_object
    obj.name = name
    obj.scale = (width, height, 1)
    obj.location = location
    obj.rotation_euler.z = turn
    bpy.ops.object.transform_apply(scale=True)
    return obj


def add_card(spec: dict, folder: pathlib.Path, index: int, accent: tuple) -> None:
    image = bpy.data.images.load(str((folder / spec["image"]).resolve()))
    image.alpha_mode = "STRAIGHT"
    w, h = image.size
    corner = float(spec.get("corner", 0.035))
    pixels = np.empty(w * h * 4, dtype=np.float32)
    image.pixels.foreach_get(pixels)
    pixels = pixels.reshape(h, w, 4)
    pixels[..., 3] *= rounded_mask(w, h, corner * min(w, h))
    flatten = float(spec.get("flatten", 0.0))
    if flatten > 0:
        # A translucent window shows the wallpaper behind it as soft streaks. Take out the
        # slow changes in brightness and keep the sharp ones: the text and icons stay.
        small = pixels[::4, ::4, :3].mean(axis=2)
        haze = blur(small, max(2, int(0.04 * small.shape[1])))
        haze = np.repeat(np.repeat(haze, 4, axis=0), 4, axis=1)[:h, :w]
        floor = np.percentile(haze, 5)
        pixels[..., :3] = np.clip(pixels[..., :3] - flatten * (haze - floor)[..., None], 0, None)
    image.pixels.foreach_set(pixels.ravel())
    image.update()
    width = float(spec.get("width", 2.0))
    height = width * h / w
    at = spec.get("at", [0, 0])
    lift = float(spec.get("lift", 0.0))
    turn = math.radians(float(spec.get("turn", 0)))
    # Later cards draw over earlier ones even at the same height.
    order = 0.002 * (index + 1)
    card = plane(f"Card{index}", width, height, (at[0], at[1], lift + order), turn)
    card.data.materials.append(card_material(f"UI{index}", image, float(spec.get("brightness", 1.0))))
    glow = float(spec.get("glow", 0.0))
    if glow > 0:
        pad = 0.45
        mask = soft_mask(f"Glow{index}", width / height, corner, 0.16, pad)
        spill = plane(f"Glow{index}", width * (1 + 2 * pad), height + 2 * pad * width, (at[0], at[1], 0.0004), turn)
        spill.data.materials.append(masked_material(f"GlowMat{index}", mask, accent, glow, 1.0))
    # A soft shadow under the card, wider and softer the higher it floats.
    shadow = float(spec.get("shadow", 0.8 if lift > 0 else 0.5))
    if shadow > 0:
        pad = 0.25
        mask = soft_mask(f"Shadow{index}", width / height, corner, 0.02 + 0.15 * min(lift, 0.4), pad)
        below = max(lift - 0.04, 0.0) + order * 0.5
        drop = plane(f"Shadow{index}", width * (1 + 2 * pad), height + 2 * pad * width,
                     (at[0] + lift * 0.1, at[1] - lift * 0.3, below), turn)
        drop.data.materials.append(masked_material(f"ShadowMat{index}", mask, (0, 0, 0, 1), 0.0, shadow))


def glow_material(name: str, color: tuple, strength: float) -> bpy.types.Material:
    material, tree = new_material(name)
    out = node(tree, "ShaderNodeOutputMaterial", (300, 0))
    light = node(tree, "ShaderNodeEmission", (0, 0))
    light.inputs["Color"].default_value = color
    light.inputs["Strength"].default_value = strength
    tree.links.new(light.outputs[0], out.inputs["Surface"])
    return material


def add_link(spec: dict, index: int) -> None:
    """A dotted curve between two points, like a connection on a canvas."""
    start, end = Vector(spec["from"] + [0] * (3 - len(spec["from"]))), Vector(spec["to"] + [0] * (3 - len(spec["to"])))
    bend = float(spec.get("bend", 0.6))
    # A cubic curve leaving and arriving sideways, the way node editors draw them.
    span = (end - start)
    c1 = start + Vector((span.x * bend, 0, 0))
    c2 = end - Vector((span.x * bend, 0, 0))
    count = int(spec.get("dots", 70))
    radius = float(spec.get("size", 0.008))
    material = glow_material(f"Link{index}", hex_color(spec.get("color", "#FFFFFF")), float(spec.get("strength", 1.2)))
    bpy.ops.mesh.primitive_circle_add(vertices=12, radius=radius, fill_type="NGON")
    dot = bpy.context.active_object
    dot.data.materials.append(material)
    dot.name = f"Link{index}-0"
    for i in range(count):
        t = i / max(count - 1, 1)
        point = (1 - t) ** 3 * start + 3 * (1 - t) ** 2 * t * c1 + 3 * (1 - t) * t ** 2 * c2 + t ** 3 * end
        if i == 0:
            dot.location = point
            continue
        copy = dot.copy()
        copy.location = point
        bpy.context.scene.collection.objects.link(copy)


def add_orb(spec: dict, index: int, camera) -> None:
    """A small light off the canvas: out of focus it becomes a soft disc of bokeh.

    Placed either at `at` (x, y, height) or by `screen` (x, y from -1 to 1 across the
    frame) and `depth` (0 at the camera, 1 at the focus distance), so it stays where
    it's meant to be in the picture whatever the camera does.
    """
    if "screen" in spec:
        sx, sy = spec["screen"]
        frame = [camera.matrix_world @ corner for corner in camera.data.view_frame(scene=bpy.context.scene)]
        # view_frame: top right, bottom right, bottom left, top left.
        right, left = (frame[0] + frame[1]) / 2, (frame[2] + frame[3]) / 2
        top, bottom = (frame[0] + frame[3]) / 2, (frame[1] + frame[2]) / 2
        centre = (right + left) / 2
        point = centre + (right - centre) * sx + (top - centre) * sy
        ray = (point - camera.location).normalized()
        focus = camera.data.dof.focus_object.location
        distance = (focus - camera.location).length * float(spec.get("depth", 0.35))
        at = list(camera.location + ray * distance)
    else:
        at = spec["at"] + [0] * (3 - len(spec["at"]))
    bpy.ops.mesh.primitive_uv_sphere_add(radius=float(spec.get("size", 0.03)), location=at, segments=16, ring_count=8)
    orb = bpy.context.active_object
    orb.data.materials.append(glow_material(f"Orb{index}", hex_color(spec.get("color", "#FFFFFF")),
                                            float(spec.get("strength", 6))))


def add_canvas(dots: float) -> None:
    bpy.ops.mesh.primitive_plane_add(size=60, location=(0, 0, 0))
    bpy.context.active_object.data.materials.append(canvas_material(dots))


def add_camera(spec: dict, focus: Vector, look: Vector) -> bpy.types.Object:
    c = spec.get("camera", {})
    tilt = math.radians(float(c.get("tilt", 52)))
    yaw = math.radians(float(c.get("yaw", -24)))
    roll = math.radians(float(c.get("roll", 0)))
    distance = float(c.get("distance", 3.0))
    bpy.ops.object.camera_add()
    camera = bpy.context.active_object
    camera.data.lens = float(c.get("lens", 50))
    camera.data.sensor_width = 36
    offset = Vector((math.sin(tilt) * math.sin(yaw), -math.sin(tilt) * math.cos(yaw), math.cos(tilt))) * distance
    camera.location = look + offset
    aim = (look - camera.location).to_track_quat("-Z", "Y")
    camera.rotation_euler = (aim @ Quaternion((0, 0, 1), roll)).to_euler()
    target = bpy.data.objects.new("Focus", None)
    target.location = focus
    bpy.context.scene.collection.objects.link(target)
    camera.data.dof.use_dof = True
    camera.data.dof.focus_object = target
    camera.data.dof.aperture_fstop = float(spec.get("fstop", 0.9))
    bpy.context.scene.camera = camera
    bpy.context.view_layer.update()
    return camera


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


def setup_render(spec: dict, path: pathlib.Path) -> None:
    scene = bpy.context.scene
    width, height = spec.get("size", [1920, 1080])
    scene.render.resolution_x, scene.render.resolution_y = int(width), int(height)
    scene.render.resolution_percentage = 100
    scene.render.engine = "CYCLES"
    use_gpu()
    scene.cycles.samples = int(spec.get("samples", 64))
    scene.cycles.use_denoising = True
    scene.cycles.max_bounces = 2
    scene.cycles.transparent_max_bounces = 16
    world = bpy.data.worlds.new("World")
    world.use_nodes = True
    world.node_tree.nodes["Background"].inputs[0].default_value = hex_color("#040406")
    scene.world = world
    try:
        scene.view_settings.view_transform = "AgX"
        scene.view_settings.look = "AgX - Medium High Contrast"
    except TypeError:
        pass
    add_bloom(scene, float(spec.get("bloom", 0.7)))
    scene.render.image_settings.file_format = "PNG"
    scene.render.image_settings.color_depth = "16"
    scene.render.filepath = str(path)


def add_bloom(scene, amount: float) -> None:
    if amount <= 0:
        return
    try:
        if hasattr(scene, "compositing_node_group"):
            tree = bpy.data.node_groups.new("Hero", "CompositorNodeTree")
            tree.interface.new_socket("Image", in_out="OUTPUT", socket_type="NodeSocketColor")
            scene.compositing_node_group = tree
            output = tree.nodes.new("NodeGroupOutput")
        else:
            scene.use_nodes = True
            tree = scene.node_tree
            tree.nodes.clear()
            output = tree.nodes.new("CompositorNodeComposite")
        layers = tree.nodes.new("CompositorNodeRLayers")
        glare = tree.nodes.new("CompositorNodeGlare")
        if hasattr(glare, "glare_type"):
            glare.glare_type = "BLOOM"
        for name, value in (("Type", "Bloom"), ("Strength", amount), ("Size", 0.7), ("Threshold", 0.5)):
            if name in glare.inputs:
                try:
                    glare.inputs[name].default_value = value
                except (TypeError, ValueError):
                    pass
        tree.links.new(layers.outputs["Image"], glare.inputs[0])
        tree.links.new(glare.outputs[0], output.inputs[0])
    except Exception as error:  # noqa: BLE001 - a hero without bloom beats no hero
        print(f"render_hero: no bloom ({error})")


def finish(source: pathlib.Path, output: pathlib.Path, spec: dict) -> None:
    """A lens and film finish on the frame: colour fringing towards the edges, a vignette, grain."""
    image = bpy.data.images.load(str(source))
    w, h = image.size
    pixels = np.empty(w * h * 4, dtype=np.float32)
    image.pixels.foreach_get(pixels)
    rgb = pixels.reshape(h, w, 4)[..., :3].copy()
    if image.is_float:
        # A 16-bit PNG loads as linear light; the finish works on the picture as it's seen.
        rgb = np.where(rgb <= 0.0031308, rgb * 12.92, 1.055 * np.power(np.clip(rgb, 0, None), 1 / 2.4) - 0.055)
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    cx, cy = (w - 1) / 2, (h - 1) / 2
    radius = np.sqrt(((xs - cx) / cx) ** 2 + ((ys - cy) / cy) ** 2)
    fringe = float(spec.get("fringe", 0.0035))
    if fringe > 0:
        for channel, sign in ((0, 1.0), (2, -1.0)):
            scale = 1 + sign * fringe * radius
            sx = np.clip((cx + (xs - cx) * scale).round().astype(int), 0, w - 1)
            sy = np.clip((cy + (ys - cy) * scale).round().astype(int), 0, h - 1)
            rgb[..., channel] = rgb[sy, sx, channel]
    vignette = float(spec.get("vignette", 0.35))
    if vignette > 0:
        rgb *= (1 - vignette * np.clip(radius / 1.42, 0, 1) ** 2.2)[..., None]
    grain = float(spec.get("grain", 0.016))
    if grain > 0:
        noise = np.random.default_rng(7).normal(0, grain, (h, w)).astype(np.float32)
        luma = np.clip(rgb.mean(axis=2), 0, 1)
        # Strongest in the mid-tones, as on film; the blacks stay black.
        rgb += (noise * (0.25 + 3.0 * np.sqrt(luma) * (1 - luma)))[..., None]
    out = np.ones((h, w, 4), dtype=np.float32)
    out[..., :3] = np.clip(rgb, 0, 1)
    final = bpy.data.images.new("Final", w, h, alpha=False)
    final.pixels.foreach_set(out.ravel())
    final.file_format = "JPEG"
    try:
        final.save(filepath=str(output), quality=90)
    except TypeError:
        final.filepath_raw = str(output)
        final.save()


def main() -> None:
    spec, folder = argv_spec()
    output = (folder / spec["output"]).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    accent = hex_color(spec.get("accent", "#6E5BFF"))
    add_canvas(float(spec.get("dots", 30)))
    for index, layer in enumerate(spec["layers"]):
        add_card(layer, folder, index, accent)
    for index, link in enumerate(spec.get("links", [])):
        add_link(link, index)
    f = spec.get("focus", [0, 0])
    focus = Vector((f[0], f[1], f[2] if len(f) > 2 else 0.0))
    a = spec.get("look", list(focus))
    camera = add_camera(spec, focus, Vector((a[0], a[1], a[2] if len(a) > 2 else 0.0)))
    for index, orb in enumerate(spec.get("orbs", [])):
        add_orb(orb, index, camera)
    raw = output.with_name(output.stem + ".raw.png")
    setup_render(spec, raw)
    bpy.ops.render.render(write_still=True)
    finish(raw, output, spec)
    raw.unlink(missing_ok=True)
    print(f"render_hero: wrote {output}")


main()
