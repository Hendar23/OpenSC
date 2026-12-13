shader_type spatial;
render_mode unshaded, cull_disabled, fog_disabled;

#include "res://surface_view.gdshaderinc"
uniform vec3 sun_direction;
uniform vec4 hull_contact;
uniform float contact_strength;
uniform vec2 hull_speed = vec2(0.0);
uniform int wake_count = 0;
uniform float wake_head_arc = 0.0;
uniform vec4 wake_bounds = vec4(1e6, 1e6, -1e6, -1e6);
uniform vec4 wake_pos_age[48];
uniform vec4 wake_meta[48];
uniform vec3 horizon = vec3(0.65, 0.79, 0.83);
uniform float haze_distance = 148.0;
uniform float daylight = 1.0;
uniform float surface_shine = 0.35;
uniform sampler2D ripple_normals : hint_normal, repeat_enable, filter_linear_mipmap;
varying vec3 world_position;

// Use the main game's wave and ripple functions with the surface
// physics clock so the rendered water follows the hull's buoyancy.
#define OSC_REPLAY_CLOCK
float visual_time() { return sea_time; }
#include "res://water_waves.gdshaderinc"

float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

vec2 hash22(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.xx + p3.yz) * p3.zy);
}

float vnoise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	float a = hash21(i);
	float b = hash21(i + vec2(1.0, 0.0));
	float c = hash21(i + vec2(0.0, 1.0));
	float d = hash21(i + vec2(1.0, 1.0));
	return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

float fbm3(vec2 p) {
	float v = 0.0;
	float a = 0.52;
	mat2 rot = mat2(vec2(0.8, 0.6), vec2(-0.6, 0.8));
	for (int i = 0; i < 3; i++) {
		v += a * vnoise(p);
		p = rot * p * 2.07 + vec2(13.7, 29.1);
		a *= 0.5;
	}
	return v;
}

// Organic cellular bubble-web: high along warped cell borders where sea foam gathers.
float worley_web(vec2 p) {
	vec2 n = floor(p);
	vec2 f = fract(p);
	float d1 = 8.0;
	float d2 = 8.0;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			vec2 g = vec2(float(x), float(y));
			vec2 o = hash22(n + g);
			vec2 r = g + o - f;
			float d = dot(r, r);
			if (d < d1) {
				d2 = d1;
				d1 = d;
			} else if (d < d2) {
				d2 = d;
			}
		}
	}
	float edge = sqrt(d2) - sqrt(d1);
	return 1.0 - smoothstep(0.0, 0.52, edge);
}

// Multi-scale frothy foam: x = macro turbulence, y = finely-warped lacy bubble foam.
vec2 sample_foam(vec2 p, float t) {
	vec2 drift = vec2(0.11, -0.08) * t;
	float macro = fbm3(p * 1.9 + drift);
	float mid_w = fbm3(p * 4.6 - drift * 1.2 + vec2(5.2, 11.4));
	vec2 warp = vec2(macro - 0.5, mid_w - 0.5);
	mat2 r45 = mat2(vec2(0.7071, 0.7071), vec2(-0.7071, 0.7071));
	float web_med = worley_web(p * 7.2 + warp * 0.75 + drift * 0.6);
	float web_fine = worley_web(r45 * p * 15.5 - warp * 0.55 - drift * 0.9);
	float froth = fbm3(r45 * p * 14.5 + warp * 1.2 + drift * 1.3);
	float lacy = clamp(web_med * 0.38 + web_fine * 0.30 + froth * 0.42, 0.0, 1.0);
	lacy = clamp(lacy * (0.40 + 0.88 * macro), 0.0, 1.0);
	return vec2(macro, lacy);
}

