"""Render a release-notes hero: UI images as slabs in 3D, a tilted camera, real
depth of field and a soft glow, on a dark dotted floor.

Run headless (one render at a time on this Mac):

    blender -b --factory-startup -P scripts/hero/render_hero.py -- shot.json

The shot file (paths relative to it):

    {
      "output": "../../releases/0.18.0/walkie.jpg",
      "size": [1920, 1080],
      "layers": [
        {"image": "conversation.png", "width": 2.0},
        {"image": "status.png", "width": 0.9, "at": [0.95, -0.45], "lift": 0.18}
      ],
      "focus": [0.3, -0.1],
      "look": [0.0, 0.0],
      "camera": {"tilt": 58, "yaw": -24, "distance": 3.4, "lens": 55},
      "fstop": 1.6,
      "accent": "#6E5BFF",
      "animate": {"seconds": 4, "yaw": 6, "dolly": 0.25}
    }

Layers lie flat, centred on `at` (x, y on the floor, in the units of `width`), raised
by `lift`. The camera looks at `look` (default: `focus`) from `tilt` degrees off
vertical, turned by `yaw`, and focuses on `focus`. A small `fstop` blurs more. With `animate`, it renders an MP4 next to the
image: a slow drift around the focus point.
"""
import json
import math
import pathlib
import sys

import bpy
import numpy as np
from mathutils import Vector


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


def reset() -> None:
    bpy.ops.wm.read_factory_settings(use_empty=True)


# MARK: Materials

def node(tree, kind: str, location=(0, 0), **inputs):
    created = tree.nodes.new(kind)
    created.location = location
    for name, value in inputs.items():
        created.inputs[name].default_value = value
    return created


def floor_material(accent: tuple) -> bpy.types.Material:
    """Near-black with a fine grid of faint dots, a little brighter in the accent near the middle."""
    material = bpy.data.materials.new("Floor")
    material.use_nodes = True
    tree = material.node_tree
    tree.nodes.clear()
    out = node(tree, "ShaderNodeOutputMaterial", (900, 0))
    coords = node(tree, "ShaderNodeTexCoord", (-900, 0))
    scale = node(tree, "ShaderNodeVectorMath", (-700, 0))
    scale.operation = "SCALE"
    scale.inputs["Scale"].default_value = 26.0
    tree.links.new(coords.outputs["Object"], scale.inputs[0])
    cell = node(tree, "ShaderNodeVectorMath", (-500, 0))
    cell.operation = "FRACTION"
    tree.links.new(scale.outputs[0], cell.inputs[0])
    centre = node(tree, "ShaderNodeVectorMath", (-320, 0))
    centre.operation = "SUBTRACT"
    centre.inputs[1].default_value = (0.5, 0.5, 0.0)
    tree.links.new(cell.outputs[0], centre.inputs[0])
    length = node(tree, "ShaderNodeVectorMath", (-140, 0))
    length.operation = "LENGTH"
    tree.links.new(centre.outputs[0], length.inputs[0])
    dot = node(tree, "ShaderNodeMath", (40, 0))
    dot.operation = "LESS_THAN"
    dot.inputs[1].default_value = 0.045
    tree.links.new(length.outputs["Value"], dot.inputs[0])
    # Dots fade with distance from the middle.
    radial = node(tree, "ShaderNodeVectorMath", (-500, -260))
    radial.operation = "LENGTH"
    tree.links.new(coords.outputs["Object"], radial.inputs[0])
    fade = node(tree, "ShaderNodeMapRange", (-300, -260))
    fade.inputs["From Min"].default_value = 0.3
    fade.inputs["From Max"].default_value = 3.2
    fade.inputs["To Min"].default_value = 1.0
    fade.inputs["To Max"].default_value = 0.0
    tree.links.new(radial.outputs["Value"], fade.inputs["Value"])
    strength = node(tree, "ShaderNodeMath", (240, -100))
    strength.operation = "MULTIPLY"
    tree.links.new(dot.outputs[0], strength.inputs[0])
    tree.links.new(fade.outputs["Result"], strength.inputs[1])
    glow = node(tree, "ShaderNodeMath", (420, -100))
    glow.operation = "MULTIPLY"
    glow.inputs[1].default_value = 0.09
    tree.links.new(strength.outputs[0], glow.inputs[0])
    base = node(tree, "ShaderNodeBsdfPrincipled", (420, 200))
    base.inputs["Base Color"].default_value = (0.006, 0.006, 0.008, 1)
    base.inputs["Roughness"].default_value = 0.55
    base.inputs["Emission Color"].default_value = (0.75, 0.75, 0.82, 1)
    tree.links.new(glow.outputs[0], base.inputs["Emission Strength"])
    tree.links.new(base.outputs[0], out.inputs["Surface"])
    return material


