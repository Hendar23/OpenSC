shader_type canvas_item;
render_mode unshaded;
uniform sampler2D screen_texture : hint_screen_texture, repeat_disable, filter_nearest;
uniform float brightness = 1.0;
uniform float contrast = 1.0;
uniform bool night_vision = false;
uniform float night_vision_daylight = 0.0;

#include "res://night_vision.gdshaderinc"

void fragment() {
	vec4 scene = texture(screen_texture, SCREEN_UV);
	if (night_vision) {
		scene.rgb = intensify(screen_texture, scene.rgb, SCREEN_UV, SCREEN_UV, SCREEN_PIXEL_SIZE,
			1.0, night_vision_daylight, TIME, false);
	}
	vec3 adjusted = pow(max(scene.rgb, vec3(0.0)), vec3(1.0 / brightness));
	COLOR = vec4(max(mix(vec3(0.5), adjusted, contrast), vec3(0.0)), scene.a);
}
