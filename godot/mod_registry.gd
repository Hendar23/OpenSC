extends RefCounted

const MAX_SCENERY := 12000
const MOVEMENT_KEYS := ["main_forward", "main_reverse", "side_thrust", "forward_speed", "reverse_speed", "vertical_speed", "forward_drag", "lateral_drag", "vertical_drag", "turn_acceleration", "turn_speed", "turn_drag", "tilt_speed", "camera_distance", "mass", "water_resistance", "pitch_acceleration", "pitch_speed", "upright_strength", "upright_damping", "propeller_spin_down", "bubble_rate", "impact_damage_threshold", "impact_damage_scale"]
static var initialized := false
static var root := ""
static var preference_path := ""
static var packs: Array[Dictionary] = []
static var enabled: Array[String] = []
static var order: Array[String] = []
static var layers := {}
static var movement := {}
static var moonlight_energy := 0.0
static var conflicts: Array[String] = []
static var runtime_warnings: Array[String] = []
static var _mounted_resource_packs := {}

static func protected_model_path(path: String) -> bool:
	return path.begins_with("res://_protected_mods/") and path.get_extension().to_lower() == "scn"

static func _resource_root(value: Variant, folder: String, id: String, mount_protected: bool) -> String:
	if not value is Dictionary: return ""
	var relative := str(value.get("file", "")).replace("\\", "/")
	var path := folder.path_join(relative).simplify_path()
	if relative.is_absolute_path() or relative.get_extension().to_lower() != "pck" or not path.begins_with(folder + "/") or not FileAccess.file_exists(path): return ""
	var header := FileAccess.open(path, FileAccess.READ)
	if header == null or header.get_length() < 24: return ""
	var bytes := header.get_buffer(24)
	header.close()
	if bytes.slice(0, 4).get_string_from_ascii() != "GDPC" or (bytes.decode_u32(20) & 1) == 0: return ""
	var virtual := str(value.get("root", ""))
	var prefix := "res://_protected_mods/" + id + "/"
	if not virtual.begins_with(prefix): return ""
	var suffix := virtual.trim_prefix(prefix)
	if suffix.length() != 24: return ""
	for character in suffix:
		if character not in "0123456789abcdef": return ""
	if not mount_protected and not _mounted_resource_packs.has(virtual): return virtual
	var digest := FileAccess.get_sha256(path)
	if _mounted_resource_packs.has(virtual):
		# Godot cannot unmount packs. Changed content uses a new namespace; never
		# silently mix a hot-replaced pack with resources from the old version.
		return virtual if _mounted_resource_packs[virtual] == digest else ""
	if not ProjectSettings.load_resource_pack(path, false): return ""
	if not FileAccess.file_exists(virtual.path_join("proof.txt")): return ""
	_mounted_resource_packs[virtual] = digest
	return virtual

static func ensure(read_preferences: bool = true) -> void:
	if not initialized: initialize(read_preferences)

static func initialize(read_preferences: bool = true, folder: String = "", preferences: String = "") -> void:
	var storage = preload("res://player_storage.gd")
	var paths = preload("res://runtime_paths.gd")
	root = paths.external(storage.mods_path() if folder.is_empty() else folder).replace("\\", "/").simplify_path().trim_suffix("/")
	if folder.is_empty():
		var result := DirAccess.make_dir_recursive_absolute(root)
		if result != OK: push_warning(String(TranslationServer.translate("Could not create player Mods folder: %s")) % error_string(result))
	preference_path = preload("res://player_storage.gd").preferences_path() if preferences.is_empty() else preferences
	enabled.clear()
	order.clear()
	if read_preferences:
		var config := ConfigFile.new()
		if config.load(preference_path) == OK:
			for id in config.get_value("mods", "enabled", []): enabled.append(str(id))
			for id in config.get_value("mods", "order", []): order.append(str(id))
	initialized = true
	refresh()

static func refresh() -> void:
	packs = discover_installed(order, true)
	order.clear()
	for pack in packs: order.append(str(pack.id))
	_rebuild()

