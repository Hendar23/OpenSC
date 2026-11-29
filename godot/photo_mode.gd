extends Node3D
## Free camera and visual replay: gameplay stays paused until exit.
const Bindings = preload("res://input_bindings.gd")
var game: Node
var active := false
var view: Camera3D
var source: Camera3D
var saved: Array[Dictionary] = []
var mouse_mode := Input.MOUSE_MODE_HIDDEN
var device := -1
var yaw := 0.0
var pitch := 0.0
var replay: Node3D
var particle_state := {}
var camera_shape := SphereShape3D.new()

func setup(context: Node) -> void:
	game = context; name = "PhotoMode"; process_mode = Node.PROCESS_MODE_ALWAYS
	view = Camera3D.new(); view.name = "PhotoCamera"; add_child(view)
	replay = preload("res://photo_replay.gd").new(); add_child(replay); replay.setup(game)
	replay.set_enabled(game.front_end.gameplay_menu.replay_enabled)
	game.front_end.gameplay_menu.replay_changed.connect(replay.set_enabled)

func can_enter() -> bool:
	return (game != null and game.has_started_game and game.pilot_mode and not game.world_loading
		and not get_tree().paused and not Bindings.capture_active and is_instance_valid(game.pilot)
		and (game.pilot.dead or game.pilot.active or game.pilot.docking_in_progress)
		and not game.map_open and not game.developer_ui_visible and game.docking != null
		and game.docking.stage != game.Docking.Stage.DOCKED and game._desired_mouse_mode() == Input.MOUSE_MODE_HIDDEN)

func enter(controller: int = -1) -> bool:
	if active or not can_enter(): return false
	source = get_viewport().get_camera_3d()
	if source == null: return false
	view.global_transform = source.global_transform
	view.fov = source.fov; view.near = source.near; view.far = source.far
	view.keep_aspect = source.keep_aspect; view.environment = source.environment; view.attributes = source.attributes
	# Include the player's hull/ROV, but never camera-local canopy geometry.
	var cockpit: Node3D = game.perspex_cockpit
	var scene_mask: int = cockpit.scene_mask() if is_instance_valid(cockpit) and source == game.camera else source.cull_mask
	if is_instance_valid(cockpit): cockpit.stop()
	view.cull_mask = (scene_mask | game.SUB_RENDER_LAYER | preload("res://remote_vehicle.gd").RENDER_LAYER) & ~preload("res://perspex_cockpit.gd").RENDER_LAYER
	var angles := view.global_basis.get_euler(); yaw = angles.y; pitch = clampf(angles.x,-PI*0.495,PI*0.495)
	device = controller; mouse_mode = Input.mouse_mode; saved.clear()
	game.game_runtime._update_night_vision()
	active = true
	_suspend(game)
	var graphics: Node = game.front_end.player_graphics
	graphics.scene_filter_layer.visible = graphics.night_vision
	view.make_current(); get_tree().paused = true
	particle_state = {"camera":game.particles.camera,"pose":game.particles.global_transform,"drift":game.particles.drift_distance,"visible":game.particles.visible}
	game.particles.camera = view
	game.particles._process(0)
	replay.begin()
	_update_camera_lighting()
	_update_particles()
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	return true

func _suspend(node: Node) -> void:
	if node == self: return
	# Ordinary gameplay already pauses with the tree. Menus, radio and other
	# ALWAYS controllers must also stop instead of ageing hidden UI/messages.
	var runs_paused := node.process_mode in [Node.PROCESS_MODE_ALWAYS,Node.PROCESS_MODE_WHEN_PAUSED]
	if node is CanvasLayer or runs_paused:
		var entry := {"node":weakref(node),"mode":node.process_mode}
		if node is CanvasLayer: entry["visible"] = node.visible; node.hide()
		saved.append(entry)
		if runs_paused: node.process_mode = Node.PROCESS_MODE_PAUSABLE
	for child in node.get_children(): _suspend(child)

func leave() -> void:
	if not active: return
	replay.end()
	game.particles.camera = particle_state.camera
	game.particles.drift_distance = particle_state.drift
	game.particles._process(0)
	game.particles.global_transform = particle_state.pose
	game.particles.visible = particle_state.visible
	particle_state.clear()
	active = false; view.clear_current()
	if is_instance_valid(source): source.make_current()
	for entry in saved:
		var node: Node = entry.node.get_ref()
		if node == null: continue
		node.process_mode = entry.mode
		if node is CanvasLayer: node.visible = entry.visible
	saved.clear(); get_tree().paused = false; Input.mouse_mode = mouse_mode
	if is_instance_valid(game.pilot) and game.pilot.is_inside_tree():
		if is_instance_valid(game.perspex_cockpit): game.perspex_cockpit.refresh()
		game._update_daylight()
		game.game_runtime._update_night_vision()

func _input(event: InputEvent) -> void:
	if not active:
		if Bindings.pressed(event,"photo_mode") and enter(event.device if event is InputEventJoypadButton else -1): get_viewport().set_input_as_handled()
		return
	if Bindings.pressed(event,"photo_mode") or Bindings.pressed(event,"main_menu") or Bindings.pressed(event,"menu_cancel"):
		leave()
	elif Bindings.pressed(event,"screenshot") or (event is InputEventJoypadButton and Bindings.pressed(event,"menu_accept")):
		game.capture_overlay.save_screenshot(false)
	elif event is InputEventMouseMotion:
		look(Vector2(event.relative.x,event.relative.y)*0.0025)
	elif event is InputEventJoypadButton and event.pressed:
		if event.button_index == JOY_BUTTON_DPAD_UP: replay.toggle_play()
		elif event.button_index == JOY_BUTTON_DPAD_DOWN: replay.speed = 0.25 if replay.speed == 1.0 else 1.0
		elif event.button_index in [JOY_BUTTON_DPAD_LEFT,JOY_BUTTON_DPAD_RIGHT]: replay.seek(replay.cursor+(-0.5 if event.button_index == JOY_BUTTON_DPAD_LEFT else 0.5)); replay.playing = false
	elif event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_SPACE: replay.toggle_play()
		elif event.keycode == KEY_DOWN: replay.speed = 0.25 if replay.speed == 1.0 else 1.0
	if event is InputEventJoypadButton or event is InputEventJoypadMotion: device = event.device
	get_viewport().set_input_as_handled()

