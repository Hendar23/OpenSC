extends RefCounted
## Applies world fog, daylight, and the water surface material.

var game: Node3D
var cave_background: MeshInstance3D
var moonlight: DirectionalLight3D

func _init(context: Node3D) -> void:
	game = context

const World = preload("res://world_loader.gd")
const Mods = preload("res://mod_registry.gd")
const SCENIC_FOG_DISTANCE_SCALE := 0.8

func _update_water_environment() -> void:
	game.camera.far = game.fog_visibility if game.fog_button.button_pressed else 4000.0
	if game.menu_backdrop != null: game.menu_backdrop.view.far = game.camera.far
	if game.cockpit_hud != null and game.cockpit_hud.bottom_camera != null: game.cockpit_hud.bottom_camera.far = game.camera.far
	if game.wildlife != null: game.wildlife.visibility_range = game.fog_visibility if game.fog_button.button_pressed else game.camera.far
	var fixed_fog: bool = (game.menu_backdrop != null and game.menu_backdrop.active) or game.game_dock.view.active
	game.water_environment.fog_enabled = fixed_fog or game.fog_button.button_pressed
	game.water_environment.fog_mode = Environment.FOG_MODE_DEPTH
	game.water_environment.fog_density = 1.0
	var distance_scale := 1.0
	if fixed_fog:
		distance_scale = SCENIC_FOG_DISTANCE_SCALE
	elif game.water_environment.fog_enabled and game.front_end != null and game.front_end.player_graphics != null:
		distance_scale = float(game.front_end.player_graphics.settings.fog_distance) / 100.0
	if game.fog_start_slider != null:
		game.fog_start_slider.max_value = game.fog_visibility - 0.5
		game.water_environment.fog_depth_begin = game.fog_start_slider.value * distance_scale
		game.water_environment.fog_depth_curve = game.fog_curve_slider.value
		game.fog_start_label.set_message("Fade start distance: %.1f units",[game.fog_start_slider.value])
		game.fog_curve_label.set_message("Fog build-up curve: %.1f",[game.fog_curve_slider.value])
	game.water_environment.fog_depth_end = game.fog_visibility * distance_scale
	game.water_environment.fog_sun_scatter = 0.0
	game._update_daylight()

func _update_daylight() -> void:
	var lighting_cycle: RefCounted = game.menu_backdrop.daylight if game.menu_backdrop != null and game.menu_backdrop.active else game.day_night
	lighting_cycle.apply(game.water_environment, game.sun, game.surface_material)
	_update_moonlight(-game.sun.basis.z)
	if game.front_end != null and game.front_end.player_graphics != null: game.front_end.player_graphics.apply_sun(game.sun)
	game.get_tree().call_group("building_searchlights", "set_daylight", lighting_cycle.daylight())
	# Materials already own distance fog. Engine sky fog would recolour the
	# sheltered background blue even after its cave exposure was applied.
	game.water_environment.fog_sky_affect = 0.0
	if game.fog_curve_slider != null:
		game.natural_light.lighting(game.water_environment,game.water_environment.fog_depth_end,game.water_environment.fog_depth_begin,game.fog_curve_slider.value)
	var menu_active: bool = game.menu_backdrop != null and game.menu_backdrop.active
	var lighting_camera: Camera3D = game.menu_backdrop.view if menu_active else game.camera
	var sub_lighting := has_sub_ambient(menu_active)
	var point: Vector3 = game.pilot.get_global_transform_interpolated().origin if sub_lighting else Vector3.ZERO
	game.natural_light.set_ambient_source(point,sub_lighting)
	update_background(lighting_camera,sub_lighting)
	game.water_visuals.lighting(float(game.world_root.get_meta("surface_height")) if is_instance_valid(game.world_root) and game.world_root.has_meta("surface_height") else 0.0,lighting_cycle.sun_direction())
	if game.fog_curve_slider != null: game.water_visuals.fog(game.water_environment.fog_depth_end if game.water_environment.fog_enabled else 1000000.0,game.water_environment.fog_depth_begin,game.fog_curve_slider.value)
	if game.clock_label != null:
		var minutes := int(game.day_night.hour * 60.0) % 1440
		game.clock_label.set_message("World time: %02d:%02d",[minutes / 60, minutes % 60])
		game.daylight_controls.time_of_day.set_value_no_signal(game.day_night.hour)