static func discover_installed(priorities: Array[String], mount_protected: bool = false) -> Array[Dictionary]:
	var found := _discover(root, mount_protected)
	found.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		var first := priorities.find(str(a.id))
		var second := priorities.find(str(b.id))
		if first < 0: first = 100000
		if second < 0: second = 100000
		return str(a.name).naturalnocasecmp_to(str(b.name)) < 0 if first == second else first < second
	)
	return found

static func _discover(location: String, mount_protected: bool) -> Array[Dictionary]:
	var found: Array[Dictionary] = []
	if not DirAccess.dir_exists_absolute(location): return found
	var ids := {}
	for folder in DirAccess.get_directories_at(location):
		if folder.begins_with("."): continue
		var pack := _read_pack(location.path_join(folder), mount_protected)
		if pack.is_empty(): continue
		if ids.has(pack.id):
			pack.valid = false
			pack.errors.append(String(TranslationServer.translate("Duplicate mod ID: %s")) % str(pack.id))
			ids[pack.id].valid = false
			ids[pack.id].errors.append(String(TranslationServer.translate("Duplicate mod ID: %s")) % str(pack.id))
		ids[pack.id] = pack
		found.append(pack)
	return found

static func _read_pack(folder: String, mount_protected: bool = true) -> Dictionary:
	var path := folder.path_join("mod.json")
	if not FileAccess.file_exists(path): return {}
	var pack := {"id": folder.get_file(), "name": folder.get_file(), "version": "", "description": "", "folder": folder, "valid": true, "errors": [], "assets": {}, "movement": {}}
	var parser := JSON.new()
	if parser.parse(FileAccess.get_file_as_string(path)) != OK or not parser.data is Dictionary:
		pack.valid = false
		pack.errors.append(String(TranslationServer.translate("Could not read mod.json: %s")) % parser.get_error_message())
		return pack
	var manifest: Dictionary = parser.data
	if int(manifest.get("schema_version", 0)) != 1:
		pack.valid = false
		pack.errors.append(TranslationServer.translate("Unsupported manifest version; expected schema_version 1."))
	var id := str(manifest.get("id", ""))
	var valid_id := not id.is_empty()
	for character in id:
		if not character in "abcdefghijklmnopqrstuvwxyz0123456789._-": valid_id = false
	if not valid_id:
		pack.valid = false
		pack.errors.append(TranslationServer.translate("Mod ID must contain lowercase letters, numbers, dots, underscores or hyphens."))
	else: pack.id = id
	pack.name = str(manifest.get("name", pack.id))
	pack.version = str(manifest.get("version", "1.0"))
	pack.description = str(manifest.get("description", ""))
	if manifest.has("moonlight_energy"):
		var energy: Variant = manifest.moonlight_energy
		if (energy is float or energy is int) and is_finite(float(energy)) and float(energy) >= 0.0 and float(energy) <= 0.12:
			pack.moonlight_energy = float(energy)
		else:
			pack.valid = false
			pack.errors.append(TranslationServer.translate("Moonlight energy must be a number from 0 to 0.12."))
	var asset_folder := folder
	var protected := manifest.has("resource_pack")
	if protected:
		asset_folder = _resource_root(manifest.resource_pack, folder, str(pack.id), mount_protected) if valid_id else ""
		if asset_folder.is_empty():
			pack.valid = false
			pack.errors.append(TranslationServer.translate("Could not mount protected mod assets with this game build; restart after replacing a pack."))
			return pack
		# Discovery can show an unmounted pack's manifest. Its resources are
		# validated when the registry applies the selection, since packs cannot be unmounted.
		if not mount_protected and not _mounted_resource_packs.has(asset_folder): return pack
	if manifest.has("scenery"):
		var scatter := _read_scenery(manifest.scenery, asset_folder, protected)
		if scatter.is_empty():
			pack.valid = false
			pack.errors.append(TranslationServer.translate("Invalid scenery settings or missing self-contained GLB."))
		else: pack["scenery"] = scatter
	var settings: Variant = manifest.get("movement", {})
	if settings is Dictionary:
		for key in settings:
			var value: Variant = settings[key]
			if key not in MOVEMENT_KEYS or not (value is float or value is int) or not is_finite(float(value)) or float(value) < 0:
				pack.errors.append(String(TranslationServer.translate("Ignored invalid movement setting: %s")) % str(key))
			else: pack.movement[key] = float(value)
	else: pack.errors.append(TranslationServer.translate("movement must be an object of setting/value pairs."))
	var assets: Variant = manifest.get("assets", {})
	if not assets is Dictionary:
		pack.errors.append(TranslationServer.translate("assets must be an object of asset-ID/replacement pairs."))
		return pack
	for key in assets:
		var asset_id := canonical_id(str(key))
		var entry: Variant = assets[key]
		if entry is String: entry = {"file": entry}
		if not entry is Dictionary:
			pack.errors.append(String(TranslationServer.translate("Invalid asset entry: %s")) % str(key)); continue
		var model := asset_id in ["submarine.player","cockpit.first_person"] or asset_id.begins_with("model.") or asset_id in ["hud.tilt", "hud.equipment", "hud.map", "hud.weapon", "hud.shield"]
		if entry.has("variants"):
			if not model:
				pack.errors.append(String(TranslationServer.translate("Model variants are only supported on model assets: %s")) % str(key)); continue
			var parsed_variants := _read_model_variants(entry, asset_id, asset_folder, protected, pack, str(key))
			if parsed_variants.is_empty(): continue
			var primary: Dictionary = parsed_variants[0].duplicate(true)
			primary["variants"] = parsed_variants
			pack.assets[asset_id] = primary
			continue
		var relative := str(entry.get("file", "")).replace("\\", "/")
		var resolved := asset_folder.path_join(relative).simplify_path()
		if relative.is_empty() or relative.is_absolute_path() or not resolved.begins_with(asset_folder + "/"):
			pack.errors.append(String(TranslationServer.translate("Asset path must stay inside its mod folder: %s")) % str(key)); continue
		var extension := relative.get_extension().to_lower()
		if protected and (not str(key).begins_with("model.") or extension != "scn"):
			pack.errors.append(String(TranslationServer.translate("Protected assets must be preconverted model scenes: %s")) % str(key)); continue
		var texture := asset_id.begins_with("texture.")
		var audio := asset_id in ["audio.submarine.main_propeller", "audio.submarine.side_pods", "audio.submarine.pod_rotation", "audio.submarine.impact_hit1", "audio.submarine.impact_hit3", "audio.submarine.impact_creaking", "audio.docking.sequence", "audio.docking.doors", "audio.docking.door_stop", "audio.weapon.zapper", "audio.creature.death", "audio.object.mine.explosion"]
		var map := asset_id == "map.scen1"
		var terrain := asset_id == "terrain.scen1"
		var gameplay := asset_id in ["data.gameplay", "data.wildlife"]
		var ui := asset_id in ["ui.dock","ui.saves","ui.main","ui.controls"]
		var video := asset_id.begins_with("video.") and asset_id.trim_prefix("video.") in preload("res://fmv_library.gd").FILES
		if (not model and not texture and not audio and not map and not terrain and not gameplay and not ui and not video) or (model and extension not in (["scn"] if protected else ["glb", "dff"])) or (texture and extension not in ["png", "jpg", "jpeg", "webp", "bmp", "ras"]) or (audio and extension not in ["wav", "ogg", "mp3", "raw"]) or ((map or gameplay or ui) and extension != "json") or (terrain and extension != "oscterrain") or (video and extension != "ogv"):
			pack.errors.append(String(TranslationServer.translate("Unsupported asset ID or file type: %s")) % str(key)); continue
		if not FileAccess.file_exists(resolved):
			pack.errors.append(String(TranslationServer.translate("Missing asset file: %s")) % relative); continue
		var terrain_mipmaps: Variant = entry.get("terrain_mipmaps", false)
		if not terrain_mipmaps is bool or (entry.has("terrain_mipmaps") and not texture):
			pack.errors.append(String(TranslationServer.translate("terrain_mipmaps must be a boolean on a texture asset: %s")) % str(key)); continue
		var scale: Variant = entry.get("scale", 1.0)
		if not (scale is float or scale is int) or not is_finite(float(scale)) or float(scale) <= 0.0:
			pack.errors.append(String(TranslationServer.translate("Invalid model scale: %s")) % str(key)); continue
		var parts: Variant = entry.get("parts", {})
		if not parts is Dictionary: parts = {}
		var material_textures := {}
		var bindings: Variant = entry.get("material_textures", {})
		if bindings is Dictionary:
			for slot in bindings:
				var texture_id := canonical_id(str(bindings[slot]))
				if not str(slot).is_valid_int() or int(str(slot)) < 0 or not texture_id.begins_with("texture."):
					pack.errors.append(String(TranslationServer.translate("Ignored invalid material texture binding: %s")) % str(slot)); continue
				material_textures[str(slot)] = texture_id
		else: pack.errors.append(TranslationServer.translate("material_textures must map GLB material indices to texture IDs."))
		var axis := str(entry.get("forward_axis", "-Z" if extension in ["glb", "scn"] else "+Z"))
		if axis not in ["+Z", "-Z"]:
			pack.errors.append(String(TranslationServer.translate("forward_axis must be +Z or -Z: %s")) % str(key)); continue
		var trigger: Variant = entry.get("trigger_distance","")
		if trigger != "" and (not model or trigger != "model_radius"):
			pack.errors.append(String(TranslationServer.translate("Model trigger_distance must be model_radius: %s")) % str(key)); continue
		pack.assets[asset_id] = {"id": asset_id, "path": resolved, "relative": relative, "pack": pack.id, "name": pack.name, "scale": float(scale), "forward_axis": axis, "parts": parts.duplicate(), "material_textures": material_textures}
		if terrain_mipmaps: pack.assets[asset_id]["terrain_mipmaps"] = true
		if asset_id == "cockpit.first_person":
			var glass := {}
			var options: Variant = entry.get("glass",{})
			if options is Dictionary:
				for option in options:
					var value: Variant = options[option]
					if option in ["scratch_strength","reflection_strength","edge_tint","grime_strength","refraction_strength"] and (value is float or value is int) and is_finite(float(value)) and float(value) >= 0 and float(value) <= 2:
						glass[option] = float(value)
					else: pack.errors.append(String(TranslationServer.translate("Ignored invalid cockpit glass setting: %s")) % str(option))
			else: pack.errors.append(TranslationServer.translate("Cockpit glass settings must be an object."))
			pack.assets[asset_id]["glass"] = glass
		if trigger == "model_radius": pack.assets[asset_id].trigger_distance = trigger
	return pack

