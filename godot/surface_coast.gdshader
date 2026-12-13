shader_type spatial;
render_mode cull_disabled;

uniform sampler2D cliff_texture : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D beach_texture : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool has_cliff_texture;
uniform bool has_beach_texture;
uniform float surface_height = 0.0;

varying vec3 world_point;
varying vec3 world_normal;

float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float value_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(hash21(i + vec2(0.0, 0.0)), hash21(i + vec2(1.0, 0.0)), u.x),
		mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), u.x),
		u.y
	);
}

vec3 sample_triplanar(sampler2D tex, vec3 p, vec3 weight) {
	return texture(tex, p.zy).rgb * weight.x
		+ texture(tex, p.xz).rgb * weight.y
		+ texture(tex, p.xy).rgb * weight.z;
}

void vertex() {
	world_point = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = MODEL_NORMAL_MATRIX * NORMAL;
}

void fragment() {
	vec3 n = normalize(world_normal);
	vec3 weight = pow(abs(n), vec3(4.0));
	weight /= max(weight.x + weight.y + weight.z, 0.001);

	float macro = value_noise(world_point.xz * 0.065) * 0.65
		+ value_noise(world_point.xz * 0.19 + vec2(7.3, -4.1)) * 0.35;

	vec3 rock = vec3(0.23, 0.30, 0.28);
	if (has_cliff_texture) {
		vec3 fine_rock = sample_triplanar(cliff_texture, world_point * vec3(0.24, 0.22, 0.24), weight);
		vec3 broad_rock = sample_triplanar(cliff_texture, world_point * vec3(0.075, 0.075, 0.075) + vec3(0.37, 0.19, 0.61), weight);
		rock = mix(fine_rock, broad_rock, 0.32);
		// Subtle warm/cool mineral variation across the rock pool rim
		rock *= mix(vec3(0.84, 0.87, 0.86), vec3(1.10, 1.06, 1.00), macro);
	}

	vec3 sand = vec3(0.56, 0.45, 0.31);
	if (has_beach_texture) {
		vec3 fine_sand = texture(beach_texture, world_point.xz * 0.28).rgb;
		vec3 broad_sand = texture(beach_texture, world_point.xz * 0.08 + vec2(0.41, 0.23)).rgb;
		sand = mix(mix(fine_sand, broad_sand, 0.3), sand, 0.24);
		sand *= mix(0.92, 1.06, macro);
	}

	float sand_mask = clamp(COLOR.r, 0.0, 1.0);
	vec3 base_albedo = mix(rock, sand, sand_mask);

	// Tidal wetness band near the rock-pool waterline
	float height_above_water = world_point.y - surface_height;
	float wet_limit = mix(1.55, 0.65, sand_mask) + (macro - 0.5) * 0.55;
	float wetness = 1.0 - smoothstep(-0.15, max(wet_limit, 0.25), height_above_water);
	base_albedo *= mix(1.0, mix(0.56, 0.70, sand_mask), wetness);

	// Slight sunlit dry-top brightening on upward-facing rock ledges
	float dry_ledge = smoothstep(0.45, 0.92, n.y) * (1.0 - wetness) * (1.0 - sand_mask);
	base_albedo = mix(base_albedo, base_albedo * vec3(1.08, 1.07, 1.02), dry_ledge * 0.45);

	ALBEDO = base_albedo;
	ROUGHNESS = mix(0.96, mix(0.38, 0.62, sand_mask), wetness);
	SPECULAR = mix(0.14, 0.42, wetness);
}
