extends RigidBody3D
signal health_changed(remaining: float, capacity: float)
signal hull_damaged(loss: float, capacity: float, collision: bool)
signal destroyed
var max_health := 100.0
var health := 100.0
var dead := false
var fatal_momentum := Vector3.ZERO
var radiation_exposed := false
var docking_in_progress := false
const Damage = preload("res://original_damage.gd")
const FloatingMine = preload("res://floating_mine.gd")
var hull_rating := 100.0
var radiation_rating := 0.0

static func tools_allowed(body: Node3D) -> bool:
	return not body.dead and not body.get_meta("diplomat_system_failure",false) and ((body.active and body.controls_enabled) or body.get_meta("transit_tools",false))

func restore_health(capacity: float = 100.0, remaining: float = 100.0) -> void:
	radiation_exposed = false
	if damage_smoke != null: damage_smoke.clear()
	max_health = maxf(1.0,capacity)
	health = clampf(remaining,0.0,max_health)
	dead = health <= 0.0
	health_changed.emit(health,max_health)

func take_damage(amount: float, _source: Vector3 = Vector3.ZERO, feedback: bool = true, collision: bool = false) -> void:
	if dead or not active or not controls_enabled or not is_finite(amount) or amount <= 0.0: return
	var loss := minf(health,amount * Damage.sustain(hull_rating) / Damage.BASE_SUSTAIN)
	health -= loss
	if feedback and health > 0.0 and impact_rumble != null: impact_rumble.damage(loss,max_health)
	health_changed.emit(health,max_health)
	if loss > 0.0 and health > 0.0: hull_damaged.emit(loss,max_health,collision)
	if health <= 0.0:
		fatal_momentum = velocity
		dead = true; controls_enabled = false; active = false
		velocity = Vector3.ZERO; angular_velocity = Vector3.ZERO
		collision_layer = 0; collision_mask = 0
		if submarine_audio != null: submarine_audio.silence()
		if bubbles != null: bubbles.clear()
		if visual != null: visual.hide()
		if impact_rumble != null: impact_rumble.destruction()
		destroyed.emit()

func take_weapon_damage(raw_strength: float, source: Vector3 = Vector3.ZERO) -> void:
	# take_damage already applies hull protection relative to the base hull.
	take_damage(raw_strength * Damage.SHIELD_POINTS_PER_RAW * Damage.BASE_SUSTAIN,source)

func receive_projectile_hit(raw_strength: float, point: Vector3, impulse: Vector3) -> void:
	if dead or not active or not controls_enabled: return
	if not is_finite(raw_strength) or raw_strength < 0 or not point.is_finite() or not impulse.is_finite(): return
	receive_towing_impulse(impulse,point - global_position)
	# Apply hull protection once and issue one impact pulse. Fatal hits retain
	# the stronger destruction pulse issued by take_damage.
	take_damage(raw_strength * Damage.SHIELD_POINTS_PER_RAW * Damage.BASE_SUSTAIN,point,false)
	if not dead and impact_rumble != null and not impulse.is_zero_approx(): impact_rumble.impact(impulse.length() / maxf(1,mass))

func receive_radiation(strength: float, delta: float) -> void:
	radiation_exposed = active and controls_enabled and not dead and is_finite(strength) and strength > 0.0
	if radiation_exposed and is_finite(delta) and delta > 0.0: take_damage(strength * delta * Damage.radiation_protection(radiation_rating),Vector3.ZERO,false)

const Movement = preload("res://movement_model.gd")
const Controls = preload("res://pilot_input.gd")
const Bubbles = preload("res://propeller_bubbles.gd")
const SubAudio = preload("res://submarine_audio.gd")
const Rumble = preload("res://impact_rumble.gd")
const HullCollision = preload("res://submarine_collision.gd")
const VISUAL_SCALE := 1.0
const COLLIDER_RADIUS := 0.54
# The legacy radius remains the docking manoeuvre/inertia reference.
# Physical contact follows the smaller rendered hull and side pods.
const COLLIDER_SIZE := Vector3(0.60, 0.44, 0.78)
const COLLIDER_CENTER := Vector3(0.0, 0.02, 0.04)
var movement := Movement.new()
var active := false:
	set(value):
		active = value
		freeze = not value
		physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_ON if value else Node.PHYSICS_INTERPOLATION_MODE_OFF
		if is_inside_tree(): reset_physics_interpolation()
		if not value and impact_rumble != null: impact_rumble.stop()