static func _read_model_variants(entry: Dictionary, asset_id: String, asset_folder: String, protected: bool, pack: Dictionary, key: String) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	var raw: Variant = entry.get("variants")
	if not raw is Array or raw.is_empty() or raw.size() > 64:
		pack.errors.append(String(TranslationServer.translate("Model variants must be a non-empty list of up to 64 entries: %s")) % key)
		return result
	var default_trigger: Variant = entry.get("trigger_distance", "")
	if default_trigger != "" and default_trigger != "model_radius":
		pack.errors.append(String(TranslationServer.translate("Model trigger_distance must be model_radius: %s")) % key)
		return result
	for item_raw in raw:
		var item: Variant = {"file": item_raw} if item_raw is String else item_raw
		if not item is Dictionary:
			pack.errors.append(String(TranslationServer.translate("Invalid model variant entry: %s")) % key); continue
		var relative := str(item.get("file", "")).replace("\\", "/")
		var resolved := asset_folder.path_join(relative).simplify_path()
		if relative.is_empty() or relative.is_absolute_path() or not resolved.begins_with(asset_folder + "/"):
			pack.errors.append(String(TranslationServer.translate("Asset path must stay inside its mod folder: %s")) % key); continue
		var extension := relative.get_extension().to_lower()
		if protected and (not key.begins_with("model.") or extension != "scn"):
			pack.errors.append(String(TranslationServer.translate("Protected assets must be preconverted model scenes: %s")) % key); continue
		if extension not in (["scn"] if protected else ["glb", "dff"]):
			pack.errors.append(String(TranslationServer.translate("Unsupported asset ID or file type: %s")) % key); continue
		if not FileAccess.file_exists(resolved):
			pack.errors.append(String(TranslationServer.translate("Missing asset file: %s")) % relative); continue
		var scale: Variant = item.get("scale", entry.get("scale", 1.0))
		if not (scale is float or scale is int) or not is_finite(float(scale)) or float(scale) <= 0.0:
			pack.errors.append(String(TranslationServer.translate("Invalid model scale: %s")) % key); continue
		var weight: Variant = item.get("weight", 1.0)
		if not (weight is float or weight is int) or not is_finite(float(weight)) or float(weight) <= 0.0:
			pack.errors.append(String(TranslationServer.translate("Invalid model variant weight: %s")) % key); continue
		var axis := str(item.get("forward_axis", entry.get("forward_axis", "-Z" if extension in ["glb", "scn"] else "+Z")))
		if axis not in ["+Z", "-Z"]:
			pack.errors.append(String(TranslationServer.translate("forward_axis must be +Z or -Z: %s")) % key); continue
		var parts: Variant = item.get("parts", entry.get("parts", {}))
		if not parts is Dictionary: parts = {}
		var material_textures := {}
		var bindings: Variant = item.get("material_textures", entry.get("material_textures", {}))
		if bindings is Dictionary:
			for slot in bindings:
				var texture_id := canonical_id(str(bindings[slot]))
				if not str(slot).is_valid_int() or int(str(slot)) < 0 or not texture_id.begins_with("texture."):
					pack.errors.append(String(TranslationServer.translate("Ignored invalid material texture binding: %s")) % str(slot)); continue
				material_textures[str(slot)] = texture_id
		var descriptor := {"id": asset_id, "path": resolved, "relative": relative, "pack": pack.id, "name": pack.name, "scale": float(scale), "weight": float(weight), "forward_axis": axis, "parts": parts.duplicate(), "material_textures": material_textures}
		var trigger: Variant = item.get("trigger_distance", default_trigger)
		if trigger == "model_radius": descriptor.trigger_distance = trigger
		result.append(descriptor)
	return result

