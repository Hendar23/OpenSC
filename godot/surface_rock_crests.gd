extends RefCounted

const Ground = preload("res://world_loader.gd")
const Cache = preload("res://world_cache.gd")
const BANK_RUNS := [0.0, 0.75, 2.1, 4.4, 7.5, 11.2, 14.8]
const BANK_LIFTS := [0.0, 0.16, 0.38, 0.64, 0.86, 0.98, 1.0]
const ISLET_STEPS := 6

class Edge:
	var a: Vector3
	var b: Vector3
	var key_a: Vector3i
	var key_b: Vector3i
	var uv_a: Vector2
	var uv_b: Vector2
	var normal_a: Vector3
	var normal_b: Vector3
	var lean: Vector2
	var approach: Vector3
	var u_gradient: Vector3
	var v_gradient: Vector3
	var texture: String
	var material: Material
	var height := 0.0
	var taper_a := 1.0
	var taper_b := 1.0
	var is_islet := false
	var islet_id := -1

class IsletData:
	var base_y := 0.0
	var dome_height := 0.0
	var center_xz := Vector2.ZERO
	var rings: Array[Dictionary] = []
	var apex := Vector3.ZERO

class CliffEnd:
	var edge: Edge
	var point: Vector3
	var heading: Vector3
	var key: Vector3i
	var uv: Vector2
	var normal: Vector3
	var at_start: bool

static func build(world: Node3D, parent: StaticBody3D, rock_material: Material = null) -> void:
	var level: float = world.get_meta("surface_height")
	var bounds: AABB = world.get_meta("bounds")
	var pool_center := Vector2(bounds.get_center().x, bounds.get_center().z)
	var edges := _collect_edges(world, level)
	var by_vertex := {}
	for edge in edges:
		for key in [edge.key_a, edge.key_b]:
			if not by_vertex.has(key): by_vertex[key] = []
			by_vertex[key].append(edge)
	var continued_gaps := _continue_cliff_gaps(edges, by_vertex, level)
	var broad_noise := FastNoiseLite.new()
	broad_noise.seed = 4109
	broad_noise.frequency = 0.022
	broad_noise.fractal_octaves = 3
	var detail_noise := FastNoiseLite.new()
	detail_noise.seed = 8317
	detail_noise.frequency = 0.078
	detail_noise.fractal_octaves = 2
	var islets: Array[IsletData] = []
	var components := _classify_and_assign(edges, by_vertex, islets, broad_noise, detail_noise)
	var outward_by_vertex := _compute_outward_directions(edges, by_vertex, pool_center)
	var probes := []
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	if rock_material != null:
		tool.set_material(rock_material)
	var rock_color := Color(0.0, 0.0, 0.0, 1.0)
	for edge in edges:
		if edge.height <= 0.0: continue
		var join: Dictionary
		if edge.is_islet:
			join = _build_islet_edge(tool, edge, islets[edge.islet_id], rock_color)
		else:
			join = _build_bank_edge(tool, edge, outward_by_vertex, level, rock_color, broad_noise, detail_noise)
		if not join.is_empty(): probes.append(join)
	tool.index()
	tool.generate_normals()
	var mesh := tool.commit()
	if mesh.get_surface_count() > 0:
		var crest := MeshInstance3D.new()
		crest.name = "ContinuedRockFaces"
		crest.mesh = mesh
		if rock_material != null:
			crest.material_override = rock_material
		parent.add_child(crest)
		var shape := ConcavePolygonShape3D.new()
		shape.backface_collision = true
		shape.set_faces(mesh.get_faces())
		var collider := CollisionShape3D.new()
		collider.name = "RockFaceCollision"
		collider.shape = shape
		parent.add_child(collider)
	parent.set_meta("rock_joins", probes)
	print("Continued %d rock edges across %d crests, joining %d cliff gaps" % [probes.size(), components, continued_gaps])

