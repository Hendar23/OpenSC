extends RefCounted

const TerrainProfile = preload("res://surface_terrain_profile.gd")
const RockCrests = preload("res://surface_rock_crests.gd")
const SurfaceMotion = preload("res://surface_motion.gd")
const STATIONS := 160
const BEACH_RUN := 160.0
const ROCK_OFFSETS := [0.0, 4.5, 12.0, 24.0, 40.0, 58.0, 76.0]
const ROCK_LIFTS := [0.0, 4.2, 10.5, 16.5, 21.5, 24.5, 23.5]
const BEACH_OFFSETS := [-0.28, 8.0, 25.0, 55.0, 95.0, 125.0, BEACH_RUN]

class Station:
	var direction: Vector2
	var bounds_radius: float
	var radius := INF
	var height := -INF
	var anchored := false
	var sand := false
	var sand_blend := 0.0
	var beach_proximity := 0.0
	var gradient := Vector2.ZERO
	var grade := 0.0

static func build(world: Node3D) -> StaticBody3D:
	var profile := TerrainProfile.new(world)
	var level: float = world.get_meta("surface_height")
	var half := Vector2(profile.bounds.size.x, profile.bounds.size.z) * 0.5
	var center := profile.origin + half
	var stations: Array[Station] = []
	var anchors := 0
	for index in range(STATIONS):
		var direction := Vector2.from_angle(TAU * index / STATIONS)
		var station := _sample_station(profile, center, half, direction, level)
		stations.append(station)
		if is_finite(station.radius):
			station.anchored = true
			anchors += 1
	_bridge_gaps(stations, level)
	_set_beach_slopes(stations)
	_compute_beach_transitions(stations)
	var noise := FastNoiseLite.new()
	noise.seed = 2107
	noise.frequency = 0.032
	noise.fractal_octaves = 3
	var rings := _rings(stations, center, level, profile.bounds.position.y, noise)
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	var beach_count := 0
	for index in range(STATIONS):
		var next := (index + 1) % STATIONS
		var sandy_span := stations[index].sand and stations[next].sand
		if sandy_span: beach_count += 1
		for row in range(rings.size() - 1):
			var near: PackedVector3Array = rings[row]
			var far: PackedVector3Array = rings[row + 1]
			var c_a := _station_color(stations[index], row)
			var c_b := _station_color(stations[next], row)
			var c_fa := _station_color(stations[index], row + 1)
			var c_fb := _station_color(stations[next], row + 1)
			_triangle(tool, near[index], far[next], far[index], c_a, c_fb, c_fa)
			_triangle(tool, near[index], near[next], far[next], c_a, c_b, c_fb)
	tool.index()
	tool.generate_normals()
	var mesh := tool.commit()
	var material := _surface_material(world)
	var body := StaticBody3D.new()
	body.name = "CoastalExtension"
	body.collision_layer = SurfaceMotion.COAST_LAYER
	body.collision_mask = 2
	var terrain := MeshInstance3D.new()
	terrain.name = "ExtendedTerrain"
	terrain.mesh = mesh
	terrain.material_override = material
	body.add_child(terrain)
	var collider := CollisionShape3D.new()
	var shape := ConcavePolygonShape3D.new()
	shape.backface_collision = true
	shape.set_faces(mesh.get_faces())
	collider.shape = shape
	body.add_child(collider)
	body.set_meta("coast_anchors", anchors)
	body.set_meta("sandy_stations", beach_count)
	body.set_meta("beach_probes", _beach_probes(stations, rings))
	world.add_child(body)
	RockCrests.build(world, body, material)
	print("Coastal extension | %d/%d sampled rim stations | %d beach stations | highest point %.1f above sea" % [
		anchors, STATIONS, beach_count, mesh.get_aabb().end.y - level])
	return body

static func _station_color(station: Station, row: int) -> Color:
	if row >= 6:
		return Color(0.0, 0.0, 0.0, 1.0)
	if station.sand:
		return Color(1.0, 0.0, 0.0, 1.0)
	var blend := station.sand_blend * (1.0 - smoothstep(0.0, 3.5, float(row)))
	return Color(blend, 0.0, 0.0, 1.0)

