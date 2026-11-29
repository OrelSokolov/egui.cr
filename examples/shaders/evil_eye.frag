// egui.cr evil eye — custom GPU fragment shader body.
//
// Ported from a Shadertoy ripple shader: concentric waves emanating
// from the center, rainbow palette cycling in time, the ripple
// thickness driving ALPHA (blended over the dark panel background —
// "AO is automatically calculated").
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
    // ── parallax bulge ──
    // The interior slowly expands and presses on the outer rings: a
    // barrel warp animated by a breathing "pressure" pulse. Near the
    // center the coordinates contract (features magnify — the inside
    // swells towards the viewer); towards the rim the warp fades to
    // identity, so the inner rings visually squeeze the edge rings.
    vec2 c = v_uv - 0.5;
    float r = length(c) * 2.0;
    float press = 0.5 + 0.5 * sin(u_time * 0.9); // slow pressure wave
    vec2 uv = 0.5 + c * (1.0 - 0.18 * press * (1.0 - r * r));

    // Distance to the center, normalized to the 0..1..edge circle
    float d = length(uv - 0.5) * 2.0;

    // Ripple phase: slower waves near the center, scrolling outward
    float t = d * d * 25.0 - u_time * 3.0;

    // Ripple thickness fades towards the rim
    d = (cos(t) * 0.5 + 0.5) * (1.0 - d);

    // Time-varying rainbow palette
    vec3 col = 0.5 + 0.5 * cos(t / 20.0 + uv.xyx + vec3(0.0, 2.0, 4.0));

    // Slight depth cue: the bulged center reads brighter/less transparent
    d *= 1.0 + 0.15 * press * (1.0 - r * r);

    frag_color = vec4(col, d);
}