def rounded(image: bpy.types.Image, radius: float) -> None:
    """Rounds the corners into alpha, `radius` a fraction of the shorter side."""
    w, h = image.size
    pixels = np.empty(w * h * 4, dtype=np.float32)
    image.pixels.foreach_get(pixels)
    pixels = pixels.reshape(h, w, 4)
    r = radius * min(w, h)
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    dx = np.maximum(np.maximum(r - xs, xs - (w - 1 - r)), 0)
    dy = np.maximum(np.maximum(r - ys, ys - (h - 1 - r)), 0)
    inside = np.clip(r - np.sqrt(dx * dx + dy * dy) + 0.5, 0, 1)
    pixels[..., 3] *= inside
    image.pixels.foreach_set(pixels.ravel())
    image.update()


def ui_material(name: str, image: bpy.types.Image, brightness: float) -> bpy.types.Material:
    """The screen itself: lit from within, with a sheen of glass."""
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    material.blend_method = "BLEND" if hasattr(material, "blend_method") else None
    tree = material.node_tree
    tree.nodes.clear()
    out = node(tree, "ShaderNodeOutputMaterial", (700, 0))
    texture = node(tree, "ShaderNodeTexImage", (-500, 0))
    texture.image = image
    texture.interpolation = "Cubic"
    shader = node(tree, "ShaderNodeBsdfPrincipled", (0, 0))
    shader.inputs["Base Color"].default_value = (0, 0, 0, 1)
    shader.inputs["Roughness"].default_value = 0.18
    shader.inputs["Emission Strength"].default_value = brightness
    tree.links.new(texture.outputs["Color"], shader.inputs["Emission Color"])
    tree.links.new(texture.outputs["Alpha"], shader.inputs["Alpha"])
    tree.links.new(shader.outputs[0], out.inputs["Surface"])
    return material


def edge_material() -> bpy.types.Material:
    material = bpy.data.materials.new("Edge")
    material.use_nodes = True
    shader = material.node_tree.nodes["Principled BSDF"]
    shader.inputs["Base Color"].default_value = (0.08, 0.08, 0.09, 1)
    shader.inputs["Roughness"].default_value = 0.28
    shader.inputs["Metallic"].default_value = 0.8
    return material


# MARK: Scene

def add_layer(spec: dict, folder: pathlib.Path, index: int, edge: bpy.types.Material) -> bpy.types.Object:
    image = bpy.data.images.load(str((folder / spec["image"]).resolve()))
    image.alpha_mode = "STRAIGHT"
    w, h = image.size
    width = float(spec.get("width", 2.0))
    height = width * h / w
    rounded(image, float(spec.get("corner", 0.035)))
    bpy.ops.mesh.primitive_plane_add(size=1)
    plane = bpy.context.active_object
    plane.name = f"Layer{index}"
    plane.scale = (width, height, 1)
    at = spec.get("at", [0, 0])
    plane.location = (at[0], at[1], float(spec.get("lift", 0.0)) + 0.012)
    plane.rotation_euler.z = math.radians(float(spec.get("turn", 0)))
    bpy.ops.object.transform_apply(scale=True)
    plane.data.materials.append(ui_material(f"UI{index}", image, float(spec.get("brightness", 1.15))))
    # A thin slab under the screen gives it an edge that catches the light.
    bpy.ops.mesh.primitive_plane_add(size=1)
    slab = bpy.context.active_object
    slab.name = f"Slab{index}"
    slab.scale = (width * 1.0, height * 1.0, 1)
    slab.location = (plane.location.x, plane.location.y, plane.location.z - 0.004)
    slab.rotation_euler.z = plane.rotation_euler.z
    bpy.ops.object.transform_apply(scale=True)
    bevel = slab.modifiers.new("Round", "BEVEL")
    bevel.affect = "VERTICES"
    bevel.width = float(spec.get("corner", 0.035)) * min(width, height)
    bevel.segments = 8
    solid = slab.modifiers.new("Thickness", "SOLIDIFY")
    solid.thickness = float(spec.get("thickness", 0.035))
    slab.data.materials.append(edge)
    return plane