var controls_enabled := true
var freelook_device := -1
var remote_controlled := false
var visual: Node3D
var damage_smoke: Node3D

func setup_damage_smoke(folder: String) -> void:
	if damage_smoke != null: damage_smoke.free()
	damage_smoke = preload("res://submarine_damage_smoke.gd").new()
	damage_smoke.name = "DamageSmoke"; add_child(damage_smoke)
	damage_smoke.setup(visual,folder)
	health_changed.connect(damage_smoke.set_health)
	damage_smoke.set_health(health,max_health)

var angles := Vector3.ZERO
var propeller_speeds := Vector3.ZERO
var pod_rotation_power := 0.0
var last_pod_tilt := 0.0
var bubbles: Node3D
var submarine_audio: Node
var impact_rumble: Node
var spawn := Vector3.ZERO
var surface_height := INF
var remember_settings := true
var safe_margin := 0.01
var velocity: Vector3:
	get: return linear_velocity
	set(value): linear_velocity = value
var pending_reset := false
var reset_transform := Transform3D.IDENTITY
var previous_contacts := {}
var previous_velocity := Vector3.ZERO
var collision_parts: Array[Dictionary] = []
var wildlife_spawn_radius := COLLIDER_RADIUS

func _ready() -> void:
	physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_ON if active else Node.PHYSICS_INTERPOLATION_MODE_OFF
	custom_integrator = true
	gravity_scale = 0.0
	can_sleep = false
	continuous_cd = true
	max_contacts_reported = 16
	freeze = not active
	collision_layer = 2
	collision_mask = 13
	_build_collision(HullCollision.fallback())
	movement.load_settings(remember_settings)
	mass = float(movement.settings.mass)
	physics_material_override = PhysicsMaterial.new()
	physics_material_override.friction = 0.2
	physics_material_override.bounce = 0.0
	bubbles = Bubbles.new()
	bubbles.name = "PropellerBubbles"
	add_child(bubbles)
	submarine_audio = SubAudio.new()
	submarine_audio.name = "SubmarineAudio"
	add_child(submarine_audio)
	impact_rumble = Rumble.new()
	impact_rumble.pilot = self
	add_child(impact_rumble)

func fit_collision_to_visual() -> void:
	var fitted := HullCollision.fit(visual,self)
	if not fitted.is_empty(): _build_collision(fitted)

func _build_collision(parts: Array[Dictionary]) -> void:
	for part in collision_parts: part.collider.free()
	collision_parts = parts
	cached_collision_height = -1.0
	wildlife_radius_frame = -1
	wildlife_spawn_radius = COLLIDER_RADIUS
	for part in collision_parts:
		# Include the full sweep of collision parts that tilt with the pods.
		var rest_pose: Transform3D = part.get("rest_pose",Transform3D.IDENTITY)
		var pivot := rest_pose.origin
		for point: Vector3 in part.points:
			wildlife_spawn_radius = maxf(wildlife_spawn_radius,pivot.length() + point.distance_to(pivot))
		var shape := ConvexPolygonShape3D.new()
		shape.points = part.points
		shape.margin = 0.005
		var collider := CollisionShape3D.new()
		collider.name = part.name
		collider.shape = shape
		add_child(collider)
		part["collider"] = collider

func _sync_pod_collisions() -> void:
	for part in collision_parts:
		if part.has("source") and is_instance_valid(part.source):
			var next: Transform3D = global_transform.affine_inverse() * part.source.global_transform * part.rest_pose.affine_inverse()
			if not part.collider.transform.is_equal_approx(next):
				part.collider.transform = next
				cached_collision_height = -1.0