static func _read_scenery(value: Variant, folder: String, protected: bool = false) -> Dictionary:
	if not value is Dictionary: return {}
	var relative := str(value.get("file", "")).replace("\\", "/")
	var path := folder.path_join(relative).simplify_path()
	if relative.is_absolute_path() or relative.get_extension().to_lower() != ("scn" if protected else "glb") or not path.begins_with(folder + "/") or not FileAccess.file_exists(path): return {}
	for entry in [["seed", 0, 2147483647], ["count", 1, MAX_SCENERY], ["patch_radius", 1.0, 32.0]]:
		var number: Variant = value.get(entry[0])
		if not (number is int or number is float) or not is_finite(float(number)) or float(number) < entry[1] or float(number) > entry[2]: return {}
	if float(value.count) != floorf(float(value.count)) or float(value.seed) != floorf(float(value.seed)): return {}
	var density: Variant = value.get("density",1.0)
	if not (density is int or density is float) or not is_finite(float(density)) or float(density) < 0.0 or float(density) > 1.0: return {}
	var models: Variant = value.get("models")
	if not models is Array or models.is_empty() or models.size() > 256: return {}
	var names := {}
	for model in models:
		if not model is Dictionary or not model.get("node") is String or str(model.node).is_empty() or names.has(model.node): return {}
		if model.has("sway") and not model.sway is bool: return {}
		if model.has("upright") and not model.upright is bool: return {}
		if model.has("ground_anchor"):
			if not model.ground_anchor is Array or model.ground_anchor.size() != 3: return {}
			for coordinate in model.ground_anchor:
				if not (coordinate is int or coordinate is float) or not is_finite(float(coordinate)) or absf(float(coordinate)) > 10000.0: return {}
		var clearance: Variant = model.get("ground_clearance", 0.0)
		if not (clearance is int or clearance is float) or not is_finite(float(clearance)) or float(clearance) < 0.0 or float(clearance) > 1.0: return {}
		names[model.node] = true
		for entry in [["size", 0.02, 8.0], ["weight", 0.001, 100.0]]:
			var number: Variant = model.get(entry[0])
			if not (number is int or number is float) or not is_finite(float(number)) or float(number) < entry[1] or float(number) > entry[2]: return {}
	var result: Dictionary = value.duplicate(true)
	result.path = path
	return result