def underglow_material(accent: tuple, strength: float) -> bpy.types.Material:
    """Light spilling from under a screen onto the floor, in the accent colour."""
    material = bpy.data.materials.new("Underglow")
    material.use_nodes = True
    if hasattr(material, "surface_render_method"):
        material.surface_render_method = "BLENDED"
    tree = material.node_tree
    tree.nodes.clear()
    out = node(tree, "ShaderNodeOutputMaterial", (800, 0))
    coords = node(tree, "ShaderNodeTexCoord", (-800, 0))
    centred = node(tree, "ShaderNodeVectorMath", (-600, 0))
    centred.operation = "MULTIPLY_ADD"
    centred.inputs[1].default_value = (2, 2, 0)
    centred.inputs[2].default_value = (-1, -1, 0)
    tree.links.new(coords.outputs["Generated"], centred.inputs[0])
    radius = node(tree, "ShaderNodeVectorMath", (-400, 0))
    radius.operation = "LENGTH"
    tree.links.new(centred.outputs[0], radius.inputs[0])
    falloff = node(tree, "ShaderNodeMapRange", (-200, 0))
    falloff.inputs["From Min"].default_value = 0.0
    falloff.inputs["From Max"].default_value = 1.0
    falloff.inputs["To Min"].default_value = 1.0
    falloff.inputs["To Max"].default_value = 0.0
    tree.links.new(radius.outputs["Value"], falloff.inputs["Value"])
    soft = node(tree, "ShaderNodeMath", (0, 0))
    soft.operation = "POWER"
    soft.inputs[1].default_value = 2.2
    tree.links.new(falloff.outputs["Result"], soft.inputs[0])
    emission = node(tree, "ShaderNodeEmission", (200, -120))
    emission.inputs["Color"].default_value = accent
    emission.inputs["Strength"].default_value = strength
    clear = node(tree, "ShaderNodeBsdfTransparent", (200, 120))
    mix = node(tree, "ShaderNodeMixShader", (500, 0))
    tree.links.new(soft.outputs[0], mix.inputs["Fac"])
    tree.links.new(clear.outputs[0], mix.inputs[1])
    tree.links.new(emission.outputs[0], mix.inputs[2])
    tree.links.new(mix.outputs[0], out.inputs["Surface"])
    return material


def add_underglow(layer: bpy.types.Object, accent: tuple, strength: float) -> None:
    if strength <= 0:
        return
    w, h = layer.dimensions.x, layer.dimensions.y
    bpy.ops.mesh.primitive_plane_add(size=1, location=(layer.location.x, layer.location.y, -0.025))
    glow = bpy.context.active_object
    glow.scale = (w * 1.7, h * 1.9, 1)
    glow.rotation_euler.z = layer.rotation_euler.z
    glow.data.materials.append(underglow_material(accent, strength))


def add_floor(accent: tuple) -> None:
    bpy.ops.mesh.primitive_plane_add(size=40, location=(0, 0, -0.03))
    bpy.context.active_object.data.materials.append(floor_material(accent))


def add_lights(accent: tuple) -> None:
    bpy.ops.object.light_add(type="AREA", location=(-2.5, 2.0, 3.0))
    key = bpy.context.active_object
    key.data.energy = 120
    key.data.size = 3
    key.data.color = (1.0, 0.97, 0.94)
    key.rotation_euler = (math.radians(35), math.radians(-30), 0)
    bpy.ops.object.light_add(type="AREA", location=(3.0, -2.5, 0.6))
    rim = bpy.context.active_object
    rim.data.energy = 60
    rim.data.size = 2
    rim.data.color = accent[:3]
    rim.rotation_euler = (math.radians(80), 0, math.radians(50))


def add_camera(spec: dict, focus: Vector, look: Vector) -> bpy.types.Object:
    camera_spec = spec.get("camera", {})
    tilt = math.radians(float(camera_spec.get("tilt", 58)))
    yaw = math.radians(float(camera_spec.get("yaw", -24)))
    distance = float(camera_spec.get("distance", 3.4))
    bpy.ops.object.camera_add()
    camera = bpy.context.active_object
    camera.data.lens = float(camera_spec.get("lens", 55))
    camera.data.sensor_width = 36
    place_camera(camera, look, tilt, yaw, distance)
    target = bpy.data.objects.new("Focus", None)
    target.location = focus
    bpy.context.scene.collection.objects.link(target)
    camera.data.dof.use_dof = True
    camera.data.dof.focus_object = target
    camera.data.dof.aperture_fstop = float(spec.get("fstop", 1.6))
    camera.data.dof.aperture_blades = 7
    bpy.context.scene.camera = camera
    return camera


def place_camera(camera, focus: Vector, tilt: float, yaw: float, distance: float) -> None:
    offset = Vector((math.sin(tilt) * math.sin(yaw), -math.sin(tilt) * math.cos(yaw), math.cos(tilt))) * distance
    camera.location = focus + offset
    camera.rotation_euler = (focus - camera.location).to_track_quat("-Z", "Y").to_euler()