static func _sample_station(profile: TerrainProfile, center: Vector2, half: Vector2, direction: Vector2, level: float) -> Station:
	var station := Station.new()
	station.direction = direction
	station.bounds_radius = minf(half.x / maxf(absf(direction.x), 0.0001), half.y / maxf(absf(direction.y), 0.0001))
	var rock_radius := INF
	var rock_height := -INF
	var radius := station.bounds_radius
	while radius > station.bounds_radius * 0.46:
		var index := profile.index_at(center + direction * radius)
		if index >= 0 and profile.heights[index] >= level - 1.65:
			var kind: int = profile.kinds[index]
			if kind == TerrainProfile.CLIFF or kind == TerrainProfile.SAND:
				station.radius = radius
				station.height = profile.heights[index]
				if kind == TerrainProfile.SAND:
					var edge := profile.sand_edge_at(center, direction, radius)
					if edge.is_finite():
						station.sand = true
						station.radius = edge.x
						station.height = edge.y
						station.gradient = Vector2(edge.z, edge.w)
				break
			if not is_finite(rock_radius):
				rock_radius = radius
				rock_height = profile.heights[index]
		radius -= profile.step * 0.7
	if not is_finite(station.radius) and is_finite(rock_radius):
		station.radius = rock_radius
		station.height = rock_height
	return station

static func _bridge_gaps(stations: Array[Station], level: float) -> void:
	var recorded := PackedInt32Array()
	for index in range(stations.size()):
		if is_finite(stations[index].radius): recorded.append(index)
	if recorded.size() < 3:
		for station in stations:
			station.radius = station.bounds_radius + 1.0
			station.height = level - 1.0
		return
	for anchor in range(recorded.size()):
		var start := recorded[anchor]
		var end := recorded[(anchor + 1) % recorded.size()]
		var gap := posmod(end - start, stations.size())
		for step in range(1, gap):
			var station := stations[(start + step) % stations.size()]
			var t := float(step) / gap
			var radius := lerpf(stations[start].radius, stations[end].radius, t)
			var detour := sin(PI * t) * smoothstep(4.0, 19.0, gap)
			station.radius = lerpf(radius, maxf(radius, station.bounds_radius - 4.0), detour)
			station.height = minf(level - 0.4, lerpf(stations[start].height, stations[end].height, t))

static func _set_beach_slopes(stations: Array[Station]) -> void:
	var first_rock := 0
	while first_rock < stations.size() and stations[first_rock].sand: first_rock += 1
	var beach: Array[Station] = []
	for step in range(1, stations.size() + 1):
		var station := stations[(first_rock + step) % stations.size()]
		if station.sand: beach.append(station)
		if (not station.sand or step == stations.size()) and not beach.is_empty():
			var outward := beach[beach.size() / 2].direction
			var gradients: Array[Vector2] = []
			for sample in beach: gradients.append(sample.gradient)
			gradients.sort_custom(func(a: Vector2, b: Vector2) -> bool: return a.dot(outward) < b.dot(outward))
			var plane := gradients[gradients.size() / 2]
			for sample in beach: sample.grade = plane.dot(sample.direction)
			beach.clear()

static func _compute_beach_transitions(stations: Array[Station]) -> void:
	var count := stations.size()
	for index in range(count):
		if stations[index].sand:
			stations[index].sand_blend = 1.0
			stations[index].beach_proximity = 1.0
			continue
		var min_dist := 999
		for offset in range(1, 5):
			if stations[posmod(index - offset, count)].sand or stations[posmod(index + offset, count)].sand:
				min_dist = offset
				break
		if min_dist <= 4:
			stations[index].beach_proximity = 1.0 - float(min_dist) / 5.0
			stations[index].sand_blend = 0.45 if min_dist == 1 else (0.18 if min_dist == 2 else 0.0)