var cached_collision_height := -1.0
func collision_height() -> float:
	if cached_collision_height < 0.0:
		cached_collision_height = surface_clearance(Basis.IDENTITY) + surface_clearance(Basis(Vector3.RIGHT,PI))
	return cached_collision_height

var wildlife_radius_frame := -1
var wildlife_radius := 0.0
func wildlife_contact_radius() -> float:
	# Shared by nearby fish; do not refit the hull for every fish every tick.
	if wildlife_radius_frame != Engine.get_physics_frames():
		wildlife_radius = collision_height() * 0.5
		wildlife_radius_frame = Engine.get_physics_frames()
	return wildlife_radius

func _process(delta: float) -> void:
	submarine_audio.update(delta)

func reset_at(point: Vector3, heading: Basis = Basis.IDENTITY) -> void:
	spawn = Vector3(point.x, minf(point.y, surface_height - surface_clearance(Basis.IDENTITY) - safe_margin), point.z)
	position = spawn
	basis = heading.orthonormalized()
	velocity = Vector3.ZERO
	movement.reset_motion()
	angles = Vector3.ZERO
	propeller_speeds = Vector3.ZERO
	pod_rotation_power = 0.0
	last_pod_tilt = 0.0
	if bubbles != null: bubbles.clear()
	if submarine_audio != null: submarine_audio.silence()
	if impact_rumble != null: impact_rumble.stop()
	angular_velocity = Vector3.ZERO
	reset_transform = global_transform
	pending_reset = true
	previous_contacts.clear()
	previous_rumble_contacts.clear()
	previous_velocity = Vector3.ZERO
	force_update_transform()
	get_global_transform_interpolated()
	reset_physics_interpolation()

func _physics_process(delta: float) -> void:
	if not active: return
	mass = maxf(1.0, float(movement.settings.mass) + movement.cargo_mass)
	_update_animation(delta)
	_sync_pod_collisions()

func set_towed_mass(value: float) -> void:
	movement.cargo_mass = maxf(0.0,value)
	mass = maxf(1.0,float(movement.settings.mass) + movement.cargo_mass)

func receive_towing_impulse(impulse: Vector3, attachment_offset: Vector3, pitch_influence: float = 1.0) -> void:
	apply_central_impulse(impulse)
	# Steering uses the prototype's rotational inertia, rather than the tiny
	# imported hull's inertia. Towing must use the same scale for balanced pitch.
	var spin := attachment_offset.cross(impulse) / movement.rotational_inertia()
	var pitch_axis := (-global_basis.z).cross(Vector3.UP).normalized()
	spin += pitch_axis * spin.dot(pitch_axis) * (pitch_influence - 1.0)
	angular_velocity += spin

func reveal_visual() -> void:
	if visual == null: return
	refresh_visual_pose()
	visual.show()

func reset_visual_history() -> void:
	if visual == null: return
	# Re-enter the world to discard descendant display caches from the previous
	# dock. Resetting the hull alone leaves unchanged pod meshes in that history.
	var index := visual.get_index()
	remove_child(visual)
	add_child(visual)
	move_child(visual,index)
	refresh_visual_pose()

func refresh_visual_pose() -> void:
	if visual == null: return
	_update_animation(0.0)
	_sync_visual_rendering()

func _sync_visual_rendering() -> void:
	force_update_transform()
	visual.force_update_transform()
	for part in visual.find_children("*","Node3D",true,false):
		part.force_update_transform()
	reset_physics_interpolation()

