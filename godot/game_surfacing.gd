extends RefCounted
## Owns the surface scenery and presentation for the current play session.

const Motion = preload("res://surface_motion.gd")
const Coast = preload("res://surface_coast.gd")
const Runoff = preload("res://canopy_runoff.gd")
const Wake = preload("res://surface_wake.gd")
const HAZE_DISTANCE := 148.0
const DAY_HORIZON := Color(0.78, 0.87, 0.91)
const NIGHT_HORIZON := Color(0.018, 0.033, 0.068)

var game: Node3D
var world: Node3D
var coast: StaticBody3D
var ocean: MeshInstance3D
var sea: ShaderMaterial
var sky: ShaderMaterial
var environment: Environment
var surface_lens: CameraAttributesPractical
var chase_lens: CameraAttributesPractical
var ambience: AudioStreamPlayer
var sound_exposure := 0.0
var runoff: Runoff
var wake := Wake.new()
var whiteout: ColorRect
var first_person_above := false
var glass_above := false
var view_above := false
var air_exposure := 0.0
var drain_time := 30.0
var flash_remaining := 0.0

func _init(context: Node3D) -> void:
	game = context

func prepare_world() -> void:
	world = game.world_root
	set_disabled(game.front_end.gameplay_menu.disable_surfacing)

func clear_world() -> void:
	_reset_presentation()
	world = null
	coast = null
	ocean = null
	sea = null
	ambience = null
	runoff = null
	whiteout = null

func set_disabled(disabled: bool) -> void:
	if not is_instance_valid(world) or world != game.world_root: return
	var enabled := not disabled
	game.pilot.set_surfacing_enabled(enabled)
	var ceiling := world.get_node_or_null("WaterSurfaceCollision") as PhysicsBody3D
	if ceiling != null:
		if enabled: game.pilot.add_collision_exception_with(ceiling)
		else: game.pilot.remove_collision_exception_with(ceiling)
	if enabled and not is_instance_valid(coast): _build()
	if is_instance_valid(coast):
		coast.visible = enabled
		coast.collision_layer = Motion.COAST_LAYER if enabled else 0
		coast.collision_mask = 2 if enabled else 0
	if disabled: _reset_presentation()

func _build() -> void:
	coast = Coast.build(world)
	if environment == null: _build_environment()
	var bounds: AABB = world.get_meta("bounds")
	var plane := PlaneMesh.new()
	plane.size = Vector2(bounds.size.x, bounds.size.z) + Vector2.ONE * 180.0
	plane.subdivide_width = ceili(plane.size.x / 1.15)
	plane.subdivide_depth = ceili(plane.size.y / 1.15)
	ocean = MeshInstance3D.new()
	ocean.name = "OpenSea"
	ocean.mesh = plane
	ocean.position = Vector3(bounds.get_center().x, game.pilot.surface_height, bounds.get_center().z)
	ocean.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	ocean.extra_cull_margin = 0.3
	sea = ShaderMaterial.new()
	sea.shader = preload("res://surface_ocean.gdshader")
	sea.set_shader_parameter("swell_settings", Motion.WAVE)
	sea.set_shader_parameter("haze_distance", HAZE_DISTANCE)
	sea.set_shader_parameter("surfacing_view_enabled", true)
	sea.set_shader_parameter("ripple_normals", preload("res://water_ripples.tres"))
	ocean.material_override = sea
	ocean.hide()
	world.add_child(ocean)
	if DisplayServer.get_name() == "headless": return
	var layer := CanvasLayer.new()
	layer.layer = 4
	layer.name = "WaterlineFlash"
	world.add_child(layer)
	whiteout = ColorRect.new()
	whiteout.mouse_filter = Control.MOUSE_FILTER_IGNORE
	whiteout.hide()
	layer.add_child(whiteout)
	whiteout.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var stream := load("res://game_assets/audio/surface-ambience.mp3") as AudioStreamMP3
	if stream != null:
		stream = stream.duplicate()
		stream.loop = true
		ambience = AudioStreamPlayer.new()
		ambience.name = "SurfaceAmbience"
		ambience.stream = stream
		ambience.volume_db = -80.0
		world.add_child(ambience)

