// egui.cr ripple — custom GPU fragment shader body, variant 2.
//
// The unmodified Shadertoy original (no parallax): plain concentric
// ripple waves, cycling rainbow palette, ripple thickness as alpha.
// Sits next to the parallax variant (evil_eye.frag); the demo's
// panel switches between the two.
//
// Rides on the fixed prelude (backend/sokol_shim.c, sh_csh_build_fs):
//   in vec2 v_uv;   uniform vec4 u_p0..u_p8;   out vec4 frag_color;
//   #define u_res  u_p0.xy     // quad pixel size (app-supplied)
//   #define u_time u_p0.z      // app-accumulated time (speed-scaled)
//
// Original:
//   void mainImage(out vec4 fragColor, in vec2 fragCoord) {
//     vec2 uv = fragCoord / iResolution.xy;
//     float d = length(uv - 0.5) * 2.0;
//     float t = d * d * 25.0 - iTime * 3.0;
//     d = (cos(t) * 0.5 + 0.5) * (1.0 - d);
//     vec3 col = 0.5 + 0.5 * cos(t / 20.0 + uv.xyx + vec3(0,2,4));
//     fragColor = vec4(col, d);
//   }

void main() {
    // v_uv is already 0..1 across the quad
    vec2 uv = v_uv;

    // Distance to the center, normalized to the 0..1..edge circle
    float d = length(uv - 0.5) * 2.0;

    // Ripple phase: slower waves near the center, scrolling outward
    float t = d * d * 25.0 - u_time * 3.0;

    // Ripple thickness fades towards the rim
    d = (cos(t) * 0.5 + 0.5) * (1.0 - d);

    // Time-varying rainbow palette
    vec3 col = 0.5 + 0.5 * cos(t / 20.0 + uv.xyx + vec3(0.0, 2.0, 4.0));

    frag_color = vec4(col, d);
}