def setup_render(spec: dict, output: pathlib.Path) -> None:
    scene = bpy.context.scene
    for engine in ("BLENDER_EEVEE", "BLENDER_EEVEE_NEXT"):
        try:
            scene.render.engine = engine
            break
        except TypeError:
            continue
    width, height = spec.get("size", [1920, 1080])
    scene.render.resolution_x, scene.render.resolution_y = int(width), int(height)
    scene.render.resolution_percentage = 100
    scene.render.film_transparent = False
    world = bpy.data.worlds.new("World")
    world.use_nodes = True
    world.node_tree.nodes["Background"].inputs[0].default_value = hex_color(spec.get("background", "#050507"))
    scene.world = world
    eevee = scene.eevee
    for attribute, value in (("taa_render_samples", int(spec.get("samples", 128))), ("use_shadows", True),
                             ("use_raytracing", True)):
        if hasattr(eevee, attribute):
            setattr(eevee, attribute, value)
    try:
        scene.view_settings.view_transform = "AgX"
        scene.view_settings.look = "AgX - Medium High Contrast"
    except TypeError:
        pass
    add_glow(scene, float(spec.get("glow", 0.6)))
    scene.render.image_settings.file_format = "JPEG"
    scene.render.image_settings.quality = 90
    scene.render.filepath = str(output)


def add_glow(scene, amount: float) -> None:
    """Bloom and a vignette in the compositor; skipped quietly where the API differs."""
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
        for name, value in (("glare_type", "BLOOM"), ("quality", "HIGH"), ("size", 8), ("mix", 0.0 - 1 + amount)):
            if hasattr(glare, name):
                try:
                    setattr(glare, name, value)
                except (TypeError, ValueError):
                    pass
        # Blender 5 moved these to inputs.
        for name, value in (("Type", "Bloom"), ("Strength", amount), ("Size", 0.6), ("Threshold", 0.7)):
            if name in glare.inputs:
                try:
                    glare.inputs[name].default_value = value
                except (TypeError, ValueError):
                    pass
        tree.links.new(layers.outputs["Image"], glare.inputs[0])
        tree.links.new(glare.outputs[0], output.inputs[0])
    except Exception as error:  # noqa: BLE001 - a hero without bloom beats no hero
        print(f"render_hero: no glow ({error})")


def animate(spec: dict, camera, look: Vector, output: pathlib.Path) -> None:
    motion = spec["animate"]
    scene = bpy.context.scene
    fps = 30
    frames = int(float(motion.get("seconds", 4)) * fps)
    scene.render.fps = fps
    scene.frame_start, scene.frame_end = 1, frames
    camera_spec = spec.get("camera", {})
    tilt = math.radians(float(camera_spec.get("tilt", 58)))
    yaw = math.radians(float(camera_spec.get("yaw", -24)))
    distance = float(camera_spec.get("distance", 3.4))
    drift = math.radians(float(motion.get("yaw", 6)))
    dolly = float(motion.get("dolly", 0.25))
    for frame in range(1, frames + 1):
        t = (frame - 1) / max(frames - 1, 1)
        ease = 0.5 - 0.5 * math.cos(math.pi * t)
        place_camera(camera, look, tilt, yaw - drift / 2 + drift * ease, distance + dolly / 2 - dolly * ease)
        camera.keyframe_insert("location", frame=frame)
        camera.keyframe_insert("rotation_euler", frame=frame)
    settings = scene.render.image_settings
    if hasattr(settings, "media_type"):
        settings.media_type = "VIDEO"
    settings.file_format = "FFMPEG"
    scene.render.ffmpeg.format = "MPEG4"
    scene.render.ffmpeg.codec = "H264"
    scene.render.ffmpeg.constant_rate_factor = "HIGH"
    scene.render.filepath = str(output.with_suffix(".mp4"))
    bpy.ops.render.render(animation=True)


def main() -> None:
    spec, folder = argv_spec()
    output = (folder / spec["output"]).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    reset()
    accent = hex_color(spec.get("accent", "#6E5BFF"))
    edge = edge_material()
    for index, layer in enumerate(spec["layers"]):
        plane = add_layer(layer, folder, index, edge)
        add_underglow(plane, accent, float(layer.get("underglow", 0.5 if index == 0 else 0.0)))
    add_floor(accent)
    add_lights(accent)
    f = spec.get("focus", [0, 0])
    focus = Vector((f[0], f[1], f[2] if len(f) > 2 else 0.0))
    # Where the camera points; the focus can sit elsewhere in the frame.
    a = spec.get("look", list(focus))
    look = Vector((a[0], a[1], a[2] if len(a) > 2 else 0.0))
    camera = add_camera(spec, focus, look)
    setup_render(spec, output)
    bpy.ops.render.render(write_still=True)
    print(f"render_hero: wrote {output}")
    if "animate" in spec:
        animate(spec, camera, look, output)
        print(f"render_hero: wrote {output.with_suffix('.mp4')}")


main()