func _build_environment() -> void:
	environment = Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.74, 0.89, 1.0)
	environment.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	environment.fog_enabled = true
	environment.fog_sky_affect = 0.0
	environment.fog_mode = Environment.FOG_MODE_DEPTH
	environment.fog_depth_begin = 5.5
	environment.fog_depth_end = HAZE_DISTANCE
	environment.fog_depth_curve = 0.67
	environment.fog_sun_scatter = 0.42
	environment.glow_enabled = true
	environment.glow_bloom = 0.052
	environment.glow_intensity = 0.55
	sky = ShaderMaterial.new()
	sky.shader = preload("res://surface_sky.gdshader")
	environment.sky = Sky.new()
	environment.sky.sky_material = sky
	surface_lens = CameraAttributesPractical.new()
	surface_lens.dof_blur_far_enabled = true
	surface_lens.dof_blur_far_distance = 4.0
	surface_lens.dof_blur_far_transition = 8.0
	surface_lens.dof_blur_amount = 0.135
	chase_lens = surface_lens.duplicate()
	chase_lens.dof_blur_far_distance = 3.5

func _reset_presentation() -> void:
	first_person_above = false
	glass_above = false
	view_above = false
	air_exposure = 0.0
	drain_time = 30.0
	flash_remaining = 0.0
	sound_exposure = 0.0
	wake.reset(sea)
	if is_instance_valid(whiteout): whiteout.hide()
	if is_instance_valid(ambience): ambience.stop()
	if is_instance_valid(game.camera): _set_view(game.camera, false, false, false)

func update_live(delta: float) -> void:
	if not is_instance_valid(ocean) or not game.pilot.surfacing_enabled: return
	if not game.camera.current or game.pilot.dead or game.pilot.docking_in_progress \
			or game.docking.stage == game.Docking.Stage.DOCKED:
		_reset_presentation()
		return
	var pilot: RigidBody3D = game.pilot
	var camera: Camera3D = game.camera
	var pose := pilot.get_global_transform_interpolated()
	var sample_time: float = pilot.surface_motion.visual_time()
	var afloat: bool = pilot.surface_motion.afloat
	var eye: Vector3 = pose * game.game_camera.eye_offset()
	var clearance: float = eye.y - Motion.height(eye, pilot.surface_height, sample_time)
	var was_above := first_person_above
	# At the resting trim the eye can settle just under a crest. Allow the
	# same small visual clearance used by the cockpit water mesh.
	var threshold := -0.035 if afloat else (-0.015 if was_above else 0.015)
	first_person_above = (afloat and was_above) or clearance > threshold
	glass_above = first_person_above
	if glass_above and not was_above:
		if runoff == null: runoff = Runoff.new()
		runoff.reset()
		drain_time = 0.0
	if glass_above and runoff != null:
		drain_time += delta
		runoff.advance(delta, pose.basis)
	air_exposure = move_toward(air_exposure, float(glass_above), 7.0 * delta)
	var chase_clearance := camera.global_position.y - Motion.height(camera.global_position, pilot.surface_height, sample_time)
	view_above = first_person_above if game.first_person else chase_clearance > (-0.015 if view_above else 0.015)
	flash_remaining = 0.33 if game.first_person and was_above != first_person_above else maxf(0.0, flash_remaining - delta)
	if is_instance_valid(whiteout):
		whiteout.visible = game.first_person and flash_remaining > 0.0
		whiteout.color.a = smoothstep(0.0, 0.255, flash_remaining)
	var origin := pose.origin
	var heading := -pose.basis.z
	var hull_clearance := absf(origin.y - Motion.height(origin, pilot.surface_height, sample_time))
	var contact := 1.0 - smoothstep(0.17, 0.44, hull_clearance)
	wake.update(
		Vector2(origin.x, origin.z),
		Vector2(heading.x, heading.z),
		Vector2(pilot.linear_velocity.x, pilot.linear_velocity.z),
		contact,
		sample_time,
		delta,
		sea
	)
	if view_above: _update_water(pose, sample_time)
	_set_view(camera, view_above, game.first_person, game.first_person and afloat and view_above)
	_update_audio(delta, afloat and view_above)

