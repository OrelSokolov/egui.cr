// egui.cr cosmic planet — custom GPU fragment shader body.
//
// A gas giant with Jupiter-like churning vortices, ray-traced /
// ray-marched per pixel:
//   surface    latitude bands sheared by domain-warped fbm (streaky
//              flow), cream/brown/rust palette, hue-shiftable
//   vortices   three drifting storms that genuinely ROTATE the sample
//              coordinates around their centers (Great-Red-Spot-style
//              ovals, reddened where the swirl is tight)
//   rim        analytic silhouette AA (closest-approach coverage +
//              fwidth) and a fresnel atmosphere glow
//   background round twinkling stars
//
// Rides on the fixed prelude (backend/sokol_shim.c, sh_csh_build_fs):
//   in vec2 v_uv;   uniform vec4 u_p0..u_p8;   out vec4 frag_color;
//   #define u_res  u_p0.xy     // quad pixel size (app-supplied)
//   #define u_time u_p0.z      // app-accumulated time (speed-scaled)
//
// App params (see examples/cosmic_planet.cr):
//   u_p1 = (turbulence, vortex strength, rim glow, planet hue)
//   u_p2 = (seed.x, seed.y, -, -)   // per-launch noise/starfield seed
// Editing this file and restarting the demo is the intended workflow.

// ── noise toolkit (iq-style value noise) ──
float hash21(vec2 p) {
    p = fract(p * vec2(234.34, 435.345));
    p += dot(p, p + 34.23);
    return fract(p.x * p.y);
}
float vnoise(vec2 p) {
    vec2 i = floor(p), f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + vec2(1.0, 0.0));
    float c = hash21(i + vec2(0.0, 1.0));
    float d = hash21(i + vec2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}