void evaluate_wake(
	vec2 p,
	float dist_to_eye,
	out vec2 wake_slope,
	out float wake_foam,
	out float wake_aeration
) {
	wake_slope = vec2(0.0);
	wake_foam = 0.0;
	wake_aeration = 0.0;

	if (dist_to_eye > 85.0) {
		return;
	}
	float far_fade = 1.0 - smoothstep(55.0, 85.0, dist_to_eye);

	// 1. Curved Kelvin V-wake, feathered diverging wavelets, transverse waves, and stern wash.
	if (wake_count >= 2
		&& p.x >= wake_bounds.x && p.x <= wake_bounds.z
		&& p.y >= wake_bounds.y && p.y <= wake_bounds.w) {

		int seg_count = min(wake_count - 1, 47);

		// Pass 1: find minimum squared distance to the trail polyline.
		float min_d2 = 1e9;
		for (int i = 0; i < 47; i++) {
			if (i >= seg_count) {
				break;
			}
			vec2 a = wake_pos_age[i].xy;
			vec2 ab = wake_pos_age[i + 1].xy - a;
			float len2 = dot(ab, ab);
			float t = len2 > 1e-5 ? clamp(dot(p - a, ab) / len2, 0.0, 1.0) : 0.0;
			vec2 diff = p - (a + ab * t);
			min_d2 = min(min_d2, dot(diff, diff));
		}

		if (min_d2 < 27.0) {
			// Pass 2: smooth softmax blend across nearby segments eliminates turn seams.
			float w_sum = 0.0;
			float best_dist = 0.0;
			float best_age = 0.0;
			float best_arc = 0.0;
			float best_speed = 0.0;
			float best_contact = 0.0;
			float best_idx = 0.0;
			vec2 best_closest = vec2(0.0);
			vec2 best_tangent = vec2(0.0);

			float min_d = sqrt(min_d2);
			float sharpness = mix(9.0, 4.5, smoothstep(0.3, 2.5, min_d));
			for (int i = 0; i < 47; i++) {
				if (i >= seg_count) {
					break;
				}
				vec4 pa = wake_pos_age[i];
				vec4 pb = wake_pos_age[i + 1];
				vec2 ab = pb.xy - pa.xy;
				float len2 = dot(ab, ab);
				float t = len2 > 1e-5 ? clamp(dot(p - pa.xy, ab) / len2, 0.0, 1.0) : 0.0;
				vec2 closest = pa.xy + ab * t;
				float d = length(p - closest);
				float delta_d = d - min_d;
				if (delta_d < 1.1) {
					float w = exp(-delta_d * sharpness);
					vec4 ma = wake_meta[i];
					vec4 mb = wake_meta[i + 1];
					w_sum += w;
					best_dist += w * d;
					best_closest += w * closest;
					best_age += w * mix(pa.z, pb.z, t);
					best_arc += w * mix(pa.w, pb.w, t);
					best_idx += w * (float(i) + t);
					best_speed += w * mix(ma.x, mb.x, t);
					best_contact += w * mix(ma.y, mb.y, t);
					if (len2 > 1e-5) {
						best_tangent += w * (ab / sqrt(len2));
					}
				}
			}

			float inv_w = 1.0 / max(w_sum, 1e-5);
			float dist = best_dist * inv_w;
			best_closest *= inv_w;
			best_age *= inv_w;
			best_arc *= inv_w;
			best_idx *= inv_w;
			best_speed *= inv_w;
			best_contact *= inv_w;
			float tang_len = length(best_tangent);
			best_tangent = tang_len > 1e-4 ? best_tangent / tang_len : vec2(0.0, 1.0);

			float s = max(0.0, wake_head_arc - best_arc);
			float tail_fade = smoothstep(float(seg_count), max(float(seg_count) - 7.0, 0.5), best_idx);
			float age_fade = exp(-best_age * 0.36) * smoothstep(6.8, 3.6, best_age) * tail_fade;
			float move_energy = smoothstep(0.06, 0.55, best_speed) * best_contact * age_fade * far_fade;

			if (dist < 5.2 && move_energy > 0.004) {
				vec2 to_p = p - best_closest;
				vec2 perp = length(to_p) > 1e-4 ? normalize(to_p) : vec2(-best_tangent.y, best_tangent.x);
				float perp_smooth = smoothstep(0.0, 0.14, dist);
				vec2 fdata = sample_foam(p, sea_time);
				float macro = fdata.x;
				float lacy = fdata.y;

				float s_bow = s + 0.42;
				// Classic ~19.5 deg Kelvin V-angle with organic turbulent edge warp.
				float edge_warp = (macro - 0.5) * (0.16 + s_bow * 0.055);
				float v_half = 0.28 + s_bow * 0.345 + best_age * 0.11;
				float arm_band = 0.24 + s_bow * 0.085 + best_age * 0.05;
				float dist_w = dist + edge_warp;
				float arm_offset = dist_w - v_half;
				float arm_env = exp(-pow(arm_offset / arm_band, 2.0));
				float tail_gate = smoothstep(0.0, 0.36, s_bow);

				// Outward-feathered Kelvin diverging echelon wavelets (3D normal ridges).
				float ech_phase = (dist - s_bow * 0.66) * 16.0 - sea_time * 3.2 + (macro - 0.5) * 1.5;
				float ech_wave = sin(ech_phase);
				float ech_deriv = cos(ech_phase);
				vec2 ech_dir = normalize(perp - best_tangent * 0.66);
				float primary_slope = (-arm_offset / max(arm_band * arm_band, 0.04)) * arm_env * 0.16;
				wake_slope += (perp * primary_slope + ech_dir * (ech_deriv * arm_env * 0.80)) * move_energy * tail_gate * perp_smooth;

				// Secondary inner diverging wave train.
				float inner_offset = dist_w - v_half * 0.68;
				float inner_env = exp(-pow(inner_offset / (arm_band * 0.95), 2.0)) * smoothstep(0.5, 1.8, s_bow);
				float inner_phase = (dist - s_bow * 0.74) * 18.0 - sea_time * 3.6 + (macro - 0.5) * 1.2;
				wake_slope += ech_dir * (cos(inner_phase) * inner_env * 0.42 * move_energy);

				// Curved transverse stern waves arching across the interior of the V.
				float inside_v = (1.0 - smoothstep(v_half * 0.65, v_half * 1.02, dist)) * smoothstep(0.3, 1.1, s_bow);
				float trans_phase = s_bow * 7.8 + pow(dist / max(v_half, 0.25), 2.0) * 1.8 - sea_time * 2.5;
				wake_slope += best_tangent * (cos(trans_phase) * inside_v * 0.34 * move_energy);

				// Delicate, frothy breaking crest foam on the brightest echelon crests.
				float arm_foam_decay = exp(-best_age * 0.48) * exp(-s_bow * 0.13);
				float arm_crest = arm_env * smoothstep(-0.10, 0.85, ech_wave) * tail_gate;
				float arm_erode = mix(0.42, 0.80, clamp(best_age / 3.8, 0.0, 1.0));
				float arm_foam = smoothstep(arm_erode, arm_erode + 0.28, lacy * arm_crest * 1.58) * arm_foam_decay;
				wake_foam = max(wake_foam, arm_foam * 0.74 * move_energy);
				wake_aeration = max(wake_aeration, arm_env * (0.35 + 0.30 * max(ech_wave, 0.0)) * arm_foam_decay * 0.48 * move_energy);

				// Turbulent stern propeller wash: boiling turquoise + fine lacy foam veins.
				float wash_w = 0.20 + s * 0.082 + best_age * 0.05;
				float wash_env = exp(-pow((dist + edge_warp * 0.65) / wash_w, 2.0)) * smoothstep(0.08, 0.44, s);
				float prop_core = exp(-s * 0.90) * exp(-pow(dist / 0.22, 2.0)) * smoothstep(0.06, 0.34, s);
				float wash_erode = mix(0.28, 0.78, clamp(best_age / 5.2, 0.0, 1.0));
				float wash_signal = lacy * (0.96 * wash_env + 0.56 * prop_core) + prop_core * 0.20;
				float wash_foam = smoothstep(wash_erode, wash_erode + 0.26, wash_signal);
				float lace_veins = smoothstep(wash_erode + 0.06, wash_erode + 0.26, lacy) * wash_env * 0.52;
				wake_foam = max(wake_foam, max(wash_foam * 0.82, lace_veins) * move_energy);
				wake_aeration = max(wake_aeration, (wash_env * 0.58 * (0.50 + 0.50 * macro) + prop_core * 0.42) * move_energy);

				// Churning fine normal turbulence inside the propeller wash.
				vec2 wash_turb = (texture(ripple_normals, p * 4.8 + best_tangent * sea_time * 0.55).xy * 2.0 - 1.0);
				wake_slope += wash_turb * (wash_env * 0.58 * move_energy);
			}
		}
	}

	// 2. Hull bow wave when moving, and gentle water-only bobbing ripples at rest.
	if (contact_strength > 0.01 && distance(p, hull_contact.xy) < 2.4) {
		vec2 relative = p - hull_contact.xy;
		vec2 forward = normalize(hull_contact.zw);
		vec2 across = vec2(forward.y, -forward.x);
		vec2 hull = vec2(dot(relative, across), dot(relative, forward));
		float radius = length(hull / vec2(0.38, 0.59));
		float fwd_move = smoothstep(0.08, 0.65, max(hull_speed.x, 0.0));
		float any_move = smoothstep(0.06, 0.55, hull_speed.y);

		// Soft bobbing water ripples radiating around the hull at rest (no white ring).
		float rest_weight = (1.0 - any_move * 0.85) * contact_strength;
		float rad_phase = (radius - 0.95) * 16.0 - sea_time * 3.8;
		float rad_env = exp(-3.6 * max(0.0, radius - 0.88)) * smoothstep(0.75, 1.02, radius);
		vec2 out_dir = length(relative) > 1e-4 ? normalize(relative) : forward;
		wake_slope += out_dir * (cos(rad_phase) * rad_env * 0.24 * rest_weight);

		// Crisp bow wave & curling frothy shoulder spray when cruising forward.
		if (fwd_move > 0.01) {
			vec2 fdata = sample_foam(p * 1.15, sea_time);
			float macro = fdata.x;
			float lacy = fdata.y;
			float bow_arc = length(vec2(hull.x / 0.40, (hull.y - 0.36) / 0.30));
			float bow_ring = exp(-pow((bow_arc - 0.96 + (macro - 0.5) * 0.14) / 0.20, 2.0)) * smoothstep(-0.04, 0.28, hull.y);
			vec2 bow_push = length(vec2(hull.x, max(hull.y - 0.24, 0.05))) > 1e-4
				? normalize(across * hull.x + forward * max(hull.y - 0.24, 0.05))
				: forward;
			wake_slope += bow_push * (bow_ring * 0.85 * fwd_move * contact_strength);
			float bow_foam = bow_ring * smoothstep(0.28, 0.68, lacy + bow_ring * 0.28) * 0.86 * fwd_move * contact_strength;
			wake_foam = max(wake_foam, bow_foam);
			wake_aeration = max(wake_aeration, bow_ring * 0.55 * fwd_move * contact_strength);
		}

		// Keep the wake clean directly under the solid forward hull interior.
		float hull_cutout = smoothstep(0.72, 0.94, radius);
		wake_foam *= mix(1.0, hull_cutout, smoothstep(-0.22, 0.15, hull.y));
		wake_aeration *= mix(1.0, hull_cutout, smoothstep(-0.22, 0.15, hull.y));
	}

	wake_foam = clamp(wake_foam, 0.0, 1.0);
	wake_aeration = clamp(wake_aeration, 0.0, 1.0);
}