func update_photo(camera: Camera3D, sample_time: float, hull: Transform3D) -> void:
	if not is_instance_valid(ocean) or not game.pilot.surfacing_enabled: return
	if is_instance_valid(whiteout): whiteout.hide()
	var above: bool = camera.global_position.y > Motion.height(camera.global_position, game.pilot.surface_height, sample_time)
	if above:
		_update_water(hull, sample_time)
		wake.apply_at_time(sample_time, sea)
	_set_view(camera, above, false, false)

func _set_view(camera: Camera3D, above: bool, first_person: bool, cap_waves: bool) -> void:
	if above or (environment != null and camera.environment == environment):
		var legacy_far: float = game.fog_visibility if game.fog_button.button_pressed else 4000.0
		camera.far = maxf(legacy_far, HAZE_DISTANCE * 1.5) if above else legacy_far
	if above: camera.set_meta("open_air_view", true)
	elif camera.has_meta("open_air_view"): camera.remove_meta("open_air_view")
	var target := environment if above else null
	if camera.environment != target: camera.environment = target
	var lens: CameraAttributesPractical
	if above:
		if not first_person: lens = chase_lens
		elif not game.game_camera.uses_perspex(): lens = surface_lens
	if camera.attributes != lens: camera.attributes = lens
	if not is_instance_valid(ocean): return
	ocean.visible = above
	game.surface_material.set_shader_parameter("surfacing_view_enabled", above)
	var eye := camera.global_position
	var view := Vector4(eye.x, eye.y, eye.z, (2.0 if cap_waves else 1.0) if above else 0.0)
	game.surface_material.set_shader_parameter("surface_camera", view)
	sea.set_shader_parameter("surface_camera", view)

func _update_water(pose: Transform3D, sample_time: float) -> void:
	var direction: Vector3 = game.day_night.sun_direction()
	var day: float = game.day_night.daylight()
	var horizon := NIGHT_HORIZON.lerp(DAY_HORIZON, day)
	var tint := Vector3(horizon.r, horizon.g, horizon.b)
	environment.fog_light_color = horizon.linear_to_srgb()
	environment.ambient_light_energy = lerpf(game.water_environment.ambient_light_energy, 0.72, day)
	environment.fog_sun_scatter = 0.42 * day
	sky.set_shader_parameter("sun_direction", direction)
	sky.set_shader_parameter("horizon", tint)
	sky.set_shader_parameter("daylight", day)
	sea.set_shader_parameter("sea_time", sample_time)
	sea.set_shader_parameter("sun_direction", direction)
	sea.set_shader_parameter("daylight", day)
	sea.set_shader_parameter("horizon", tint)
	sea.set_shader_parameter("surface_shine", game.water_visuals.settings.surface_shine)
	var origin := pose.origin
	var heading := -pose.basis.z
	sea.set_shader_parameter("hull_contact", Vector4(origin.x, origin.z, heading.x, heading.z))
	var clearance := absf(origin.y - Motion.height(origin, game.pilot.surface_height, sample_time))
	sea.set_shader_parameter("contact_strength", 1.0 - smoothstep(0.17, 0.44, clearance))

func _update_audio(delta: float, exposed: bool) -> void:
	if not is_instance_valid(ambience): return
	sound_exposure = lerpf(sound_exposure, float(exposed), 1.0 - exp(-5.0 * delta))
	ambience.volume_db = linear_to_db(maxf(0.0001, 0.65 * sound_exposure))
	if exposed and not ambience.playing: ambience.play()
	elif not exposed and sound_exposure < 0.001 and ambience.playing: ambience.stop()