static func _continue_cliff_gaps(edges: Array[Edge], by_vertex: Dictionary, level: float) -> int:
	var ends: Array[CliffEnd] = []
	for key: Vector3i in by_vertex:
		if by_vertex[key].size() != 1: continue
		var edge: Edge = by_vertex[key][0]
		if not edge.texture.begins_with("CLIF") and edge.texture != "BACKUP": continue
		var at_start := edge.key_a == key
		var point := edge.a if at_start else edge.b
		if absf(point.y - level) > 1.2: continue
		var heading := point - (edge.b if at_start else edge.a)
		if heading.length_squared() < 0.0001 or absf(heading.normalized().y) > 0.65: continue
		var end := CliffEnd.new()
		end.edge = edge
		end.point = point
		end.heading = Vector3(heading.x, 0.0, heading.z).normalized()
		end.key = key
		end.uv = edge.uv_a if at_start else edge.uv_b
		end.normal = edge.normal_a if at_start else edge.normal_b
		end.at_start = at_start
		ends.append(end)
	var nearest := {}
	for end in ends:
		var shortest := 16.0
		for other in ends:
			if end.at_start == other.at_start or absf(end.point.y - other.point.y) > 0.9: continue
			if end.edge.approach.dot(other.edge.approach) < 0.45: continue
			var gap := Vector3(other.point.x - end.point.x, 0.0, other.point.z - end.point.z)
			var distance := gap.length()
			if distance < 0.15 or distance >= shortest: continue
			var direction := gap / distance
			if end.heading.dot(direction) < 0.65 or other.heading.dot(-direction) < 0.65: continue
			shortest = distance
			nearest[end] = other
	var joined := 0
	for end in ends:
		if end.at_start or not nearest.has(end): continue
		var other: CliffEnd = nearest[end]
		if nearest.get(other) != end: continue
		_add_cliff_gap(end, other, level, edges, by_vertex)
		joined += 1
	return joined

static func _add_cliff_gap(from: CliffEnd, to: CliffEnd, level: float, edges: Array[Edge], by_vertex: Dictionary) -> void:
	var distance := from.point.distance_to(to.point)
	var handle := distance / 3.0
	var waterline := minf(level - 0.65, minf(from.point.y, to.point.y))
	var segments := maxi(2, ceili(distance / 3.0) * 2)
	var a := from.point
	var key_a := from.key
	for index in range(1, segments + 1):
		var t := float(index) / segments
		var b := from.point.bezier_interpolate(from.point + from.heading * handle, to.point + to.heading * handle, to.point, t)
		b.y = lerpf(b.y, waterline, sin(PI * t))
		var key_b := Vector3i((b * 100.0).round())
		if index == segments:
			b = to.point
			key_b = to.key
		var source := from if index <= segments / 2.0 else to
		var edge := Edge.new()
		edge.a = a
		edge.b = b
		edge.key_a = key_a
		edge.key_b = key_b
		edge.uv_a = source.uv + Vector2(source.edge.u_gradient.dot(a - source.point), source.edge.v_gradient.dot(a - source.point))
		edge.uv_b = source.uv + Vector2(source.edge.u_gradient.dot(b - source.point), source.edge.v_gradient.dot(b - source.point))
		edge.normal_a = from.normal.lerp(to.normal, float(index - 1) / segments).normalized()
		edge.normal_b = from.normal.lerp(to.normal, t).normalized()
		edge.lean = from.edge.lean.lerp(to.edge.lean, (float(index) - 0.5) / segments)
		edge.approach = source.edge.approach
		edge.u_gradient = source.edge.u_gradient
		edge.v_gradient = source.edge.v_gradient
		edge.texture = source.edge.texture
		edge.material = source.edge.material
		edges.append(edge)
		by_vertex[key_a].append(edge)
		if not by_vertex.has(key_b): by_vertex[key_b] = []
		by_vertex[key_b].append(edge)
		a = b
		key_a = key_b