void vertex() {
	vec3 world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	float lift = wave_sample(world.xz, swell_settings).x;
	if (surface_camera.w > 1.5 && uses_surface_camera(CAMERA_POSITION_WORLD)) {
		// Keep mesh crests from slicing through the floating cockpit view.
		// Cover the eye's whole grid cell, then blend back to the real swell.
		float near_eye = 1.0 - smoothstep(1.65, 2.75, distance(world.xz, surface_camera.xz));
		float ceiling = surface_camera.y - world.y - 0.035;
		lift = mix(lift, min(lift, ceiling), near_eye);
	}
	VERTEX.y += lift;
	world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	if (!is_above_water(CAMERA_POSITION_WORLD)) { discard; }
	float distance_to_eye = length(world_position - CAMERA_POSITION_WORLD);
	vec2 slope = wave_sample(world_position.xz, swell_settings).yz;
	// Keep the stock ripple scale over the larger flotation swells.
	vec2 detail = ripple_detail(ripple_normals, world_position.xz, distance_to_eye, vec4(0.04, 4.0, swell_settings.zw));

	vec2 wake_slope;
	float wake_foam;
	float wake_aeration;
	evaluate_wake(world_position.xz, distance_to_eye, wake_slope, wake_foam, wake_aeration);

	vec3 normal = water_normal(slope, detail + wake_slope * 0.72);
	vec3 surface_normal = normalize(mix(normal, vec3(0.0, 1.0, 0.0), smoothstep(26.0, 145.0, distance_to_eye)));
	vec3 view = normalize(CAMERA_POSITION_WORLD - world_position);
	vec3 ray = reflect(-view, surface_normal);
	float cosine = clamp(dot(view, surface_normal), 0.0, 1.0);
	float fresnel = 0.02 + 0.98 * pow(1.0 - cosine, 5.0);
	vec3 reflection = mix(horizon, vec3(0.14, 0.38, 0.63), sqrt(clamp(ray.y, 0.0, 1.0)));
	float glare = max(dot(ray, sun_direction), 0.0);
	float ripple_light = clamp(0.5 + detail.x * 0.9 + detail.y * 0.6 + (wake_slope.x * 0.4 + wake_slope.y * 0.4), 0.0, 1.0);
	vec3 deep_water = vec3(0.012, 0.092, 0.132) * mix(0.84, 1.14, ripple_light);
	// Subsurface aerated turquoise water under/around the white foam.
	deep_water = mix(deep_water, vec3(0.10, 0.42, 0.50), wake_aeration * 0.64);
	vec3 sea = mix(deep_water, reflection, fresnel * mix(0.88, 0.34, wake_foam));
	sea += vec3(1.55, 1.26, 0.85) * (0.23 * pow(glare, 15.0) + pow(glare, 145.0))
		* smoothstep(0.0, 0.12, cosine) * smoothstep(0.0, 0.18, sun_direction.y) * (surface_shine / 0.35)
		* (1.0 - wake_foam * 0.84);

	// Sunlit rough white foam on breaking crests, bow wave, and stern wash.
	float foam_sun = 0.76 + 0.24 * clamp(dot(surface_normal, sun_direction), 0.0, 1.0);
	vec3 foam_color = vec3(0.88, 0.94, 0.96) * foam_sun;
	sea = mix(sea, foam_color, wake_foam * 0.84);

	vec3 horizon_light = horizon + daylight * vec3(0.22, 0.16, 0.095) * pow(max(dot(-view, sun_direction), 0.0), 8.0);
	ALBEDO = mix(sea * mix(vec3(0.14, 0.20, 0.33), vec3(1.0), daylight), horizon_light,
		smoothstep(0.12, 1.0, distance_to_eye / haze_distance));
}
