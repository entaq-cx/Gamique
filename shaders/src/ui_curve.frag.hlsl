// Gamique UI anti-aliased polyline / Bezier curve segment fragment shader.

struct PSInput {
    float4 clip_pos    : SV_Position;
    float2 screen_pos  : TEXCOORD0;
    float4 p0_p1       : TEXCOORD1;
    float4 clip_rect   : TEXCOORD2;
    float4 color_start : TEXCOORD3;
    float4 color_end   : TEXCOORD4;
    float4 params      : TEXCOORD5;
};

float4 main(PSInput input) : SV_Target0 {
    float2 p0 = input.p0_p1.xy;
    float2 p1 = input.p0_p1.zw;
    float2 pa = input.screen_pos - p0;
    float2 ba = p1 - p0;
    float ba_dot = dot(ba, ba);
    float h = (ba_dot > 1e-6) ? clamp(dot(pa, ba) / ba_dot, 0.0, 1.0) : 0.0;
    float dist = length(pa - ba * h);

    float half_t = max(input.params.x, 0.5) * 0.5;
    float aa = max(input.params.y, 0.75);
    float dash_period = input.params.z;
    float dash_phase = input.params.w;

    // Analytic clip rect check
    if (input.screen_pos.x < input.clip_rect.x || input.screen_pos.x > input.clip_rect.z ||
        input.screen_pos.y < input.clip_rect.y || input.screen_pos.y > input.clip_rect.w)
    {
        discard;
    }

    float cov = saturate(0.5 - (dist - half_t) / aa);

    if (dash_period > 0.5) {
        float seg_len = sqrt(max(ba_dot, 0.0));
        float s = h * seg_len + dash_phase;
        float frac_d = frac(s / dash_period);
        // Smooth 50% duty-cycle dash pattern
        float dash_edge = min(aa / dash_period, 0.15);
        float dash_cov = saturate((0.5 - abs(frac_d - 0.5) - 0.25) / max(dash_edge, 0.01) + 0.5);
        cov *= dash_cov;
    }

    if (cov <= 0.001) {
        discard;
    }

    float4 col = lerp(input.color_start, input.color_end, h);
    return float4(col.rgb, col.a * cov);
}