static func _collect_edges(world: Node3D, level: float) -> Array[Edge]:
	var boundaries := {}
	for node in world.get_children():
		if not node is MeshInstance3D or not node.has_meta("terrain_texture"): continue
		var texture: String = node.get_meta("terrain_texture")
		var mesh: Mesh = Cache.terrain_source(node)
		if mesh.get_aabb().end.y + node.position.y < level - 1.25: continue
		for surface in range(mesh.get_surface_count()):
			var arrays: Array = mesh.surface_get_arrays(surface)
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var uv: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
			var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
			var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
			var count := vertices.size() if indices.is_empty() else indices.size()
			var material := mesh.surface_get_material(surface)
			for index in range(0, count, 3):
				var points := PackedVector3Array()
				var texcoords := PackedVector2Array()
				var shading := PackedVector3Array()
				for corner in range(3):
					var vertex := index + corner if indices.is_empty() else indices[index + corner]
					points.append(node.transform * vertices[vertex])
					texcoords.append(uv[vertex])
					shading.append((node.transform.basis * normals[vertex]).normalized())
				if maxf(points[0].y, maxf(points[1].y, points[2].y)) < level - 1.25: continue
				for corner in range(3):
					var next := (corner + 1) % 3
					if minf(points[corner].y, points[next].y) < level - 1.25: continue
					_record(boundaries, points, texcoords, shading, corner, texture, material)
	var edges: Array[Edge] = []
	for entry in boundaries.values():
		if entry is Edge: edges.append(entry)
	return edges

static func _record(boundaries: Dictionary, points: PackedVector3Array, uv: PackedVector2Array,
		normals: PackedVector3Array, corner: int, texture: String, material: Material) -> void:
	var next := (corner + 1) % 3
	var third := (corner + 2) % 3
	var a := points[corner]
	var b := points[next]
	var key_a := Vector3i((a * 100.0).round())
	var key_b := Vector3i((b * 100.0).round())
	if key_a == key_b: return
	var p := str(key_a)
	var q := str(key_b)
	var key := p + q if p < q else q + p
	if boundaries.has(key):
		boundaries[key] = null
		return
	var rock := Ground.is_natural_ground(texture) and not texture.begins_with("BEA") and not texture.begins_with("SAND")
	if not rock and texture != "BACKUP":
		boundaries[key] = null
		return
	var e := b - a
	var f := points[third] - a
	var normal := e.cross(f).normalized()
	var divisor := e.dot(f.cross(normal))
	if absf(divisor) < 0.0001:
		boundaries[key] = null
		return
	var along := f.cross(normal) / divisor
	var across := normal.cross(e) / divisor
	var delta_uv := uv[next] - uv[corner]
	var other_uv := uv[third] - uv[corner]
	var uphill := Vector3.UP.slide(normal).normalized()
	var edge := Edge.new()
	edge.a = a
	edge.b = b
	edge.key_a = key_a
	edge.key_b = key_b
	edge.uv_a = uv[corner]
	edge.uv_b = uv[next]
	edge.normal_a = normals[corner]
	edge.normal_b = normals[next]
	edge.lean = (Vector2(uphill.x, uphill.z) / maxf(0.35, uphill.y)).limit_length(1.0)
	var horizontal := Vector3(e.x, 0.0, e.z).normalized()
	var interior := Vector3(f.x, 0.0, f.z)
	edge.approach = interior.normalized() if horizontal.is_zero_approx() else interior.slide(horizontal).normalized()
	edge.u_gradient = along * delta_uv.x + across * other_uv.x
	edge.v_gradient = along * delta_uv.y + across * other_uv.y
	edge.texture = texture
	edge.material = material
	boundaries[key] = edge