func _integrate_forces(state: PhysicsDirectBodyState3D) -> void:
	if not active: return
	if pending_reset:
		state.transform = reset_transform
		pending_reset = false
		previous_contacts.clear()
		previous_rumble_contacts.clear()
		previous_velocity = Vector3.ZERO
	var impact := _contact_impact(state)
	var impact_speed: float = impact.speed
	var controls := Controls.read(freelook_device) if controls_enabled and not remote_controlled and not get_meta("diplomat_system_failure",false) else Vector4.ZERO
	movement.velocity = state.linear_velocity
	movement.angular_velocity = state.angular_velocity
	movement.step(state.step, state.transform.basis, controls.x, controls.y, controls.z, controls.w)
	if get_meta("diplomat_system_failure",false): movement.velocity.y -= 0.5*state.step
	state.linear_velocity = movement.velocity
	state.angular_velocity = movement.angular_velocity
	var pose := state.transform
	var forward := -pose.basis.z
	var elevation := asin(clampf(forward.y, -1.0, 1.0))
	if absf(elevation) > Movement.PITCH_LIMIT:
		var right := forward.cross(Vector3.UP).normalized()
		pose.basis = (Basis(right, clampf(elevation, -Movement.PITCH_LIMIT, Movement.PITCH_LIMIT) - elevation) * pose.basis).orthonormalized()
		var spin := state.angular_velocity.dot(right)
		if spin * elevation > 0.0: state.angular_velocity -= right * spin
	var pitch_axis := (-pose.basis.z).cross(Vector3.UP).normalized()
	elevation = asin(clampf(-pose.basis.z.y, -1.0, 1.0))
	var pitch_rate := state.angular_velocity.dot(pitch_axis)
	var limited_rate := clampf(pitch_rate, (-Movement.PITCH_LIMIT - elevation) / state.step, (Movement.PITCH_LIMIT - elevation) / state.step)
	state.angular_velocity += pitch_axis * (limited_rate - pitch_rate)
	# Guard both the current location and the next integration step at the surface.
	# Rotating the fitted hull changes how much room it needs below the surface.
	var ceiling := surface_height - surface_clearance(pose.basis) - safe_margin
	pose.origin.y = minf(pose.origin.y, ceiling)
	if pose.origin.y + state.linear_velocity.y * state.step >= ceiling:
		state.linear_velocity.y = minf(state.linear_velocity.y, maxf(0.0, (ceiling - pose.origin.y) / state.step))
	state.transform = pose
	movement.velocity = state.linear_velocity
	movement.angular_velocity = state.angular_velocity
	previous_velocity = state.linear_velocity
	if impact.rumble_speed > 0.0:
		impact_rumble.call_deferred("impact",impact.rumble_speed)
	if impact_speed > 0.0:
		submarine_audio.call_deferred("impact", impact_speed)
		apply_impact_damage.call_deferred(impact.damage_speed,impact.inflict)

func impact_damage(speed: float, inflict: float = -1.0) -> float:
	if not is_finite(speed) or not is_finite(inflict) or speed <= (float(movement.settings.impact_damage_threshold) if inflict < 0 else 0.0): return 0.0
	# The original terrain gate is checked before the hit, not a health clamp.
	if inflict < 0 and health <= max_health * 0.04: return 0.0
	var damage := Damage.terrain(speed,mass) if inflict < 0 else Damage.object_contact(speed,inflict)
	return damage * float(movement.settings.impact_damage_scale)

func apply_impact_damage(speed: float, inflict: float = -1.0) -> void:
	take_damage(impact_damage(speed,inflict),Vector3.ZERO,false,true)

func receive_explosion(source: Vector3, damage: float, impulse: float) -> void:
	if not active or not controls_enabled: return
	var direction := global_position - source
	if direction.length_squared() < 0.00001: direction = Vector3.UP
	if impulse > 0.0: apply_central_impulse(direction.normalized() * impulse)
	take_damage(damage,source,false)
	if not dead and impact_rumble != null and (damage > 0.0 or impulse > 0.0): impact_rumble.explosion()

func surface_clearance(orientation: Basis) -> float:
	var highest := -INF
	for part in collision_parts:
		var pose: Transform3D = part.collider.transform
		var combined := orientation * pose.basis
		var axis := Vector3(combined.x.y, combined.y.y, combined.z.y)
		var offset_y := (orientation * pose.origin).y
		for point in part.points: highest = maxf(highest, offset_y + axis.dot(point))
	return highest