func look(amount: Vector2) -> void:
	yaw -= amount.x; pitch = clampf(pitch-amount.y,-PI*0.495,PI*0.495)
	view.global_basis = Basis.from_euler(Vector3(pitch,yaw,0))

func _keyboard(action: String) -> float:
	for binding in Bindings.bindings.get(action,[]):
		if binding == null or binding.kind != "key": continue
		if (Input.is_physical_key_pressed(binding.code) if binding.physical else Input.is_key_pressed(binding.code)): return 1.0
	return 0.0

func _axis(axis: int) -> float:
	if device not in Input.get_connected_joypads(): return 0.0
	var value := Input.get_joy_axis(device,axis)
	return signf(value)*maxf(0,absf(value)-0.15)/0.85

func _process(delta: float) -> void:
	if not active: return
	if device < 0 and not Input.get_connected_joypads().is_empty(): device = Input.get_connected_joypads()[0]
	var scrub := float(Input.is_physical_key_pressed(KEY_RIGHT))-float(Input.is_physical_key_pressed(KEY_LEFT))
	if device >= 0:
		scrub += float(Input.is_joy_button_pressed(device,JOY_BUTTON_DPAD_RIGHT))-float(Input.is_joy_button_pressed(device,JOY_BUTTON_DPAD_LEFT))
	look(Vector2(_axis(JOY_AXIS_RIGHT_X),_axis(JOY_AXIS_RIGHT_Y))*1.8*delta)
	var direction := Vector3(_keyboard("turn_right")-_keyboard("turn_left")+_axis(JOY_AXIS_LEFT_X),0,_keyboard("thrust_reverse")-_keyboard("thrust_forward")+_axis(JOY_AXIS_LEFT_Y))
	var rise := _keyboard("thrust_up")-_keyboard("thrust_down")+maxf(0,_axis(JOY_AXIS_TRIGGER_RIGHT))-maxf(0,_axis(JOY_AXIS_TRIGGER_LEFT))
	var fast := Input.is_physical_key_pressed(KEY_SHIFT) or (device >= 0 and Input.is_joy_button_pressed(device,JOY_BUTTON_RIGHT_SHOULDER))
	var slow := Input.is_physical_key_pressed(KEY_CTRL) or (device >= 0 and Input.is_joy_button_pressed(device,JOY_BUTTON_LEFT_SHOULDER))
	move(direction,rise,delta,0.25 if slow else 4.0 if fast else 1.0)
	replay.advance(delta,clampf(scrub,-1,1))
	_update_camera_lighting()
	_update_particles()

func _update_camera_lighting() -> void:
	game.game_lighting.update_background(view,true)
	if game.front_end.player_graphics.night_vision:
		game.game_lighting.update_night_vision(view, true)

func _update_particles() -> void:
	# Evaluate drift from replay time without storing the ambient cloud. Pausing,
	# scrubbing and slow motion therefore affect motes like other replay visuals.
	var elapsed: float = replay.cursor-replay.timeline if replay.playback != null else 0.0
	game.particles.drift_distance = float(particle_state.drift)+elapsed*float(game.particles.settings.drift)
	game.particles._process(0)

func move(direction: Vector3, rise: float, delta: float, speed_scale: float = 1.0) -> void:
	var motion := view.global_basis*direction+Vector3.UP*rise
	motion = motion.limit_length(1.0)*3.0*speed_scale*delta
	# A sphere enclosing the near plane prevents corners of the image from
	# clipping through rock even when the camera is looking along a wall.
	var half_height := view.near*tan(deg_to_rad(view.fov)*0.5)
	var aspect := float(get_viewport().get_visible_rect().size.x)/maxf(1,get_viewport().get_visible_rect().size.y)
	camera_shape.radius = maxf(0.08,sqrt(view.near*view.near+half_height*half_height*(1+aspect*aspect)))
	var point := view.global_position
	# Stay below wave troughs as well as the nominal water plane.
	var ceiling: float = game.pilot.surface_height-absf(float(game.water_visuals.settings.wave_height))-camera_shape.radius
	point.y = minf(point.y,ceiling)
	motion.y = minf(point.y+motion.y,ceiling)-point.y
	var query := PhysicsShapeQueryParameters3D.new()
	query.shape = camera_shape; query.collision_mask = 1; query.margin = 0.01
	var space := view.get_world_3d().direct_space_state
	for slide in range(3):
		if motion.length_squared() < 0.00000001: break
		query.transform = Transform3D(Basis.IDENTITY,point); query.motion = motion
		var fractions := space.cast_motion(query)
		if fractions[0] >= 1:
			point += motion; break
		var contact := point+motion*fractions[1]
		point += motion*maxf(0,float(fractions[0])-0.001/motion.length())
		query.transform.origin = contact; query.motion = Vector3.ZERO
		var hit := space.get_rest_info(query)
		if hit.is_empty(): break
		motion = (motion*(1-fractions[0])).slide(hit.normal)
		motion.y = minf(point.y+motion.y,ceiling)-point.y
	view.global_position = point

func _exit_tree() -> void:
	if active:
		leave(); Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