static func _classify_and_assign(edges: Array[Edge], by_vertex: Dictionary, islets: Array[IsletData],
		broad: FastNoiseLite, detail: FastNoiseLite) -> int:
	var seen := {}
	var components := 0
	for first in edges:
		if seen.has(first): continue
		var chain: Array[Edge] = [first]
		var index := 0
		var length := 0.0
		var extent := AABB(first.a, Vector3.ZERO)
		var unique_verts := {}
		var open_ends := 0
		seen[first] = true
		while index < chain.size():
			var edge := chain[index]
			index += 1
			length += edge.a.distance_to(edge.b)
			extent = extent.expand(edge.a).expand(edge.b)
			unique_verts[edge.key_a] = edge.a
			unique_verts[edge.key_b] = edge.b
			for key in [edge.key_a, edge.key_b]:
				for next in by_vertex[key]:
					if seen.has(next): continue
					seen[next] = true
					chain.append(next)
		if length < 3.0 or chain.size() < 4: continue
		for key: Vector3i in unique_verts:
			if by_vertex[key].size() == 1: open_ends += 1
		components += 1
		var span := Vector2(extent.size.x, extent.size.z).length()
		var is_islet := open_ends == 0 and span < 120.0
		if is_islet:
			var islet := _build_islet_rings(unique_verts, by_vertex, broad, detail)
			var islet_id := islets.size()
			islets.append(islet)
			for edge in chain:
				edge.is_islet = true
				edge.islet_id = islet_id
				edge.height = islet.dome_height
				edge.taper_a = 1.0
				edge.taper_b = 1.0
		else:
			var bank_height := clampf(span * 0.12, 7.0, 15.0)
			var taper := _terminal_distances(chain, by_vertex, clampf(bank_height * 0.9, 6.0, 15.0))
			for edge in chain:
				edge.height = bank_height
				edge.taper_a = taper.get(edge.key_a, 1.0)
				edge.taper_b = taper.get(edge.key_b, 1.0)
	return components

static func _build_islet_rings(unique_verts: Dictionary, by_vertex: Dictionary,
		broad: FastNoiseLite, detail: FastNoiseLite) -> IsletData:
	var data := IsletData.new()
	var sum_xz := Vector2.ZERO
	var sum_y := 0.0
	for pos: Vector3 in unique_verts.values():
		sum_xz += Vector2(pos.x, pos.z)
		sum_y += pos.y
	var count := float(unique_verts.size())
	data.center_xz = sum_xz / count
	data.base_y = sum_y / count
	var avg_radius := 0.0
	for pos: Vector3 in unique_verts.values():
		avg_radius += Vector2(pos.x, pos.z).distance_to(data.center_xz)
	avg_radius /= count
	data.dome_height = clampf(avg_radius * 0.34, 2.0, 7.2)

	# Build a neighbor table for curve-shortening (Laplacian) inward flow so
	# non-convex / peanut-shaped islets shrink cleanly inside their own outline.
	var neighbors := {}
	var current_xz := {}
	var ring0 := {}
	for key: Vector3i in unique_verts:
		var pos: Vector3 = unique_verts[key]
		ring0[key] = pos
		current_xz[key] = Vector2(pos.x, pos.z)
		var adj: Array[Vector3i] = []
		for edge: Edge in by_vertex[key]:
			var other := edge.key_b if key == edge.key_a else edge.key_a
			if unique_verts.has(other) and not other in adj:
				adj.append(other)
		neighbors[key] = adj
	data.rings.append(ring0)

	for step in range(1, ISLET_STEPS + 1):
		var t := float(step) / float(ISLET_STEPS + 1)
		# Curve-shortening passes keep concave bays from being bridged across.
		var smooth_iters := 4 + step * 2
		for _iter in range(smooth_iters):
			var next_xz := {}
			for key: Vector3i in current_xz:
				var p: Vector2 = current_xz[key]
				var adj: Array = neighbors[key]
				if adj.is_empty():
					next_xz[key] = p
					continue
				var avg := Vector2.ZERO
				for nkey: Vector3i in adj:
					avg += current_xz[nkey]
				avg /= float(adj.size())
				next_xz[key] = p.lerp(avg, 0.45)
			current_xz = next_xz
		# Gentle pull toward the centroid grows stronger on upper rings.
		var pull := 0.06 + 0.16 * t
		var ring := {}
		var profile := pow(sin(t * PI * 0.5), 0.78)
		var fade := smoothstep(0.0, 0.25, t)
		for key: Vector3i in current_xz:
			var xz: Vector2 = current_xz[key].lerp(data.center_xz, pull)
			current_xz[key] = xz
			var ridge := broad.get_noise_2d(xz.x, xz.y) * 0.32 + detail.get_noise_2d(xz.x, xz.y) * 0.12
			var base_pos: Vector3 = unique_verts[key]
			var y := lerpf(base_pos.y, data.base_y, t) + data.dome_height * profile * (1.0 + ridge * fade)
			ring[key] = Vector3(xz.x, y, xz.y)
		data.rings.append(ring)

	var top_sum := Vector2.ZERO
	for xz: Vector2 in current_xz.values():
		top_sum += xz
	var apex_xz := top_sum / count
	var apex_ridge := broad.get_noise_2d(apex_xz.x, apex_xz.y) * 0.28 + detail.get_noise_2d(apex_xz.x, apex_xz.y) * 0.10
	data.apex = Vector3(apex_xz.x, data.base_y + data.dome_height * (1.0 + apex_ridge), apex_xz.y)
	return data

