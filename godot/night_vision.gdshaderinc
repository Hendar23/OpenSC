vec3 night_vision_input(vec3 color, bool linear_color) {
	if (!linear_color) {
		return color;
	}
	color = clamp(color, vec3(0.0), vec3(1.0));
	return mix(12.92 * color, 1.055 * pow(color, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), color));
}

vec3 night_vision_output(vec3 color, bool linear_color) {
	if (!linear_color) {
		return color;
	}
	return mix(color / 12.92, pow((color + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), color));
}

float luminance(vec3 color) {
	return dot(color, vec3(0.2126, 0.7152, 0.0722));
}

float glare_sample(sampler2D scene_texture, vec2 uv, bool linear_color) {
	vec3 color = texture(scene_texture, uv).rgb;
	return clamp(luminance(night_vision_input(color, linear_color)), 0.0, 1.0);
}

float sensor_grain(vec2 cell, float time) {
	vec2 seed = cell + floor(time * 24.0) * vec2(13.0, 41.0);
	vec3 hash = fract(seed.xyx * 0.1031);
	hash += dot(hash, hash.yzx + 33.33);
	return fract((hash.x + hash.y) * hash.z) - 0.5;
}

vec3 intensify(sampler2D scene_texture, vec3 scene, vec2 sample_uv, vec2 screen_uv, vec2 pixel_size,
		float sample_scale, float daylight, float time, bool linear_color) {
	float light = max(0.0, luminance(night_vision_input(scene, linear_color)));
	vec2 glare_offset = pixel_size / pixel_size.y * 0.009 * sample_scale;
	// Average the surroundings so a point highlight cannot create four offset copies.
	float nearby = 0.25 * (
		glare_sample(scene_texture, sample_uv + vec2(glare_offset.x, 0.0), linear_color) +
		glare_sample(scene_texture, sample_uv - vec2(glare_offset.x, 0.0), linear_color) +
		glare_sample(scene_texture, sample_uv + vec2(0.0, glare_offset.y), linear_color) +
		glare_sample(scene_texture, sample_uv - vec2(0.0, glare_offset.y), linear_color)
	);
	float glare = max(smoothstep(0.23, 0.55, light), 0.65 * smoothstep(0.40, 0.80, nearby));
	float gain = pow(1.0 - exp(-5.5 * light), 0.72);
	float grain_scale = max(1.0, 1.0 / (720.0 * pixel_size.y));
	float grain = sensor_grain(floor(screen_uv / (pixel_size * grain_scale)), time);
	float vignette = 1.0 - 0.26 * smoothstep(0.35, 0.70, length(screen_uv - 0.5));
	vec3 phosphor = vec3(0.19, 1.0, 0.31) * max(0.0, gain + 0.025 + grain * 0.14) * vignette;
	vec3 intensified = mix(phosphor, vec3(0.88, 1.0, 0.89), glare);
	float daylight_washout = daylight * (0.05 + 0.39 * smoothstep(0.10, 0.45, light));
	return night_vision_output(mix(intensified, vec3(1.0), daylight_washout), linear_color);
}
