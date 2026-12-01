"""Render a release-notes hero: UI on frosted-glass slabs in a dark studio, a tilted
camera, real depth of field and a soft glow.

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
vertical, turned by `yaw`, and focuses on `focus`. A small `fstop` blurs more.

Each layer is a slab of frosted glass with the UI on top. The UI's near-black
background becomes see-through (`"glass": false` keeps it opaque), so the glass and
the light under it show. A studio HDRI (`"hdri"`, one of Blender's studio lights)
lights and reflects in everything while the camera sees a dark backdrop.
`"engine": "eevee"` renders in seconds instead of Cycles' minute or so.
With `animate`, it renders an MP4 next to the image: a slow drift around the focus.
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


def node(tree, kind: str, location=(0, 0), **inputs):
    created = tree.nodes.new(kind)
    created.location = location
    for name, value in inputs.items():
        created.inputs[name].default_value = value
    return created


def new_material(name: str, blended: bool = False) -> tuple[bpy.types.Material, bpy.types.NodeTree]:
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    if blended and hasattr(material, "surface_render_method"):
        material.surface_render_method = "BLENDED"
    tree = material.node_tree
    tree.nodes.clear()
    return material, tree


# MARK: Images

def prepare(image: bpy.types.Image, corner: float, glass: bool) -> None:
    """Rounds the corners into alpha and, for glass, lets the near-black panel through."""
    w, h = image.size
    pixels = np.empty(w * h * 4, dtype=np.float32)
    image.pixels.foreach_get(pixels)
    pixels = pixels.reshape(h, w, 4)
    r = corner * min(w, h)
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    dx = np.maximum(np.maximum(r - xs, xs - (w - 1 - r)), 0)
    dy = np.maximum(np.maximum(r - ys, ys - (h - 1 - r)), 0)
    pixels[..., 3] *= np.clip(r - np.sqrt(dx * dx + dy * dy) + 0.5, 0, 1)
    if glass:
        # Linear values: the panel's black is ~0, its grey controls ~0.01 and up.
        brightness = pixels[..., :3].max(axis=2)
        pixels[..., 3] *= np.clip((brightness - 0.0015) / 0.006, 0, 1)
    image.pixels.foreach_set(pixels.ravel())
    image.update()


# MARK: Materials

def floor_material(accent: tuple) -> bpy.types.Material:
    """Dark, faintly glossy, with a fine grid of dots that fades out from the middle."""
    material, tree = new_material("Floor")
    out = node(tree, "ShaderNodeOutputMaterial", (900, 0))
    coords = node(tree, "ShaderNodeTexCoord", (-900, 0))
    scale = node(tree, "ShaderNodeVectorMath", (-700, 0))
    scale.operation = "SCALE"
    scale.inputs["Scale"].default_value = 26.0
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
    dot = node(tree, "ShaderNodeMath", (20, 0))
    dot.operation = "LESS_THAN"
    dot.inputs[1].default_value = 0.045
    tree.links.new(length.outputs["Value"], dot.inputs[0])
    radial = node(tree, "ShaderNodeVectorMath", (-520, -260))
    radial.operation = "LENGTH"
    tree.links.new(coords.outputs["Object"], radial.inputs[0])
    fade = node(tree, "ShaderNodeMapRange", (-320, -260))
    fade.inputs["From Min"].default_value = 0.3
    fade.inputs["From Max"].default_value = 3.2
    fade.inputs["To Min"].default_value = 1.0
    fade.inputs["To Max"].default_value = 0.0
    tree.links.new(radial.outputs["Value"], fade.inputs["Value"])
    strength = node(tree, "ShaderNodeMath", (220, -100))
    strength.operation = "MULTIPLY"
    tree.links.new(dot.outputs[0], strength.inputs[0])
    tree.links.new(fade.outputs["Result"], strength.inputs[1])
    glow = node(tree, "ShaderNodeMath", (400, -100))
    glow.operation = "MULTIPLY"
    glow.inputs[1].default_value = 0.07
    tree.links.new(strength.outputs[0], glow.inputs[0])
    # Matte with a trace of gloss: at this grazing angle a real coating would mirror the
    # studio and turn the floor grey, so the gloss is a fixed few percent, without Fresnel.
    matte = node(tree, "ShaderNodeBsdfDiffuse", (420, 300))
    matte.inputs["Color"].default_value = (0.0025, 0.0025, 0.003, 1)
    sheen = node(tree, "ShaderNodeBsdfGlossy", (420, 150))
    sheen.inputs["Roughness"].default_value = 0.35
    surface = node(tree, "ShaderNodeMixShader", (620, 220))
    surface.inputs["Fac"].default_value = 0.025
    tree.links.new(matte.outputs[0], surface.inputs[1])
    tree.links.new(sheen.outputs[0], surface.inputs[2])
    dots = node(tree, "ShaderNodeEmission", (620, 0))
    dots.inputs["Color"].default_value = (0.75, 0.75, 0.82, 1)
    tree.links.new(glow.outputs[0], dots.inputs["Strength"])
    floor = node(tree, "ShaderNodeAddShader", (780, 120))
    tree.links.new(surface.outputs[0], floor.inputs[0])
    tree.links.new(dots.outputs[0], floor.inputs[1])
    tree.links.new(floor.outputs[0], out.inputs["Surface"])
    return material


def glass_material(tint: tuple) -> bpy.types.Material:
    """The slab: frosted, faintly tinted glass with a polished edge."""
    material, tree = new_material("Glass", blended=True)
    out = node(tree, "ShaderNodeOutputMaterial", (500, 0))
    glass = node(tree, "ShaderNodeBsdfPrincipled", (0, 0))
    # Smoked glass: dark enough that the slab reads as an object, not a lamp.
    glass.inputs["Base Color"].default_value = (0.35 + 0.15 * tint[0], 0.35 + 0.15 * tint[1], 0.35 + 0.15 * tint[2], 1)
    glass.inputs["Transmission Weight"].default_value = 1.0
    glass.inputs["Roughness"].default_value = 0.28
    glass.inputs["IOR"].default_value = 1.45
    tree.links.new(glass.outputs[0], out.inputs["Surface"])
    if hasattr(material, "use_raytrace_refraction"):
        material.use_raytrace_refraction = True
    return material


def ui_material(name: str, image: bpy.types.Image, brightness: float) -> bpy.types.Material:
    """The screen: lit from within where there's UI, clear where its background was."""
    material, tree = new_material(name, blended=True)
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


