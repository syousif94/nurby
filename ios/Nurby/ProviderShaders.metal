// The moving backdrops of the provider cards in Settings (`ProviderBackdrop` in ProviderCarousel.swift).
// SwiftUI colour effects: `position` is in points, `size` the card's size, `time` in seconds.
// (Same file in Traces and Nurby; keep the two in step.)
#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float vnoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

static float fbm(float2 p) {
    float v = 0.0;
    float a = 0.5;
    for (int i = 0; i < 5; i++) {
        v += a * vnoise(p);
        p = p * 2.02 + float2(17.0, 9.0);
        a *= 0.5;
    }
    return v;
}

// The app's own AI: an aurora in the app's two colours, with a few stars that twinkle.
[[ stitchable ]] half4 providerAurora(float2 position, half4 color, float2 size, float time, half4 tintA, half4 tintB) {
    float2 uv = position / size.y;
    float t = time * 0.12;
    float2 q = float2(fbm(uv * 1.6 + t), fbm(uv * 1.6 + float2(5.2, 1.3) - t));
    float n = fbm(uv * 2.0 + 2.5 * q + float2(0.0, t * 0.7));
    float3 a = float3(tintA.rgb);
    float3 b = float3(tintB.rgb);
    float3 c = mix(b * 0.5, a, smoothstep(0.25, 0.75, n));
    c += 0.30 * float3(0.6, 0.9, 1.0) * pow(smoothstep(0.5, 0.95, n + 0.25 * q.x), 2.0);

    float2 g = uv * 13.0;
    float2 cell = floor(g);
    float2 f = fract(g) - 0.5;
    float h = hash21(cell);
    float2 off = (float2(hash21(cell + 3.1), hash21(cell + 7.7)) - 0.5) * 0.6;
    float twinkle = pow(max(0.0, sin(time * (0.8 + h * 1.6) + h * 40.0)), 10.0);
    c += smoothstep(0.10, 0.0, length(f + off)) * twinkle * step(0.7, h);
    return half4(half3(c), 1.0) * color.a;
}

// OpenRouter: lanes that draw together through one point and fan out again, with pulses running along them.
[[ stitchable ]] half4 providerRoutes(float2 position, half4 color, float2 size, float time) {
    float2 uv = position / size;
    float aspect = size.x / size.y;
    float3 c = mix(float3(0.06, 0.05, 0.15), float3(0.15, 0.09, 0.33), uv.y);
    float pinch = exp(-pow((uv.x - 0.5) * 3.2, 2.0));
    for (int i = 0; i < 7; i++) {
        float fi = float(i);
        float y0 = (fi + 0.5) / 7.0;
        float y = mix(y0, 0.5 + (y0 - 0.5) * 0.12, pinch) + 0.010 * sin(uv.x * 9.0 + time * 0.6 + fi);
        float d = abs(uv.y - y) * size.y;
        float line = smoothstep(1.4, 0.0, d);
        float glow = exp(-d * 0.10);
        float phase = fract(time * (0.10 + 0.03 * fi) - uv.x * 1.2 + hash21(float2(fi, 3.0)));
        float comet = pow(1.0 - phase, 10.0) * smoothstep(0.0, 0.04, phase);
        float3 lane = mix(float3(0.50, 0.42, 1.0), float3(0.30, 0.88, 1.0), fi / 6.0);
        c += lane * (0.10 * line + comet * (line + 0.30 * glow * glow));
    }
    float2 m = (uv - 0.5) * float2(aspect, 1.0);
    c += float3(0.55, 0.48, 1.0) * 0.30 * exp(-length(m) * 7.0) * (0.8 + 0.2 * sin(time * 1.4));
    return half4(half3(c), 1.0) * color.a;
}

// Anthropic: warm clay with slow contour lines, like a relief map, and a little paper grain.
[[ stitchable ]] half4 providerClay(float2 position, half4 color, float2 size, float time) {
    float2 uv = position / size.y;
    float t = time * 0.05;
    float n = fbm(uv * 1.3 + float2(t, -t * 0.6)) + 0.5 * fbm(uv * 2.6 - t);
    float3 c = mix(float3(0.74, 0.36, 0.24), float3(0.92, 0.60, 0.40), smoothstep(0.35, 1.05, n));
    float band = abs(fract(n * 6.0) - 0.5);
    float edge = fwidth(n * 6.0) * 1.2 + 0.004;
    c += float3(1.0, 0.93, 0.82) * 0.22 * smoothstep(edge, 0.0, band);
    c += (hash21(position) - 0.5) * 0.035;
    return half4(half3(c), 1.0) * color.a;
}

// OpenAI: three slow rings that fold over each other on deep green, with ripples running out.
[[ stitchable ]] half4 providerBloom(float2 position, half4 color, float2 size, float time) {
    float2 p = (position - float2(0.70 * size.x, 0.46 * size.y)) / size.y;
    float r = length(p);
    float a = atan2(p.y, p.x);
    float3 c = mix(float3(0.04, 0.22, 0.17), float3(0.01, 0.06, 0.05), smoothstep(0.0, 1.1, r));
    float3 ink = float3(0.30, 0.92, 0.72);
    for (int k = 0; k < 3; k++) {
        float fk = float(k);
        float spin = (k == 1 ? -1.0 : 1.0) * time * 0.22;
        float R = 0.20 + 0.075 * fk + 0.045 * cos(3.0 * a + spin + fk * 2.094);
        float d = abs(r - R);
        c += ink * (0.85 * smoothstep(0.007, 0.0, d) + 0.22 * exp(-d * 28.0));
    }
    c += ink * 0.05 * sin(r * 55.0 - time * 1.4) * exp(-r * 2.6);
    return half4(half3(c), 1.0) * color.a;
}