static func _compute_outward_directions(edges: Array[Edge], by_vertex: Dictionary, pool_center: Vector2) -> Dictionary:
	var dirs := {}
	var positions := {}
	for edge in edges:
		if edge.is_islet or edge.height <= 0.0: continue
		# Uphill lean points into the rock mass; blend with radial away from pool center
		# so headlands never project back out over the water.
		var mid := (Vector2(edge.a.x, edge.a.z) + Vector2(edge.b.x, edge.b.z)) * 0.5
		var radial := (mid - pool_center).normalized()
		var uphill := edge.lean.normalized() if edge.lean.length_squared() > 0.0001 else radial
		var away := uphill if uphill.dot(radial) > 0.15 else uphill.lerp(radial, 0.65).normalized()
		for pair in [[edge.key_a, edge.a], [edge.key_b, edge.b]]:
			var key: Vector3i = pair[0]
			var pos: Vector3 = pair[1]
			positions[key] = Vector2(pos.x, pos.z)
			dirs[key] = dirs.get(key, Vector2.ZERO) + away
	for key: Vector3i in dirs:
		var radial: Vector2 = (positions[key] - pool_center).normalized()
		var d: Vector2 = dirs[key]
		if d.length_squared() < 0.0001:
			d = radial
		else:
			d = d.normalized()
			if d.dot(radial) < 0.25:
				d = d.lerp(radial, 0.6).normalized()
		dirs[key] = d
	for _pass in range(5):
		var next_dirs := {}
		for key: Vector3i in dirs:
			var sum: Vector2 = dirs[key] * 2.0
			for edge: Edge in by_vertex[key]:
				if edge.is_islet or edge.height <= 0.0: continue
				var other := edge.key_b if key == edge.key_a else edge.key_a
				if dirs.has(other):
					sum += dirs[other]
			next_dirs[key] = sum.normalized() if sum.length_squared() > 0.0001 else dirs[key]
		dirs = next_dirs
	return dirs

static func _terminal_distances(chain: Array[Edge], by_vertex: Dictionary, run: float) -> Dictionary:
	var distance := {}
	var queue: Array[Vector3i] = []
	for edge in chain:
		for key in [edge.key_a, edge.key_b]:
			if by_vertex[key].size() != 1: continue
			distance[key] = 0.0
			queue.append(key)
	var index := 0
	while index < queue.size():
		var key := queue[index]
		index += 1
		for edge: Edge in by_vertex[key]:
			var next := edge.key_b if key == edge.key_a else edge.key_a
			var cost: float = distance[key] + edge.a.distance_to(edge.b)
			if cost >= run or cost >= float(distance.get(next, INF)): continue
			distance[next] = cost
			queue.append(next)
	for key in distance: distance[key] = smoothstep(0.0, run, distance[key])
	return distance

static func _build_islet_edge(tool: SurfaceTool, edge: Edge, islet: IsletData, color: Color) -> Dictionary:
	var prev_a: Vector3 = islet.rings[0][edge.key_a]
	var prev_b: Vector3 = islet.rings[0][edge.key_b]
	var first_a: Vector3 = islet.rings[1][edge.key_a]
	var outward := Vector3.UP + Vector3(edge.approach.x, 0.0, edge.approach.z) * 0.3
	for index in range(1, islet.rings.size()):
		var next_a: Vector3 = islet.rings[index][edge.key_a]
		var next_b: Vector3 = islet.rings[index][edge.key_b]
		_add_oriented_tri(tool, prev_a, prev_b, next_a, outward, color)
		_add_oriented_tri(tool, prev_b, next_b, next_a, outward, color)
		prev_a = next_a
		prev_b = next_b
	_add_oriented_tri(tool, prev_a, prev_b, islet.apex, Vector3.UP, color)
	var seam := (edge.a + edge.b) * 0.5
	var first_face := (edge.a + edge.b + first_a) / 3.0
	var normal := (edge.b - edge.a).cross(first_a - edge.a).normalized()
	return {"seam": seam, "approach": edge.approach, "height": edge.height,
		"point": first_face, "normal": normal, "material": edge.texture}