float fbm(vec2 p) {
    float v = 0.0, a = 0.5, s = 0.0;
    for (int i = 0; i < 4; i++) {
        v += vnoise(p) * a;
        s += a;
        p = p * 2.03 + vec2(11.3, -7.9);
        a *= 0.5;
    }
    return v / s;
}
float sstep(float e0, float e1, float x) {
    float t = clamp((x - e0) / (e1 - e0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

const float TAU = 6.2831853;
const float PI = 3.14159265;

// app params
#define turb    u_p1.x   // turbulence amount (streaks + band warp)
#define vortex  u_p1.y   // vortex swirl strength
#define rim     u_p1.z   // atmosphere rim glow
#define planet_h u_p1.w  // hue shift for the whole palette
// per-launch seed: shifts the noise fields AND the starfield, so
// no two runs start on the same pattern (the app rolls it once)
#define seedoff vec2(u_p2.x, u_p2.y)

// starfield (shared by the pure-miss pixels and the AA rim blend):
// one candidate per grid cell, offset to a random point inside the
// cell and shaded with a compact gaussian — round dots, not the
// square grid cells the naive hash version paints.
vec3 stars(vec2 sc, float t) {
    vec3 bg = vec3(0.004, 0.005, 0.012) +
              vec3(0.02, 0.01, 0.03) * exp(-dot(sc, sc) * 0.8);
    vec2 grid = sc * 90.0;
    vec2 cell = floor(grid);
    float h = hash21(cell + seedoff);
    if (h > 0.997) {
        vec2 off = (vec2(hash21(cell + 13.1), hash21(cell + 77.7))
                    - 0.5) * 0.6;
        float d = length(fract(grid) - 0.5 - off);
        float star = pow((h - 0.997) / 0.003, 2.0);
        star *= exp(-d * d * 32.0) * 3.0;
        star *= 0.6 + 0.4 * sin(t * 2.0 + h * 990.0);
        bg += vec3(star);
    }
    return bg;
}

void main() {
    float t = u_time;
    // centered coords, aspect-corrected: y up, x right
    vec2 sc = (v_uv - 0.5) * 2.0;
    sc.x *= u_res.x / u_res.y;
    float vig = 1.0 - 0.25 * dot(sc * vec2(1.0, 0.7),
                                  sc * vec2(1.0, 0.7));

    // camera (0,0,3) looking down -z, planet r=1 at origin
    vec3 ro = vec3(0.0, 0.0, 3.0);
    vec3 rd = normalize(vec3(sc * 0.55, -1.0));

    // sphere |o + t d|^2 = 1 → t² + 2bt + c
    float b = dot(ro, rd);
    float oo = dot(ro, ro);
    float disc_in = b * b - (oo - 1.0);
    float t_planet = disc_in > 0.0 ? -b - sqrt(disc_in) : 1e9;

    // silhouette AA: coverage from the ray's closest-approach
    // distance to the sphere center, smoothed over ~1 px (fwidth).
    float dmin = sqrt(max(oo - b * b, 0.0));
    float aaw = max(fwidth(dmin), 1e-4);
    float cov = 1.0 - smoothstep(1.0 - aaw, 1.0 + aaw, dmin);

    vec3 col;
    if (cov > 0.001) {
        // a rim ray that narrowly misses still gets shaded: its
        // normal is the direction of the closest-approach point
        vec3 n = disc_in > 0.0 ? normalize(ro + rd * t_planet)
                               : normalize(ro - rd * b);
        vec3 l = normalize(vec3(-0.45, 0.55, 0.70));
        float ndl = max(dot(n, l), 0.0);
        float ndv = max(dot(n, -rd), 0.0);
        float fres = pow(1.0 - ndv, 3.0);

        // the planet itself turns slowly
        float rot = t * 0.06;
        float ux = n.x * cos(rot) + n.z * sin(rot);
        float uz = -n.x * sin(rot) + n.z * cos(rot);
        float uy = n.y;

        // surface coords: longitude (wrapped) + scaled latitude
        float ang = atan(uz, ux);
        vec2 sp = vec2(ang, uy * 1.6);

        // ── drifting vortices: each storm ROTATES the sample
        // coordinates around its (moving) center — the swirl is
        // real advection, not a painted spiral
        vec2 w = sp;
        float storm = 0.0;
        for (int i = 0; i < 3; i++) {
            float fi = float(i);
            vec2 c = vec2(
                mod(fi * 2.4 + t * 0.05 * (1.0 + 0.4 * fi), TAU) - PI,
                (fi - 1.0) * 0.35 +
                    0.12 * sin(t * 0.10 + fi * 2.3));
            vec2 d = w - c;
            d.x = mod(d.x + PI, TAU) - PI; // wrap longitude
            float r2 = dot(d, d);
            float s = 2.4 * vortex * exp(-r2 / 0.07);
            float cs = cos(s), sn = sin(s);
            w = c + vec2(cs * d.x - sn * d.y, sn * d.x + cs * d.y);
            storm = max(storm, exp(-r2 / 0.055));
        }

        // ── streaky flow: low frequency along the longitude
        // (sampled via cos/sin — seam-free), high across the
        // latitude → Jupiter's sheared bands
        vec2 ca = vec2(cos(w.x), sin(w.x));
        float warp = fbm(ca * 1.2 + vec2(11.0, w.y * 2.5) + seedoff);
        float streak = fbm(ca * 1.1 +
                           vec2(warp * (1.0 + turb), w.y * 7.0) +
                           seedoff.yx);
        float band = sin(w.y * 7.0 + warp * (1.6 + 1.2 * turb) +
                         streak * (0.6 + 0.9 * turb));
        float v = band * 0.5 + 0.5;

        // Jupiter palette: cream zones, brown belts, rust streaks
        vec3 cream = vec3(0.83, 0.76, 0.62);
        vec3 brown = vec3(0.62, 0.44, 0.30);
        vec3 rust = vec3(0.72, 0.42, 0.26);
        vec3 base = mix(brown, cream, sstep(0.20, 0.80, v));
        base = mix(base, rust,
                   sstep(0.55, 0.95, streak) * 0.5 * turb);
        // storm ovals redden where the swirl is tight
        base = mix(base, vec3(0.70, 0.30, 0.18), storm * 0.75);

        // hue-shift the whole palette (planet_h): rotate rgb
        float hp = planet_h * TAU;
        base = base.bgr * (0.5 + 0.5 * cos(hp)) +
               base.rgb * (0.5 + 0.5 * cos(hp + 2.094)) +
               base.gbr * (0.5 + 0.5 * cos(hp + 4.188));

        // light + faint violet night side + matte highlight
        float lit = 0.08 + 0.92 * ndl;
        vec3 h = normalize(l + vec3(0.0, 0.0, 1.0));
        float spec = pow(max(dot(n, h), 0.0), 60.0) * 0.35;
        vec3 surf = base * lit +
                    vec3(0.05, 0.02, 0.10) * (1.0 - ndl) +
                    vec3(spec);
        // atmosphere rim
        surf += vec3(0.25, 0.55, 0.95) * fres * rim;
        col = mix(stars(sc, t), surf, cov);
    } else {
        // ── deep space + twinkling stars ──
        col = stars(sc, t);
    }

    frag_color = vec4(max(col, 0.0) * vig, 1.0);
}