func _update_moonlight(direction: Vector3) -> void:
	var energy := Mods.moonlight_energy * smoothstep(0.0, 1.0, direction.y)
	if is_zero_approx(energy):
		if moonlight != null: moonlight.hide()
		return
	if moonlight == null:
		moonlight = DirectionalLight3D.new()
		moonlight.name = "Moonlight"
		moonlight.set_meta("lunar", true)
		moonlight.light_color = Color(0.80, 0.88, 1.0)
		moonlight.shadow_enabled = true
		moonlight.directional_shadow_max_distance = game.sun.directional_shadow_max_distance
		moonlight.directional_shadow_blend_splits = game.sun.directional_shadow_blend_splits
		moonlight.shadow_bias = game.sun.shadow_bias
		moonlight.shadow_normal_bias = game.sun.shadow_normal_bias
		game.add_child(moonlight)
	moonlight.basis = Basis.looking_at(-direction, Vector3.FORWARD)
	moonlight.light_energy = energy
	moonlight.show()

func has_sub_ambient(menu_active: bool) -> bool:
	return not menu_active and game.has_started_game and is_instance_valid(game.pilot)

func update_night_vision(lighting_camera: Camera3D, enabled: bool) -> void:
	var daylight := 0.0
	if enabled:
		daylight = smoothstep(0.55, 1.0, game.day_night.daylight())
		if daylight > 0.0:
			daylight *= game.natural_light.visibility(lighting_camera.get_global_transform_interpolated().origin)
	var cockpit: Node3D = game.perspex_cockpit
	var exterior_only: bool = (enabled and lighting_camera == game.camera
		and game.game_camera.uses_perspex() and cockpit.source_view != null)
	if is_instance_valid(cockpit): cockpit.set_night_vision(exterior_only, daylight)
	game.front_end.player_graphics.set_night_vision(enabled, daylight, exterior_only)

func update_background(lighting_camera: Camera3D, sub_lighting: bool) -> void:
	if is_instance_valid(lighting_camera) and game.natural_light.image != null:
		var eye := lighting_camera.get_global_transform_interpolated().origin
		var exposure: float = game.natural_light.visibility(eye,true)
		if is_instance_valid(cave_background):
			var cave = game.natural_light.CaveDaylight
			var menu_active: bool = game.menu_backdrop != null and game.menu_backdrop.active
			# A menu cut can jump between differently sheltered viewpoints. Render
			# empty water with the same camera/exposure shader as fully fogged
			# surfaces, rather than exposing a separately sampled clear colour.
			cave_background.material_override.set_shader_parameter("fill_open_water",menu_active)
			cave_background.visible = menu_active or cave.REGION.has_point(eye) or eye.distance_squared_to(cave.MOUTH) < cave.VIEW_RADIUS * cave.VIEW_RADIUS or game.natural_light.OtherCaveDaylight.near_view(eye)
		# Empty space behind cave geometry must match sheltered water, while
		# the actual surface keeps its daylight material through cave exits.
		var cave_ambient := 0.0 if sub_lighting else minf(float(game.natural_light.settings.cave_ambient),game.water_environment.ambient_light_energy)
		game.water_environment.background_color = game.natural_light.background_colour(game.water_environment.fog_light_color * exposure + Color(0.75,0.8,0.88) * cave_ambient * (1.0 - exposure))

func _add_water_surface() -> void:
	var bounds: AABB = game.world_root.get_meta("bounds")
	var surface := MeshInstance3D.new()
	surface.name = "WaterSurface"
	var plane := PlaneMesh.new()
	# Cover the full unfogged camera range from every point in the map. A
	# small map-sized sheet exposed its edge before distance fog had settled.
	plane.size = Vector2(bounds.size.x + 8000.0, bounds.size.z + 8000.0)
	plane.subdivide_width = clampi(ceili(plane.size.x / 2.0),32,256)
	plane.subdivide_depth = clampi(ceili(plane.size.y / 2.0),32,256)
	surface.mesh = plane
	# Sunlight passes through the water; the visual surface must not shadow
	# the entire underwater world like an opaque roof.
	surface.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	surface.position = Vector3(bounds.get_center().x, float(game.world_root.get_meta("surface_height")), bounds.get_center().z)
	var material := ShaderMaterial.new()
	material.shader = preload("res://water_surface.gdshader")
	game.surface_material = material
	game.water_visuals.surface = material
	game.water_visuals.configure({})
	surface.extra_cull_margin = 0.2
	game._update_daylight()
	surface.material_override = material
	game.world_root.add_child(surface)

func add_cave_background() -> void:
	if not game.natural_light.touka_daylight_enabled: return
	cave_background = MeshInstance3D.new()
	cave_background.name = "CaveWaterBackground"
	cave_background.top_level = true
	cave_background.hide()
	var quad := QuadMesh.new()
	quad.size = Vector2(2,2)
	cave_background.mesh = quad
	cave_background.custom_aabb = game.natural_light.bounds.grow(30)
	cave_background.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	cave_background.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	var material := ShaderMaterial.new()
	material.shader = preload("res://cave_water_background.gdshader")
	cave_background.material_override = material
	game.world_root.get_node("WaterSurface").add_child(cave_background)