var previous_rumble_contacts := {}
func _contact_impact(state: PhysicsDirectBodyState3D) -> Dictionary:
	var contacts := {}
	var rumble_contacts := {}
	var strongest := 0.0
	var result := {"speed":0.0,"damage_speed":0.0,"inflict":-1.0,"rumble_speed":0.0}
	var greatest_damage := 0.0
	for index in range(state.get_contact_count()):
		var body := state.get_contact_collider_object(index) as CollisionObject3D
		# The water ceiling only limits movement; it is never a hull impact.
		if body != null and body.collision_layer & 4 != 0 and body.collision_layer & 1 == 0: continue
		# Solid contacts can be resolved before the mine's overlap query sees them.
		if controls_enabled and body is FloatingMine and body.player == self and body.armed and not body.dead and bool(body.stats.get("trigger_on_contact",true)):
			body.detonate.call_deferred()
		# Feedback includes harmless wildlife contacts and gentle impacts,
		# independently of damage and sound thresholds or sound cooldown.
		var rumble_id := state.get_contact_collider_id(index)
		var rumble_normal := state.get_contact_local_normal(index)
		if not rumble_contacts.has(rumble_id): rumble_contacts[rumble_id] = []
		rumble_contacts[rumble_id].append(rumble_normal)
		var old_rumble_normals: Array = previous_rumble_contacts.get(rumble_id,[])
		if not old_rumble_normals.any(func(old: Vector3) -> bool: return old.dot(rumble_normal) > 0.9):
			var relative_rumble := previous_velocity - state.get_contact_collider_velocity_at_position(index)
			var rumble_speed := maxf(maxf(0,-relative_rumble.dot(rumble_normal)),state.get_contact_impulse(index).length() / maxf(1,mass))
			result.rumble_speed = maxf(result.rumble_speed,rumble_speed)
		if body != null and body.has_method("receive_sub_push"):
			if body.has_method("submarine_contact_damage") and not old_rumble_normals.any(func(old: Vector3) -> bool: return old.dot(rumble_normal) > 0.9):
				var contact_damage: float = body.submarine_contact_damage(previous_velocity,rumble_normal)
				if contact_damage > 0: take_damage.call_deferred(contact_damage,body.global_position,true,true)
			body.call_deferred("receive_sub_push",previous_velocity if previous_velocity.length_squared() > state.linear_velocity.length_squared() else state.linear_velocity,collision_height() * 0.5)
			continue
		var collider := state.get_contact_collider_id(index)
		var normal := state.get_contact_local_normal(index)
		if not contacts.has(collider): contacts[collider] = []
		contacts[collider].append(normal)
		var previous_normals: Array = previous_contacts.get(collider, [])
		# Terrain may be one body: touching its floor must not suppress a
		# later impact against a different face of that same terrain.
		if previous_normals.any(func(old: Vector3) -> bool: return old.dot(normal) > 0.9): continue
		var relative := previous_velocity - state.get_contact_collider_velocity_at_position(index)
		var closing := maxf(0.0, -relative.dot(normal))
		var impulse_speed := state.get_contact_impulse(index).length() / maxf(1.0, mass)
		strongest = maxf(strongest, maxf(closing, impulse_speed))
		var inflict := -1.0
		var rotating_hazard := body is StaticBody3D and body.has_meta("contact_inflict")
		if rotating_hazard: inflict = float(body.get_meta("contact_inflict"))
		if (body is RigidBody3D or body is FloatingMine) and body.get("stats") is Dictionary:
			var stats: Dictionary = body.get("stats")
			if stats.get("behavior","") == "thorium": inflict = 0.00006 if stats.get("id","") == "inert_thorium" else 0.0006
			elif stats.get("behavior","") in ["salvage","pearl"]: inflict = 0.1
			elif stats.get("behavior","") == "rock": inflict = float(stats.get("contact_inflict",0.8))
			elif body is FloatingMine: inflict = 0.5
		# Object damage uses centre-to-centre relative closing speed, rather
		# than solver impulses (which also contain restitution and constraints).
		var speed := closing
		if inflict >= 0 and not rotating_hazard:
			var direction := global_position - body.global_position
			if direction.length_squared() > 0.000001: speed = maxf(0,-relative.dot(direction.normalized()))
		var damage := impact_damage(speed,inflict)
		if damage > greatest_damage:
			greatest_damage = damage; result.damage_speed = speed; result.inflict = inflict
	previous_contacts = contacts
	previous_rumble_contacts = rumble_contacts
	result.speed = strongest
	return result

