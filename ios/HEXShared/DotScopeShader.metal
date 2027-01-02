#include <metal_stdlib>
using namespace metal;

// Draws the home-indicator return cue (`DotSwipeCueView`).
// Positions are in points from the view's center (x right, y down);
// colors are premultiplied display-sRGB written into a `.bgra8Unorm` layer.

struct DotScopeVaryings {
    float4 position [[position]];
    float2 uv;
};

struct DotSwipeCueUniforms {
    float4 metrics; // x: res.x, y: res.y, z: backingScale, w: pitch
    float4 grid;    // x: columns, y: rows, z: time, w: still
    float4 base;    // rgb: warm pearl base, w: opacity
    float4 core;    // rgb: warm pearl core, w: edgeFadePts
};

static_assert(sizeof(DotSwipeCueUniforms) == 64, "DotSwipeCueUniforms must match Swift layout");

static inline float ds_sstep(float edge0, float edge1, float x) {
    float t = clamp((x - edge0) / (edge1 - edge0), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

static inline float ds_coverage(float distance, float softness) {
    return ds_sstep(softness, -softness, distance);
}

static inline void ds_composite(thread float4 &destination, float3 color, float alpha_in) {
    float alpha = clamp(alpha_in, 0.0f, 1.0f);
    destination = float4(
        color * alpha + destination.rgb * (1.0f - alpha),
        alpha + destination.a * (1.0f - alpha)
    );
}

static inline float4 ds_dithered(float4 result_in, float2 position) {
    float4 result = result_in;
    if (result.a > 0.0f) {
        float2 pixel = floor(position);
        float n1 = fract(52.9829189f * fract(dot(pixel, float2(0.06711056f, 0.00583715f))));
        float n2 = fract(
            52.9829189f * fract(dot(pixel + float2(17.0f, 31.0f), float2(0.06711056f, 0.00583715f)))
        );
        float dither = ((n1 - n2) / 255.0f) * result.a;
        result = float4(clamp(result.rgb + float3(dither), float3(0.0f), float3(result.a)), result.a);
    }
    return result;
}

vertex DotScopeVaryings dot_scope_vertex(uint vertex_id [[vertex_id]]) {
    constexpr float2 positions[3] = {
        float2(-1.0f, -1.0f),
        float2( 3.0f, -1.0f),
        float2(-1.0f,  3.0f)
    };
    float2 p = positions[vertex_id];
    DotScopeVaryings out;
    out.position = float4(p, 0.0f, 1.0f);
    out.uv = float2(p.x * 0.5f + 0.5f, 0.5f - p.y * 0.5f);
    return out;
}

// ───────────────────── Directional Swipe Return Cue ─────────────────────
// Full-bottom-width Home-Indicator return cue: overlapping rightward waves
// (`k in {-1, 0, 1}`) combine a sub-pixel continuous warm-pearl silk ribbon
// along the 5 pt Home-Indicator spine with a 5-row fine micro-dot weave and
// raised-cosine corner fades so there is zero dot-stepping and zero wrap step.

inline float ds_rcos_ramp(float a, float b, float x) {
    float t = clamp((x - a) / max(b - a, 1e-4f), 0.0f, 1.0f);
    return 0.5f - 0.5f * cos(M_PI_F * t);
}

static inline float ds_softplus(float x) {
    return max(x, 0.0f) + log(1.0f + exp(-abs(x)));
}

static inline float ds_swipe_throw_raw(float z) {
    constexpr float u0 = 0.34f;
    constexpr float w_imp = 0.080f;
    constexpr float a_vel = 0.18f;
    constexpr float b_vel = 1.90f;
    constexpr float c_drag = 0.16f;
    float coast = max(z - 0.55f, 0.0f);
    return a_vel * z
        + b_vel * w_imp * ds_softplus((z - u0) / w_imp)
        - c_drag * pow(coast, 2.4f);
}

fragment float4 dot_swipe_cue_fragment(
    DotScopeVaryings in [[stage_in]],
    constant DotSwipeCueUniforms &u [[buffer(0)]]
) {
    float2 resolution = u.metrics.xy;
    float backing_scale = max(u.metrics.z, 1.0f);
    float pitch = max(u.metrics.w, 1.4f);
    int columns = int(u.grid.x + 0.5f);
    int rows = int(u.grid.y + 0.5f);
    float time = u.grid.z;
    bool still = u.grid.w > 0.5f;
    float opacity = clamp(u.base.w, 0.0f, 1.0f);
    if (opacity <= 0.001f) {
        return float4(0.0f);
    }

    float left_edge_fade = max(u.core.w, 36.0f);
    float right_edge_fade = left_edge_fade + 10.0f;
    constexpr float corner_inset = 6.0f;

    float2 position = in.uv * resolution;
    float2 point = (position - resolution * 0.5f) / backing_scale;
    float width = resolution.x / backing_scale;
    float half_width = width * 0.5f;
    float aa = 0.75f / backing_scale;

    float point_fade = ds_rcos_ramp(corner_inset, corner_inset + left_edge_fade, point.x + half_width)
        * ds_rcos_ramp(corner_inset, corner_inset + right_edge_fade, half_width - point.x);
    if (point_fade <= 0.0005f) {
        return float4(0.0f);
    }

    // 2.10x wave overlap (`duration / period = 2.60 / 1.24`): as the thrown streak accelerates off
    // the right half, the next warm bead is already calmly coalescing in the left cradle.
    constexpr float period = 1.24f;
    constexpr float duration = 2.60f;
    float cycle = time / period;
    float n0 = floor(cycle);

    float wave_heads[3] = { 0.0f, 0.0f, 0.0f };
    float wave_envs[3] = { 0.0f, 0.0f, 0.0f };
    float wave_vels[3] = { 0.0f, 0.0f, 0.0f };
    int wave_count = 0;

    float silk_core = 0.0f;
    float silk_halo = 0.0f;
    float y_norm = clamp(abs(point.y) / 5.5f, 0.0f, 1.6f);

    if (still) {
        float head_x = width * 0.14f;
        float env = 0.85f;
        float vel01 = 0.65f;
        wave_heads[0] = head_x;
        wave_envs[0] = env;
        wave_vels[0] = vel01;
        wave_count = 1;

        float bow_x = (y_norm * y_norm) * (3.5f + 9.5f * vel01);
        float dx = (head_x - bow_x) - point.x;
        float pos_dx = max(dx, 0.0f);
        float lead_g = exp(-0.5f * (dx * dx) / (13.0f * 13.0f));
        float tail_g = 0.64f * exp(-pos_dx / 68.0f) + 0.36f * exp(-pos_dx / 160.0f);
        float long_profile = (dx < 0.0f ? lead_g : tail_g) * env;
        float crest = (dx < 0.0f ? lead_g : exp(-pos_dx / 50.0f)) * env;
        float sigma_core_y = 1.48f + 0.72f * crest;
        float sigma_halo_y = 3.85f + 1.40f * crest;
        silk_core = long_profile * exp(-0.5f * (point.y * point.y) / (sigma_core_y * sigma_core_y));
        silk_halo = long_profile * exp(-0.5f * (point.y * point.y) / (sigma_halo_y * sigma_halo_y));
    } else {
        float raw0 = ds_swipe_throw_raw(0.0f);
        float inv_raw_span = 1.0f / max(ds_swipe_throw_raw(1.0f) - raw0, 1e-4f);
        float x_start = -half_width - 14.0f;
        float span = (half_width + 355.0f) - x_start;

        for (int k = -2; k <= 0; k++) {
            float u_wave = (cycle - (n0 + float(k))) * (period / duration);
            if (u_wave <= 0.0f || u_wave >= 1.0f) {
                continue;
            }
            float p = (ds_swipe_throw_raw(u_wave) - raw0) * inv_raw_span;
            float sig = 1.0f / (1.0f + exp(-(u_wave - 0.34f) / 0.080f));
            float coast = max(u_wave - 0.55f, 0.0f);
            float dp = (0.18f + 1.90f * sig - 0.16f * 2.4f * pow(coast, 1.4f)) * inv_raw_span;

            float head_x = x_start + span * p;
            float vx = span * dp / duration;
            float vel01 = clamp((vx - 75.0f) / 400.0f, 0.0f, 1.0f);

            float env = ds_rcos_ramp(0.0f, 0.24f, u_wave) * (1.0f - ds_rcos_ramp(0.74f, 1.0f, u_wave));
            if (env <= 0.0005f) {
                continue;
            }
            wave_heads[wave_count] = head_x;
            wave_envs[wave_count] = env;
            wave_vels[wave_count] = vel01;
            wave_count++;

            float bow_x = (y_norm * y_norm) * (3.5f + 9.5f * vel01);
            float dx = (head_x - bow_x) - point.x;
            float pos_dx = max(dx, 0.0f);
            float lead_sigma = 17.5f - 6.8f * vel01;
            float tail_near = 22.0f + 72.0f * vel01;
            float tail_far = 54.0f + 165.0f * vel01;

            float lead_g = exp(-0.5f * (dx * dx) / (lead_sigma * lead_sigma));
            float tail_g = 0.64f * exp(-pos_dx / tail_near) + 0.36f * exp(-pos_dx / tail_far);
            float long_profile = (dx < 0.0f ? lead_g : tail_g) * env;
            float crest = (dx < 0.0f ? lead_g : exp(-pos_dx / (24.0f + 42.0f * vel01))) * env;
            float sigma_core_y = (1.75f - 0.42f * vel01) + 0.72f * crest;
            float sigma_halo_y = 3.85f + 1.40f * crest;
            silk_core += long_profile * exp(-0.5f * (point.y * point.y) / (sigma_core_y * sigma_core_y));
            silk_halo += long_profile * exp(-0.5f * (point.y * point.y) / (sigma_halo_y * sigma_halo_y));
        }
    }

    silk_core = clamp(silk_core, 0.0f, 1.0f);
    silk_halo = clamp(silk_halo, 0.0f, 1.0f);

    float4 result = float4(0.0f);

    // Primary sub-pixel continuous 2D Home-Indicator silk ribbon & thrown aerodynamic wake (zero grid stepping).
    float rail = exp(-0.5f * (point.y * point.y) / (1.40f * 1.40f)) * 0.08f;
    float ribbon_alpha = clamp((rail + 0.25f * silk_halo + 0.64f * pow(max(silk_core, 1e-5f), 0.90f)) * point_fade, 0.0f, 1.0f);
    if (ribbon_alpha > 0.001f) {
        float3 ribbon_color = mix(u.base.rgb, u.core.rgb, 0.82f * silk_core);
        ds_composite(result, ribbon_color, ribbon_alpha);
    }

    // Delicate pearlescent micro-dot shimmer woven into the silk ribbon (~18% max alpha, wide 18pt envelope).
    float2 center_offset = float2(float(columns) - 1.0f, float(rows) - 1.0f) * 0.5f;
    int i0 = int(rint(point.x / pitch + center_offset.x));
    int j0 = int(rint(point.y / pitch + center_offset.y));
    float mid_row = (float(rows) - 1.0f) * 0.5f;

    for (int dj = -1; dj <= 1; dj++) {
        for (int di = -1; di <= 1; di++) {
            int i = i0 + di;
            int j = j0 + dj;
            if (i < 0 || j < 0 || i >= columns || j >= rows) {
                continue;
            }
            float2 center = (float2(float(i), float(j)) - center_offset) * pitch;
            float cmask = ds_rcos_ramp(corner_inset, corner_inset + left_edge_fade, center.x + half_width)
                * ds_rcos_ramp(corner_inset, corner_inset + right_edge_fade, half_width - center.x);
            if (cmask <= 0.001f) {
                continue;
            }

            float row_dist = abs(float(j) - mid_row);
            float row_norm = row_dist / max(mid_row, 1.0f);

            float dot_wave = 0.0f;
            float dot_fresh = 0.0f;
            for (int w = 0; w < wave_count; w++) {
                float vel01 = wave_vels[w];
                float bow_lag = (row_norm * row_norm) * (3.5f + 9.5f * vel01);
                float delta = (wave_heads[w] - bow_lag) - center.x;
                float pos_delta = max(delta, 0.0f);
                float env = wave_envs[w];
                float lead_s = 18.0f - 6.0f * vel01;
                float lead = exp(-0.5f * (delta * delta) / (lead_s * lead_s));
                float tail = 0.64f * exp(-pos_delta / (24.0f + 68.0f * vel01))
                    + 0.36f * exp(-pos_delta / (58.0f + 155.0f * vel01));
                float w_long = (delta < 0.0f ? lead : tail) * env;
                float crest_local = (delta < 0.0f ? lead : exp(-pos_delta / (26.0f + 40.0f * vel01))) * env;
                float sigma_y = 1.65f + 1.85f * crest_local;
                float v_atten = exp(-0.5f * (center.y * center.y) / (sigma_y * sigma_y));
                dot_wave += w_long * v_atten;
                float fresh_w = (delta < 0.0f ? lead : exp(-pos_delta / 26.0f)) * env;
                dot_fresh = max(dot_fresh, fresh_w);
            }

            float power = clamp(dot_wave, 1e-5f, 1.0f);
            float floor_alpha = 0.022f * exp(-2.2f * row_dist * row_dist);
            float alpha = (floor_alpha + (0.18f - floor_alpha) * pow(power, 0.90f)) * cmask;
            float dot_radius = (0.31f + 0.05f * pow(power, 0.8f)) * pitch;
            float from_center = length(point - center);
            float cov = ds_coverage(from_center - dot_radius, aa);
            if (cov <= 0.001f) {
                continue;
            }
            float3 color = mix(u.base.rgb, u.core.rgb, clamp(power * 0.92f * mix(0.50f, 1.0f, dot_fresh), 0.0f, 1.0f));
            ds_composite(result, color, alpha * cov);
        }
    }

    result *= opacity;
    return ds_dithered(result, position);
}