static func _bank_point(base: Vector3, outward: Vector2, bank_height: float, taper: float,
		run_base: float, lift_frac: float, broad: FastNoiseLite, detail: FastNoiseLite) -> Vector3:
	var run := run_base * lerpf(0.30, 1.0, taper)
	var xz := Vector2(base.x, base.z) + outward * run
	var fade := smoothstep(0.0, 0.22, lift_frac)
	var macro := broad.get_noise_2d(xz.x, xz.y)
	var crag := detail.get_noise_2d(xz.x, xz.y)
	var varied_height := bank_height * (0.95 + 0.34 * macro + 0.12 * crag * fade) * taper
	var lift := varied_height * lift_frac + sin(lift_frac * PI * 3.0) * 0.24 * fade * taper
	return Vector3(xz.x, base.y + lift, xz.y)

static func _build_bank_edge(tool: SurfaceTool, edge: Edge, outward_by_vertex: Dictionary,
		level: float, color: Color, broad: FastNoiseLite, detail: FastNoiseLite) -> Dictionary:
	var out_a: Vector2 = outward_by_vertex.get(edge.key_a, edge.lean.normalized())
	var out_b: Vector2 = outward_by_vertex.get(edge.key_b, edge.lean.normalized())
	var prev_a := edge.a
	var prev_b := edge.b
	var desired := (Vector3(-out_a.x - out_b.x, 0.0, -out_a.y - out_b.y).normalized() + Vector3.UP * 0.7).normalized()
	var first_a := _bank_point(edge.a, out_a, edge.height, edge.taper_a, BANK_RUNS[1], BANK_LIFTS[1], broad, detail)
	for index in range(1, BANK_RUNS.size()):
		var next_a := _bank_point(edge.a, out_a, edge.height, edge.taper_a, BANK_RUNS[index], BANK_LIFTS[index], broad, detail)
		var next_b := _bank_point(edge.b, out_b, edge.height, edge.taper_b, BANK_RUNS[index], BANK_LIFTS[index], broad, detail)
		_add_oriented_tri(tool, prev_a, prev_b, next_a, desired, color)
		_add_oriented_tri(tool, prev_b, next_b, next_a, desired, color)
		prev_a = next_a
		prev_b = next_b
	# Close the back of the ridge down below the waterline so narrow headlands
	# never appear hollow or floating from side angles.
	var back_a := Vector3(prev_a.x + out_a.x * 2.5, level - 3.0, prev_a.z + out_a.y * 2.5)
	var back_b := Vector3(prev_b.x + out_b.x * 2.5, level - 3.0, prev_b.z + out_b.y * 2.5)
	var back_normal := Vector3(out_a.x + out_b.x, 0.35, out_a.y + out_b.y).normalized()
	_add_oriented_tri(tool, prev_a, prev_b, back_a, back_normal, color)
	_add_oriented_tri(tool, prev_b, back_b, back_a, back_normal, color)
	var seam := (edge.a + edge.b) * 0.5
	var first_face := (edge.a + edge.b + first_a) / 3.0
	var normal := (edge.b - edge.a).cross(first_a - edge.a).normalized()
	return {"seam": seam, "approach": edge.approach, "height": edge.height * minf(edge.taper_a, edge.taper_b),
		"point": first_face, "normal": normal, "material": edge.texture}

static func _add_oriented_tri(tool: SurfaceTool, a: Vector3, b: Vector3, c: Vector3,
		desired_normal: Vector3, color: Color) -> void:
	if (c - a).cross(b - a).dot(desired_normal) < 0.0:
		var tmp := b
		b = c
		c = tmp
	tool.set_color(color)
	tool.add_vertex(a)
	tool.set_color(color)
	tool.add_vertex(b)
	tool.set_color(color)
	tool.add_vertex(c)