static func scenery_packs() -> Array[Dictionary]:
	ensure()
	var result: Array[Dictionary] = []
	for pack in packs:
		if pack.valid and str(pack.id) in enabled and pack.has("scenery"): result.append(pack)
	return result

static func canonical_id(id: String) -> String:
	id = id.strip_edges().to_lower()
	if id == "audio.submarine.thrust": return "audio.submarine.pod_rotation"
	return "submarine.player" if id == "model.sub" else id

static func model_id(path: String) -> String:
	return canonical_id("model." + path.get_file().get_basename())

static func _rebuild() -> void:
	preload("res://asset_cache.gd").reset_session()
	layers.clear()
	movement.clear()
	moonlight_energy = 0.0
	conflicts.clear()
	runtime_warnings.clear()
	var movement_sources := {}
	for pack in packs:
		if not pack.valid or str(pack.id) not in enabled: continue
		if pack.has("moonlight_energy"): moonlight_energy = pack.moonlight_energy
		for id in pack.assets:
			if layers.has(id): conflicts.append(TranslationServer.translate("%s: %s overrides %s") % [id, pack.name, layers[id][-1].name])
			else: layers[id] = []
			layers[id].append(pack.assets[id])
		for key in pack.movement:
			if movement_sources.has(key): conflicts.append(TranslationServer.translate("Movement %s: %s overrides %s") % [key, pack.name, movement_sources[key]])
			movement[key] = pack.movement[key]
			movement_sources[key] = pack.name