def sheen_material() -> bpy.types.Material:
    """A clear coat over the screen: reflections at grazing angles, nothing head-on."""
    material, tree = new_material("Sheen", blended=True)
    out = node(tree, "ShaderNodeOutputMaterial", (600, 0))
    weight = node(tree, "ShaderNodeLayerWeight", (-300, 100))
    weight.inputs["Blend"].default_value = 0.35
    gloss = node(tree, "ShaderNodeBsdfGlossy", (0, -100))
    gloss.inputs["Roughness"].default_value = 0.06
    clear = node(tree, "ShaderNodeBsdfTransparent", (0, 100))
    mix = node(tree, "ShaderNodeMixShader", (300, 0))
    tree.links.new(weight.outputs["Fresnel"], mix.inputs["Fac"])
    tree.links.new(clear.outputs[0], mix.inputs[1])
    tree.links.new(gloss.outputs[0], mix.inputs[2])
    tree.links.new(mix.outputs[0], out.inputs["Surface"])
    return material


def underglow_material(accent: tuple, strength: float) -> bpy.types.Material:
    """Light spilling from under a screen onto the floor, in the accent colour."""
    material, tree = new_material("Underglow", blended=True)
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


def add_layer(spec: dict, folder: pathlib.Path, index: int, glass: bpy.types.Material,
              sheen: bpy.types.Material) -> bpy.types.Object:
    image = bpy.data.images.load(str((folder / spec["image"]).resolve()))
    image.alpha_mode = "STRAIGHT"
    w, h = image.size
    width = float(spec.get("width", 2.0))
    height = width * h / w
    corner = float(spec.get("corner", 0.035))
    see_through = bool(spec.get("glass", True))
    prepare(image, corner, see_through)
    at = spec.get("at", [0, 0])
    lift = float(spec.get("lift", 0.0))
    thickness = float(spec.get("thickness", 0.04))
    turn = math.radians(float(spec.get("turn", 0)))
    top = lift + thickness
    # The slab, with bevelled edges that catch the rim light.
    slab = plane(f"Slab{index}", width, height, (at[0], at[1], lift), turn)
    rounding = slab.modifiers.new("Corners", "BEVEL")
    rounding.affect = "VERTICES"
    rounding.width = corner * min(width, height)
    rounding.segments = 10
    solid = slab.modifiers.new("Thickness", "SOLIDIFY")
    solid.thickness = thickness
    solid.offset = 1.0
    edge = slab.modifiers.new("Edges", "BEVEL")
    edge.width = min(0.012, thickness * 0.3)
    edge.segments = 4
    edge.limit_method = "ANGLE"
    slab.data.materials.append(glass)
    slabs_collection().objects.link(slab)
    try:
        bpy.ops.object.shade_smooth_by_angle(angle=math.radians(40))
    except (AttributeError, RuntimeError):
        pass
    screen = plane(f"Screen{index}", width, height, (at[0], at[1], top + 0.0015), turn)
    screen.data.materials.append(ui_material(f"UI{index}", image, float(spec.get("brightness", 1.1))))
    coat = plane(f"Coat{index}", width, height, (at[0], at[1], top + 0.003), turn)
    coat_corners = coat.modifiers.new("Corners", "BEVEL")
    coat_corners.affect = "VERTICES"
    coat_corners.width = corner * min(width, height)
    coat_corners.segments = 10
    coat.data.materials.append(sheen)
    slabs_collection().objects.link(coat)
    return screen


