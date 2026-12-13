extends RefCounted
## Tracks the surfaced submarine's world-space path so the ocean shader can
## render a curved Kelvin V-wake, transverse waves, bow wave, and fading stern foam.

const MAX_POINTS := 48
const STEP_DISTANCE := 0.32
const MAX_AGE := 7.0
const REFERENCE_SPEED := 3.28
const MAX_WAKE_HALF_WIDTH := 5.5

var _points: Array[Dictionary] = []
var _head_arc := 0.0
var _last_pos := Vector2.ZERO
var _has_last := false
var _smoothed_forward := 0.0
var _smoothed_speed := 0.0
var _was_in_contact := false

var _pos_age := PackedVector4Array()
var _meta := PackedVector4Array()

func _init() -> void:
	_pos_age.resize(MAX_POINTS)
	_meta.resize(MAX_POINTS)

func reset(ocean: ShaderMaterial = null) -> void:
	_points.clear()
	_head_arc = 0.0
	_has_last = false
	_smoothed_forward = 0.0
	_smoothed_speed = 0.0
	_was_in_contact = false
	if ocean != null:
		ocean.set_shader_parameter("wake_count", 0)
		ocean.set_shader_parameter("wake_bounds", Vector4(1e6, 1e6, -1e6, -1e6))
		ocean.set_shader_parameter("hull_speed", Vector2.ZERO)

func update(
	hull_pos: Vector2,
	heading: Vector2,
	velocity: Vector2,
	contact: float,
	sea_time: float,
	delta: float,
	ocean: ShaderMaterial
) -> void:
	var dir := heading.normalized() if heading.length_squared() > 1e-6 else Vector2(0.0, -1.0)
	var forward_speed := velocity.dot(dir)
	var horiz_speed := velocity.length()
	var blend := clampf(delta * 8.0, 0.0, 1.0) if delta > 0.0 else 1.0
	_smoothed_forward = lerpf(_smoothed_forward, clampf(forward_speed / REFERENCE_SPEED, -1.0, 1.35), blend)
	_smoothed_speed = lerpf(_smoothed_speed, clampf(horiz_speed / REFERENCE_SPEED, 0.0, 1.35), blend)

	var in_contact := contact > 0.02
	if in_contact:
		if not _has_last or (not _was_in_contact and not _points.is_empty() and hull_pos.distance_to(_points[0].pos) > 3.5):
			_points.clear()
			_head_arc = 0.0
		elif _has_last:
			var moved := hull_pos.distance_to(_last_pos)
			if moved > 3.5:
				_points.clear()
				_head_arc = 0.0
			else:
				_head_arc += moved

		var sample := {
			"pos": hull_pos,
			"time": sea_time,
			"arc": _head_arc,
			"speed": _smoothed_speed,
			"contact": contact,
		}
		if _points.is_empty():
			_points.append(sample)
			_points.append(sample.duplicate())
		else:
			_points[0] = sample
			if _points.size() < 2:
				_points.append(sample.duplicate())
			elif hull_pos.distance_to(_points[1].pos) >= STEP_DISTANCE:
				_points.insert(1, sample.duplicate())
				if _points.size() > MAX_POINTS:
					_points.resize(MAX_POINTS)
		_last_pos = hull_pos
		_has_last = true
	else:
		# Sub is submerged: keep existing trail aging out, but don't drag the head along.
		if _was_in_contact and not _points.is_empty():
			_points[0].contact = 0.0
		_has_last = false
	_was_in_contact = in_contact

	# Prune points older than MAX_AGE (keep one extra tail point so fade-out is seamless).
	while _points.size() > 2 and (sea_time - _points[_points.size() - 2].time) > MAX_AGE:
		_points.pop_back()
	if not in_contact and not _points.is_empty() and (sea_time - _points[0].time) > MAX_AGE:
		_points.clear()

	_upload(_points, sea_time, _head_arc, ocean)
	ocean.set_shader_parameter("hull_speed", Vector2(_smoothed_forward, _smoothed_speed))

func apply_at_time(sample_time: float, ocean: ShaderMaterial) -> void:
	if _points.is_empty():
		ocean.set_shader_parameter("wake_count", 0)
		ocean.set_shader_parameter("wake_bounds", Vector4(1e6, 1e6, -1e6, -1e6))
		return
	var visible: Array[Dictionary] = []
	for p in _points:
		var age := sample_time - float(p.time)
		if age >= -0.02 and age <= MAX_AGE + 0.5:
			visible.append(p)
	if visible.size() < 2:
		ocean.set_shader_parameter("wake_count", 0)
		ocean.set_shader_parameter("wake_bounds", Vector4(1e6, 1e6, -1e6, -1e6))
		return
	_upload(visible, sample_time, float(visible[0].arc), ocean)

func _upload(points: Array[Dictionary], sea_time: float, head_arc: float, ocean: ShaderMaterial) -> void:
	var count := mini(points.size(), MAX_POINTS)
	var min_x := INF
	var min_z := INF
	var max_x := -INF
	var max_z := -INF
	for i in range(count):
		var p: Dictionary = points[i]
		var pos: Vector2 = p.pos
		var age := maxf(0.0, sea_time - float(p.time))
		_pos_age[i] = Vector4(pos.x, pos.y, age, float(p.arc))
		_meta[i] = Vector4(float(p.speed), float(p.contact), 0.0, 0.0)
		min_x = minf(min_x, pos.x)
		min_z = minf(min_z, pos.y)
		max_x = maxf(max_x, pos.x)
		max_z = maxf(max_z, pos.y)

	if count < 2:
		ocean.set_shader_parameter("wake_count", 0)
		ocean.set_shader_parameter("wake_bounds", Vector4(1e6, 1e6, -1e6, -1e6))
	else:
		ocean.set_shader_parameter("wake_count", count)
		ocean.set_shader_parameter("wake_head_arc", head_arc)
		ocean.set_shader_parameter("wake_bounds", Vector4(
			min_x - MAX_WAKE_HALF_WIDTH,
			min_z - MAX_WAKE_HALF_WIDTH,
			max_x + MAX_WAKE_HALF_WIDTH,
			max_z + MAX_WAKE_HALF_WIDTH
		))
		ocean.set_shader_parameter("wake_pos_age", _pos_age)
		ocean.set_shader_parameter("wake_meta", _meta)