static func _rings(stations: Array[Station], center: Vector2, level: float, bottom: float, noise: FastNoiseLite) -> Array[PackedVector3Array]:
	var rings: Array[PackedVector3Array] = []
	for row in range(8):
		var ring := PackedVector3Array()
		for index in range(STATIONS):
			var station := stations[index]
			var edge := center + station.direction * station.radius
			var ridge := noise.get_noise_2dv(edge)
			var rough := noise.get_noise_2dv(edge * 3.1 + Vector2(row * 7.5, row * 5.2))
			var run := 0.0
			var y := 0.0
			if station.sand:
				# Continue the original face all the way through the last visible row.
				run = BEACH_OFFSETS[mini(row, BEACH_OFFSETS.size() - 1)]
				y = station.height + station.grade * run
			else:
				# Keep the enclosing rock-pool rim snug behind the authored perimeter
				# and right up to bridged gaps so there are no hollow double walls.
				var base_setback := 5.5 if station.anchored else 1.5
				var setback := maxf(base_setback, station.bounds_radius - station.radius + 1.5)
				var base_y := level - 2.6
				var lift_scale := lerpf(1.0, 0.48, station.beach_proximity)
				if row < ROCK_OFFSETS.size():
					run = setback + float(ROCK_OFFSETS[row])
					var row_frac := float(row) / float(ROCK_OFFSETS.size() - 1)
					var variation := (ridge * 5.8 + rough * 1.9) * smoothstep(0.0, 0.45, row_frac)
					y = base_y + (float(ROCK_LIFTS[row]) + variation) * lift_scale
				else:
					run = setback + float(ROCK_OFFSETS[ROCK_OFFSETS.size() - 1]) + 6.0
					y = base_y + (float(ROCK_LIFTS[ROCK_LIFTS.size() - 1]) + ridge * 5.0) * lift_scale
			if row == 7: y = minf(y - 1.0, bottom - 2.0)
			var point := edge + station.direction * run
			ring.append(Vector3(point.x, y, point.y))
		rings.append(ring)
	return rings

static func _beach_probes(stations: Array[Station], rings: Array[PackedVector3Array]) -> Array:
	var probes := []
	for index in range(STATIONS):
		if not stations[index].sand or not stations[(index + 1) % STATIONS].sand: continue
		probes.append([rings[1][index].lerp(rings[2][index], 0.5),
			rings[5][index].lerp(rings[6][index], 0.5), stations[index].grade, rings[0][index]])
	return probes

static func _triangle(tool: SurfaceTool, a: Vector3, b: Vector3, c: Vector3,
		ca: Color, cb: Color, cc: Color) -> void:
	tool.set_color(ca)
	tool.add_vertex(a)
	tool.set_color(cb)
	tool.add_vertex(b)
	tool.set_color(cc)
	tool.add_vertex(c)

static func _surface_material(world: Node3D) -> ShaderMaterial:
	var rock: StandardMaterial3D
	var sand: StandardMaterial3D
	for node in world.get_children():
		if not node is MeshInstance3D or not node.has_meta("terrain_texture"): continue
		var name: String = node.get_meta("terrain_texture")
		var material := node.mesh.surface_get_material(0) as StandardMaterial3D
		if material == null or material.albedo_texture == null: continue
		if name.begins_with("CLIF") and (rock == null or name == "CLIF1"): rock = material
		if (name.begins_with("BEA") or name.begins_with("SAND")) and (sand == null or name == "BEA7"): sand = material
	var result := ShaderMaterial.new()
	result.shader = preload("res://surface_coast.gdshader")
	if rock != null: result.set_shader_parameter("cliff_texture", rock.albedo_texture)
	if sand != null: result.set_shader_parameter("beach_texture", sand.albedo_texture)
	result.set_shader_parameter("has_cliff_texture", rock != null)
	result.set_shader_parameter("has_beach_texture", sand != null)
	result.set_shader_parameter("surface_height", float(world.get_meta("surface_height")))
	return result