def slabs_collection() -> bpy.types.Collection:
    """What the rim light may light: the glass, never the floor (it would mirror the light there)."""
    found = bpy.data.collections.get("Slabs")
    if found is None:
        found = bpy.data.collections.new("Slabs")
        bpy.context.scene.collection.children.link(found)
    return found


def add_underglow(layer: bpy.types.Object, accent: tuple, strength: float) -> None:
    if strength <= 0:
        return
    glow = plane("Underglow", layer.dimensions.x * 1.7, layer.dimensions.y * 1.9,
                 (layer.location.x, layer.location.y, -0.0005), layer.rotation_euler.z)
    glow.data.materials.append(underglow_material(accent, strength))


def add_floor(accent: tuple) -> None:
    bpy.ops.mesh.primitive_plane_add(size=40, location=(0, 0, -0.001))
    bpy.context.active_object.data.materials.append(floor_material(accent))


def add_world(spec: dict) -> None:
    """A studio HDRI for light and reflections; the camera sees a dark backdrop instead."""
    world = bpy.data.worlds.new("World")
    world.use_nodes = True
    tree = world.node_tree
    tree.nodes.clear()
    out = node(tree, "ShaderNodeOutputWorld", (600, 0))
    hdri_name = spec.get("hdri", "studio")
    path = next(iter(pathlib.Path(bpy.utils.resource_path("LOCAL")).glob(f"datafiles/studiolights/world/{hdri_name}.exr")), None)
    light = node(tree, "ShaderNodeBackground", (100, -120))
    light.inputs["Strength"].default_value = float(spec.get("hdri_strength", 0.25))
    if path:
        texture = node(tree, "ShaderNodeTexEnvironment", (-200, -120))
        texture.image = bpy.data.images.load(str(path))
        mapping = node(tree, "ShaderNodeMapping", (-400, -120))
        mapping.inputs["Rotation"].default_value = (0, 0, math.radians(float(spec.get("hdri_turn", 120))))
        coords = node(tree, "ShaderNodeTexCoord", (-600, -120))
        tree.links.new(coords.outputs["Generated"], mapping.inputs["Vector"])
        tree.links.new(mapping.outputs[0], texture.inputs["Vector"])
        tree.links.new(texture.outputs["Color"], light.inputs["Color"])
    backdrop = node(tree, "ShaderNodeBackground", (100, 120))
    backdrop.inputs["Color"].default_value = hex_color(spec.get("background", "#040406"))
    is_camera = node(tree, "ShaderNodeLightPath", (100, 320))
    mix = node(tree, "ShaderNodeMixShader", (380, 0))
    tree.links.new(is_camera.outputs["Is Camera Ray"], mix.inputs["Fac"])
    tree.links.new(light.outputs[0], mix.inputs[1])
    tree.links.new(backdrop.outputs[0], mix.inputs[2])
    tree.links.new(mix.outputs[0], out.inputs["Surface"])
    bpy.context.scene.world = world