static func candidates(id: String) -> Array:
	var result: Array = layers.get(canonical_id(id), []).duplicate()
	result.reverse()
	return result

static func model_variants(id: String) -> Array[Dictionary]:
	for candidate in candidates(id):
		var variants: Variant = candidate.get("variants", [])
		if variants is Array and not variants.is_empty():
			var result: Array[Dictionary] = []
			for item in variants:
				if item is Dictionary: result.append(item)
			if not result.is_empty(): return result
		return [candidate]
	return []

static func note(message: String) -> void:
	if message not in runtime_warnings: runtime_warnings.append(message)

static func apply(ids: Array[String], priorities: Array[String], persist: bool = true) -> Error:
	if persist:
		var directory_result := preload("res://player_storage.gd").ensure_parent(preference_path)
		if directory_result != OK: return directory_result
		var config := ConfigFile.new(); config.load(preference_path)
		config.set_value("mods", "enabled", ids)
		config.set_value("mods", "order", priorities)
		var result := config.save(preference_path)
		if result != OK: return result
	enabled = ids.duplicate()
	order = priorities.duplicate()
	refresh()
	return OK

static func active_ids() -> Array[String]:
	var result: Array[String] = []
	for pack in packs:
		if pack.valid and str(pack.id) in enabled: result.append(str(pack.id))
	return result

static func movement_profile() -> String:
	var ids := active_ids()
	if ids.is_empty(): return "user://submarine_tuning.cfg"
	return "user://movement-mod-%s.cfg" % JSON.stringify(ids).sha256_text().substr(0, 16)