func _update_animation(delta: float) -> void:
	if visual == null: return
	var snapped_pods := active and movement.classic_sub_physics and not is_equal_approx(movement.tilt, last_pod_tilt)
	pod_rotation_power = clampf(absf(movement.tilt - last_pod_tilt) / maxf(delta, 0.0001) / maxf(0.01, deg_to_rad(float(movement.settings.tilt_speed))), 0.0, 1.0)
	last_pod_tilt = movement.tilt
	# Roles describe physical left/right after the +Z source faces Godot -Z.
	var parts: Dictionary = visual.get_meta("submarine_parts", {"left_pod": "Hull/RightPod", "right_pod": "Hull/LeftPod", "main_propeller": "Hull/RearPropeller", "left_propeller": "Hull/RightPod/RightPropeller", "right_propeller": "Hull/LeftPod/LeftPropeller"})
	for role in ["left_pod", "right_pod"]:
		if not parts.has(role): continue
		var pod := visual.get_node_or_null(NodePath(str(parts[role]))) as Node3D
		if pod == null: continue
		# Frozen docking poses must render directly: their child transforms
		# otherwise retain interpolation history from before the dock teleport.
		pod.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_INHERIT if active else Node.PHYSICS_INTERPOLATION_MODE_OFF
		var rest: Basis = pod.get_meta("rest_basis", pod.basis)
		var pose := pod.transform
		pose.basis = rest * Basis(Vector3.RIGHT, movement.tilt * float(visual.get_meta("pod_tilt_sign", -1.0)))
		pod.transform = pose
		if snapped_pods: pod.reset_physics_interpolation()
	var targets := Vector3(movement.main_power, movement.left_power, movement.right_power)
	var stop_time := float(movement.settings.propeller_spin_down)
	for i in range(3):
		if i > 0 and not movement.pods_aligned:
			targets[i] = 0.0
		var slowing := absf(targets[i]) < absf(propeller_speeds[i]) or targets[i] * propeller_speeds[i] < 0.0
		var response := stop_time if slowing else 0.15
		propeller_speeds[i] = targets[i] if response <= 0.0 else move_toward(propeller_speeds[i], targets[i], delta / response)
	angles += propeller_speeds * delta * TAU * 5.0
	var roles := ["main_propeller", "left_propeller", "right_propeller"]
	for i in range(roles.size()):
		angles[i] = fmod(angles[i], TAU)
		if not parts.has(roles[i]): continue
		var propeller := visual.get_node_or_null(NodePath(str(parts[roles[i]]))) as Node3D
		if propeller == null: continue
		propeller.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_INHERIT if active else Node.PHYSICS_INTERPOLATION_MODE_OFF
		var rest: Basis = propeller.get_meta("rest_basis", propeller.basis)
		var pose := propeller.transform
		pose.basis = rest * Basis(Vector3.BACK, angles[i])
		propeller.transform = pose
		if bubbles != null and visual.is_visible_in_tree():
			bubbles.surface_height = surface_height
			var direction := global_basis.z if i == 0 else global_basis * Vector3(0.0, -sin(movement.tilt), cos(movement.tilt))
			bubbles.emit_from(i, propeller.global_position + direction * signf(propeller_speeds[i]) * 0.05,
				direction, propeller_speeds[i], float(movement.settings.bubble_rate), delta)