def add_lights(spec: dict, accent: tuple) -> None:
    # A big soft key from above and behind the camera's left.
    bpy.ops.object.light_add(type="AREA", location=(-2.0, -1.5, 3.2))
    key = bpy.context.active_object
    key.data.energy = float(spec.get("key", 70))
    key.data.size = 3
    key.data.color = (1.0, 0.97, 0.93)
    # A softbox, not a flood: light where the slabs are, darkness on the floor around them.
    if hasattr(key.data, "spread"):
        key.data.spread = math.radians(55)
    key.rotation_euler = (focus_rotation(key.location, Vector((0, 0, 0))))
    # A grazing rim from the far side, in the accent, for the glass edges.
    bpy.ops.object.light_add(type="AREA", location=(2.6, 3.2, 0.9))
    rim = bpy.context.active_object
    rim.data.energy = float(spec.get("rim", 80))
    if hasattr(rim.data, "spread"):
        rim.data.spread = math.radians(45)
    rim.data.size = 2.5
    rim.data.color = (0.55 + 0.45 * accent[0], 0.55 + 0.45 * accent[1], 0.55 + 0.45 * accent[2])
    rim.rotation_euler = focus_rotation(rim.location, Vector((0, 0, 0)))
    if hasattr(rim, "light_linking"):
        rim.light_linking.receiver_collection = slabs_collection()


def focus_rotation(location: Vector, target: Vector):
    return (target - location).to_track_quat("-Z", "Y").to_euler()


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


def place_camera(camera, look: Vector, tilt: float, yaw: float, distance: float) -> None:
    offset = Vector((math.sin(tilt) * math.sin(yaw), -math.sin(tilt) * math.cos(yaw), math.cos(tilt))) * distance
    camera.location = look + offset
    camera.rotation_euler = focus_rotation(camera.location, look)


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


def setup_render(spec: dict, output: pathlib.Path) -> None:
    scene = bpy.context.scene
    width, height = spec.get("size", [1920, 1080])
    scene.render.resolution_x, scene.render.resolution_y = int(width), int(height)
    scene.render.resolution_percentage = 100
    if spec.get("engine", "cycles") == "eevee":
        for engine in ("BLENDER_EEVEE", "BLENDER_EEVEE_NEXT"):
            try:
                scene.render.engine = engine
                break
            except TypeError:
                continue
        for attribute, value in (("taa_render_samples", int(spec.get("samples", 128))), ("use_raytracing", True)):
            if hasattr(scene.eevee, attribute):
                setattr(scene.eevee, attribute, value)
    else:
        scene.render.engine = "CYCLES"
        use_gpu()
        cycles = scene.cycles
        cycles.samples = int(spec.get("samples", 96))
        cycles.use_denoising = True
        cycles.max_bounces = 10
        cycles.transmission_bounces = 10
        cycles.transparent_max_bounces = 16
        cycles.caustics_reflective = False
        cycles.caustics_refractive = False
        cycles.blur_glossy = 1.0
    try:
        scene.view_settings.view_transform = "AgX"
        scene.view_settings.look = "AgX - Medium High Contrast"
    except TypeError:
        pass
    add_glow(scene, float(spec.get("glow", 0.5)))
    scene.render.image_settings.file_format = "JPEG"
    scene.render.image_settings.quality = 90
    scene.render.filepath = str(output)


def add_glow(scene, amount: float) -> None:
    """Bloom in the compositor; skipped quietly where the API differs."""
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
        for name, value in (("Type", "Bloom"), ("Strength", amount), ("Size", 0.6), ("Threshold", 0.8)):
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
    bpy.ops.wm.read_factory_settings(use_empty=True)
    accent = hex_color(spec.get("accent", "#6E5BFF"))
    glass = glass_material(accent)
    sheen = sheen_material()
    for index, layer in enumerate(spec["layers"]):
        screen = add_layer(layer, folder, index, glass, sheen)
        add_underglow(screen, accent, float(layer.get("underglow", 0.5 if index == 0 else 0.0)))
    add_floor(accent)
    add_world(spec)
    add_lights(spec, accent)
    f = spec.get("focus", [0, 0])
    focus = Vector((f[0], f[1], f[2] if len(f) > 2 else 0.0))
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
