// 寫實營地的著色器：環景＋火焰＋樹枝搖動＋星星＋雨＋枝頭水滴，全部在同一次繪圖裡完成
// 座標：x＝往右、y＝往火堆的方向、z＝往上，原點是眼睛（公尺）
#include <metal_stdlib>
using namespace metal;

struct CampU {
    float4 right;      // xyz、w＝水平視角一半的 tan
    float4 up;         // xyz、w＝垂直視角一半的 tan
    float4 fwd;        // xyz、w＝時間（秒）
    float4 fire;       // x 火光強弱、y 火焰高度、z 火焰亮度、w 曝光倍率
    float4 air;        // x 風（0～1）、y 雨、z 霧、w 濕（0～1，雨停後慢慢乾）
    float4 sky;        // x 星星透明度、y 雲量、z 閃電、w 目前畫布寬度÷1284
    float4 moon;       // xyz 方向、w 亮的比例（在地平線下＝-1）
    float4 sun;        // xyz 太陽方向（算月亮的陰影面）、w 顆粒的亂數
    float4 venus;      // 金星（角色）在螢幕上的 x、y（-1～1）、z 說話音量、w 橘的程度
    float4 size;       // 畫布寬、高、1/寬、1/高
    float4 star0, star1, star2;   // 赤道座標 → 這裡的座標（三列）；star0.w＝一輪水滴幾秒
    float4 skyTop, skyMid, skyLow;
    float4 hand;       // 手的位移 x、y（1284 座標）、旋轉、透明度
    float4 mallow;     // x 目前階段、y 下一階段、z 混合、w 火焰的張數（目前第幾張）
    float4 fx;         // x 加柴後幾秒、y 火星量、z 水氣量、w 水滴時鐘
};

struct CampOut { float4 light [[color(0)]]; };
struct CampVary { float4 pos [[position]]; float2 uv; float a; float3 tint; };
struct CampPoint { float4 pos [[position]]; float size [[point_size]]; float3 tint; };

constant float CAMP_PI = 3.14159265;
constant float CAMP_FOCAL = 1813.0;            // 樣張鏡頭的焦距（1284 寬的像素）
constant float CAMP_COS = 0.97029573, CAMP_SIN = 0.24192190;   // 往下 14 度
constant float3 CAMP_FIRE = float3(0.0, 1.55, -0.85);          // 火堆中心，相對於眼睛

// ---- 小工具 ----
static float campHash(float n) { return fract(sin(n * 12.9898) * 43758.5453); }
static float campHash2(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }
static float campNoise(float2 p) {
    float2 i = floor(p), f = p - i;
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(campHash2(i), campHash2(i + float2(1, 0)), f.x), mix(campHash2(i + float2(0, 1)), campHash2(i + float2(1, 1)), f.x), f.y);
}
static float campFbm(float2 p) {
    float s = 0.0, a = 0.5;
    for (int i = 0; i < 4; i++) { s += a * campNoise(p); p = p * 2.03 + float2(17.1, 9.2); a *= 0.5; }
    return s;
}
/// 圖檔裡存的是壓過的亮度，還原成真正的光
static float3 campExpand(float3 y, float k) { y = min(y, float3(0.985)); return y / ((1.0 - y) * k); }
static float4 campProject(float3 d, constant CampU &u) {
    float x = dot(d, u.right.xyz), y = dot(d, u.up.xyz), w = dot(d, u.fwd.xyz);
    return float4(x / u.right.w, y / u.up.w, 0.5 * w, w);
}
static float3 campRay(float2 ndc, constant CampU &u) {
    return normalize(u.fwd.xyz + ndc.x * u.right.w * u.right.xyz + ndc.y * u.up.w * u.up.xyz);
}
/// 樣張鏡頭（正前方、往下 14 度）裡的像素 → 方向
static float3 campFront(float2 px) {
    float x = (px.x - 642.0) / CAMP_FOCAL, y = (1389.0 - px.y) / CAMP_FOCAL;
    return float3(x, CAMP_COS + y * CAMP_SIN, -CAMP_SIN + y * CAMP_COS);
}
static float campClouds(float3 d, float cover, float t) {
    if (cover < 0.02 || d.z < 0.02) return 0.0;
    float2 p = d.xy / (d.z + 0.12) * 1.1 + float2(t * 0.006, t * 0.0025);
    float n = campFbm(p) + 0.35 * campFbm(p * 3.1 + 4.0) - 0.17;
    float th = mix(0.72, 0.16, cover);
    return smoothstep(th, th + 0.28, n) * smoothstep(0.02, 0.15, d.z);
}
static float2 campPanoUV(float3 d) {
    return float2(atan2(d.x, d.y) / (2.0 * CAMP_PI) + 0.5, (0.5 * CAMP_PI - asin(clamp(d.z, -1.0, 1.0))) / (CAMP_PI * 150.0 / 180.0));
}
/// 樹枝這一刻偏了多少（弧度）：m＝遮罩（r 火光比例、g 能動多少、b 相位、a 遠近）
static float2 campSway(float4 m, constant CampU &u, float az) {
    float t = u.fwd.w, wind = u.air.x;
    float gust = 0.55 + 0.45 * sin(t * 0.31 + az * 1.3) * sin(t * 0.17 + 1.7 + az * 0.6);
    float amp = m.g * (0.007 + 0.020 * wind * (0.45 + 0.75 * gust));
    float ph = m.b * 6.2832, sp = 1.0 + 0.9 * wind;
    float x = sin(t * 1.05 * sp + ph) + 0.35 * sin(t * 2.3 * sp + ph * 2.1);
    float y = sin(t * 1.37 * sp + ph * 1.7 + 1.0) + 0.30 * sin(t * 3.1 * sp + ph);
    return float2(0.75 * x + 0.8 * wind * gust, 0.8 * y) * amp;
}

// ---- 天空 ----
vertex CampVary campFull(uint i [[vertex_id]]) {
    float2 p = float2(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0);
    CampVary o; o.pos = float4(p, 0.0, 1.0); o.uv = p; o.a = 1.0; o.tint = float3(1.0);
    return o;
}
fragment CampOut campSky(CampVary in [[stage_in]], constant CampU &u [[buffer(0)]]) {
    float3 d = campRay(in.uv, u);
    float h = clamp(d.z, 0.0, 1.0);
    float3 c = mix(u.skyLow.rgb, u.skyMid.rgb, smoothstep(0.0, 0.35, h));
    c = mix(c, u.skyTop.rgb, smoothstep(0.25, 1.0, h));
    float cloud = campClouds(d, u.sky.y, u.fwd.w);
    if (u.sky.x > 0.01) {
        // 銀河：真正的位置（銀河北極 赤經 192.86、赤緯 27.13；銀心 266.40、-28.94）
        float3 e = float3(dot(d, float3(u.star0.x, u.star1.x, u.star2.x)), dot(d, float3(u.star0.y, u.star1.y, u.star2.y)), dot(d, float3(u.star0.z, u.star1.z, u.star2.z)));
        const float3 np = float3(-0.86766, -0.19808, 0.45601), gc = float3(-0.05495, -0.87343, -0.48384);
        float b = dot(e, np), g = dot(e, gc), g2 = dot(e, cross(np, gc));
        float2 q = float2(atan2(g2, g) * 3.0, b * 9.0);
        float band = exp(-b * b * 34.0) * (0.55 + 0.75 * campFbm(q * 1.4)) * (0.55 + 0.75 * smoothstep(-0.6, 1.0, g));
        float dust = smoothstep(0.42, 0.72, campFbm(q * 1.1 + 7.0)) * exp(-b * b * 180.0);
        c += u.sky.x * band * (1.0 - 0.65 * dust) * float3(0.0105, 0.0112, 0.0140);
    }
    // 月亮：照真正的陰晴圓缺
    if (u.moon.w >= 0.0) {
        float m = dot(d, u.moon.xyz), R = 0.0070;
        float r = m > 0.0 ? length(d - u.moon.xyz) / R : 1e4;
        float lit = u.moon.w;
        c += float3(0.60, 0.72, 0.95) * lit * (0.020 * exp(-r * 0.10) + 0.10 * exp(-r * r * 0.05)) * (1.0 - 0.7 * cloud);
        if (r < 1.05) {
            float3 mx = normalize(cross(float3(0, 0, 1), u.moon.xyz)), my = cross(u.moon.xyz, mx);
            float2 p = float2(dot(d, mx), dot(d, my)) / R;
            float z = sqrt(max(0.0, 1.0 - dot(p, p)));
            float3 n = p.x * mx + p.y * my - z * u.moon.xyz;
            float l = smoothstep(-0.03, 0.12, dot(n, u.sun.xyz));
            float mare = 0.80 + 0.35 * campFbm(p * 2.2 + 3.0) - 0.30 * smoothstep(0.45, 0.65, campFbm(p * 1.5 + 11.0));
            float disc = smoothstep(1.03, 0.97, r) * (1.0 - 0.85 * cloud);
            c = mix(c, float3(1.45, 1.40, 1.28) * mare * (l + 0.012), disc);
        }
    }
    float3 cc = u.skyMid.rgb * 1.5 + float3(0.0035, 0.0036, 0.0042) + max(0.0, u.moon.w) * float3(0.010, 0.012, 0.016) * max(0.0, u.moon.z);
    c = mix(c, cc, 0.85 * cloud);
    c += u.sky.z * float3(0.55, 0.60, 0.80) * (0.25 + 0.75 * cloud);
    CampOut o; o.light = float4(c, 1.0);
    return o;
}

// ---- 星星：每顆 [赤經, 赤緯, 星等, 色指數] ----
vertex CampPoint campStarV(uint i [[vertex_id]], constant CampU &u [[buffer(0)]], constant float4 *stars [[buffer(1)]]) {
    float4 s = stars[i];
    float ra = s.x * CAMP_PI / 180.0, de = s.y * CAMP_PI / 180.0;
    float3 e = float3(cos(de) * cos(ra), cos(de) * sin(ra), sin(de));
    float3 d = float3(dot(e, u.star0.xyz), dot(e, u.star1.xyz), dot(e, u.star2.xyz));
    CampPoint o;
    o.pos = campProject(d, u);
    float k = u.sky.w;
    float flux = pow(10.0, -0.4 * (s.z - 2.0));             // 2 等星＝1
    float air = 1.0 / max(0.08, d.z + 0.06);                 // 越靠近地平線越暗、越會閃
    float tw = 1.0 + 0.16 * min(air, 6.0) / 3.0 * sin(u.fwd.w * (5.0 + 5.0 * campHash(float(i))) + 6.28 * campHash(float(i) + 0.5));
    flux *= pow(0.80, min(air, 12.0) - 1.0) * tw * u.sky.x * (1.0 - 0.95 * campClouds(d, u.sky.y, u.fwd.w));
    float big = clamp(2.3 + 1.7 * sqrt(sqrt(max(flux, 0.0))), 2.2, 8.0);
    o.size = big * max(k, 0.6);
    float3 cold = float3(0.70, 0.82, 1.0), mid = float3(1.0, 0.97, 0.92), warm = float3(1.0, 0.72, 0.46);
    float b = clamp(s.w, -0.3, 1.8);
    o.tint = (b < 0.5 ? mix(cold, mid, (b + 0.3) / 0.8) : mix(mid, warm, (b - 0.5) / 1.3)) * pow(max(flux, 0.0), 0.66) * 2.1 / (0.35 + 0.065 * big * big);
    if (d.z < -0.02 || flux < 0.002) { o.pos = float4(2, 2, 2, 1); o.size = 1.0; }
    return o;
}
fragment CampOut campStarF(CampPoint in [[stage_in]], float2 p [[point_coord]]) {
    float2 q = p * 2.0 - 1.0;
    CampOut o; o.light = float4(in.tint * exp(-dot(q, q) * 3.6) * smoothstep(1.0, 0.7, dot(q, q)), 0.0);
    return o;
}

// ---- 整圈的營地 ----
fragment CampOut campPano(CampVary in [[stage_in]], constant CampU &u [[buffer(0)]],
                          texture2d<float> pano [[texture(0)]], texture2d<float> front [[texture(1)]], texture2d<float> info [[texture(2)]]) {
    constexpr sampler ps(filter::linear, s_address::repeat, t_address::clamp_to_edge);
    constexpr sampler cs(filter::linear, address::clamp_to_edge);
    float3 d = campRay(in.uv, u);
    float2 uv = campPanoUV(d);
    float4 m = info.sample(ps, uv, level(0.0));
    float az = atan2(d.x, d.y);
    // 樹枝：往回找這一刻飄到這裡的是哪一點
    if (m.g > 0.004) {
        float2 s = campSway(m, u, az);
        float3 rx = normalize(float3(d.y, -d.x, 0.0) + float3(1e-5, 0, 0)), uy = cross(rx, d);
        d = normalize(d - s.x * rx - s.y * uy);
        uv = campPanoUV(d);
    }
    float4 c = pano.sample(ps, uv, level(0.0));
    c.rgb = campExpand(c.rgb, 2.5);
    // 正前方有一張更細的
    float3 f = float3(d.x, d.y * CAMP_COS - d.z * CAMP_SIN, d.y * CAMP_SIN + d.z * CAMP_COS);
    if (f.y > 0.2) {
        float2 q = float2(642.0 + CAMP_FOCAL * f.x / f.y, 1389.0 - CAMP_FOCAL * f.z / f.y);
        float2 e = min(q, float2(1284.0, 2778.0) - q);
        float w = smoothstep(0.0, 70.0, min(e.x, e.y));
        if (w > 0.0) {
            float4 g = front.sample(cs, q / float2(1284.0, 2778.0), level(0.0));
            g.rgb = campExpand(g.rgb, 2.5);
            c = mix(c, g, w);
        }
    }
    // 火光會閃：只有火照到的部分跟著變
    float t = u.fwd.w;
    float wob = 0.05 * sin(t * 7.3 + az * 3.0 + d.z * 5.0) * sin(t * 4.1 - az * 2.0);
    float level_ = max(0.0, u.fire.x + wob * u.fire.x);
    c.rgb *= 1.0 - m.r * (1.0 - level_);
    // 濕的地面、石頭：深一點，朝著火的方向多一點反光
    float ground = c.a * smoothstep(-0.02, -0.16, d.z) * u.air.w;
    if (ground > 0.01) {
        float l = dot(c.rgb, float3(0.3, 0.6, 0.1));
        c.rgb = mix(c.rgb, c.rgb * (0.62 + 1.1 * smoothstep(0.02, 0.6, l)), ground);
    }
    // 霧：越遠越白，靠近火的地方是暖的
    float3 fd = normalize(CAMP_FIRE);
    float near = exp(-(1.0 - dot(d, fd)) * 5.0);
    if (u.air.z > 0.01) {
        float dist = 1.0 / max(m.a, 0.02);
        float h = 1.0 - exp(-dist * 0.14 * u.air.z);
        h *= mix(smoothstep(0.55, 0.0, d.z), 1.0, c.a);
        float3 hc = float3(0.010, 0.013, 0.019) + near * float3(0.10, 0.042, 0.012) * u.fire.x;
        c.rgb = c.rgb * (1.0 - h) + hc * h; c.a = max(c.a, h);
    }
    c.rgb += u.sky.z * c.a * float3(0.045, 0.052, 0.075);
    // 鏡頭裡火的光暈
    float3 gd = normalize(CAMP_FIRE + float3(0.0, 0.0, 0.16));
    float r2 = 2.0 * (1.0 - dot(d, gd));
    c.rgb += u.fire.x * u.fire.z * float3(1.0, 0.36, 0.09) * (0.030 * exp(-r2 * 95.0) + 0.0085 * exp(-r2 * 11.0));
    CampOut o; o.light = c;
    return o;
}

// ---- 貼在正前方的圖層（火焰、手、棉花糖）：rect＝在 1284×2778 裡的位置 ----
vertex CampVary campLayerV(uint i [[vertex_id]], constant CampU &u [[buffer(0)]], constant float4 &rect [[buffer(1)]], constant float4 &move [[buffer(2)]]) {
    float2 q = float2(i & 1, i >> 1);
    float2 p = rect.xy + q * rect.zw;
    float2 pivot = float2(1284.0, 2300.0);                   // 手從右下角伸進來，繞著那裡轉
    float cs = cos(move.z), sn = sin(move.z);
    float2 r = p - pivot;
    p = pivot + float2(r.x * cs - r.y * sn, r.x * sn + r.y * cs) + move.xy;
    CampVary o; o.pos = campProject(campFront(p), u); o.uv = q; o.a = move.w; o.tint = float3(1.0);
    return o;
}
/// 火焰：木柴以下不動，木柴以上隨火的大小拉高或壓低
constant float CAMP_KNEE = 1800.0;
vertex CampVary campFlameV(uint i [[vertex_id]], constant CampU &u [[buffer(0)]], constant float4 &rect [[buffer(1)]]) {
    float2 q = float2(i & 1, i >> 1);
    float s = max(0.3, u.fire.y), top = CAMP_KNEE - (CAMP_KNEE - rect.y) * s;
    float y = mix(top, rect.y + rect.w, q.y);
    CampVary o; o.pos = campProject(campFront(float2(rect.x + q.x * rect.z, y)), u); o.uv = float2(q.x, y); o.a = 1.0; o.tint = float3(s);
    return o;
}
fragment CampOut campFlame(CampVary in [[stage_in]], constant CampU &u [[buffer(0)]], constant float4 &rect [[buffer(1)]], texture2d_array<float> fire [[texture(0)]]) {
    constexpr sampler cs(filter::linear, address::clamp_to_zero);
    float y = in.uv.y, a = max(0.0, CAMP_KNEE - y);
    if (a > 0.0) y = CAMP_KNEE - a / in.tint.x;
    float x = in.uv.x - u.air.x * (0.05 + 0.03 * sin(u.fwd.w * 1.3)) * pow(a / 520.0, 1.4);
    float3 c = campExpand(fire.sample(cs, float2(x, (y - rect.y) / rect.w), uint(u.mallow.w), level(0.0)).rgb, 1.2);
    CampOut o; o.light = float4(c * u.fire.z, 0.0);
    return o;
}
fragment CampOut campHand(CampVary in [[stage_in]], constant CampU &u [[buffer(0)]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler cs(filter::linear, address::clamp_to_zero);
    float4 c = tex.sample(cs, in.uv, level(0.0));
    CampOut o; o.light = float4(campExpand(c.rgb, 2.5) * (0.14 + 0.86 * u.fire.x), c.a) * in.a;
    return o;
}
fragment CampOut campMallow(CampVary in [[stage_in]], constant CampU &u [[buffer(0)]], texture2d_array<float> tex [[texture(0)]]) {
    constexpr sampler cs(filter::linear, address::clamp_to_zero);
    float4 a = tex.sample(cs, in.uv, uint(u.mallow.x), level(0.0)), b = tex.sample(cs, in.uv, uint(u.mallow.y), level(0.0));
    a.rgb = campExpand(a.rgb, 2.5); b.rgb = campExpand(b.rgb, 2.5);
    float4 c = mix(a, b, u.mallow.z);
    CampOut o; o.light = float4(c.rgb * (0.10 + 0.90 * u.fire.x), c.a) * in.a;
    return o;
}

// ---- 一小段會發亮的線：火星、雨、水滴共用 ----
static CampVary campLine(uint i, float3 a, float3 b, float wide, float3 tint, float alpha, constant CampU &u) {
    CampVary o; o.a = alpha; o.tint = tint;
    float4 pa = campProject(a, u), pb = campProject(b, u);
    if (pa.w < 0.05 || pb.w < 0.05 || alpha <= 0.0) { o.pos = float4(2, 2, 2, 1); o.uv = float2(0.0); return o; }
    float2 sa = pa.xy / pa.w * u.size.xy * 0.5, sb = pb.xy / pb.w * u.size.xy * 0.5;
    float2 dir = sb - sa; float len = length(dir);
    dir = len > 0.01 ? dir / len : float2(0, 1);
    float2 n = float2(-dir.y, dir.x);
    float e = (i & 1) ? 1.0 : 0.0, s = (i >> 1) ? 1.0 : -1.0;
    float2 p = (e > 0.5 ? sb + dir * wide * 0.5 : sa - dir * wide * 0.5) + n * s * wide * 0.5;
    o.pos = float4(p / (u.size.xy * 0.5), 0.5, 1.0);
    o.uv = float2(s, e * 2.0 - 1.0);
    return o;
}
fragment CampOut campGlowF(CampVary in [[stage_in]]) {
    float g = exp(-in.uv.x * in.uv.x * 3.0) * smoothstep(1.0, 0.55, abs(in.uv.y));
    CampOut o; o.light = float4(in.tint * g * in.a, 0.0);
    return o;
}
/// 火星：往上飄、會彎；加柴的那一下噴一大把
vertex CampVary campSparkV(uint i [[vertex_id]], uint n [[instance_id]], constant CampU &u [[buffer(0)]]) {
    float id = float(n), t = u.fwd.w;
    float burst = step(40.0, id);                            // 40 號以後只在加柴時出現
    float life = 1.1 + 1.3 * campHash(id + 0.1);
    float k = burst > 0.5 ? u.fx.x / life - 0.12 * campHash(id + 7.0) : fract(t / life + campHash(id + 0.2));
    float cyc = burst > 0.5 ? floor(t) * 0.0 : floor(t / life + campHash(id + 0.2));
    float h1 = campHash(id * 1.7 + cyc * 3.1), h2 = campHash(id * 2.3 + cyc * 1.9), h3 = campHash(id * 3.7 + cyc * 5.3);
    float show = burst > 0.5 ? step(0.0, k) * step(k, 1.0) : step(h3, u.fx.y);
    float up = (0.55 + 0.75 * h2) * (burst > 0.5 ? 1.5 : 1.0);
    #define CAMP_SPARK(q) (CAMP_FIRE + float3((h1 - 0.5) * 0.22 + sin((q) * 5.0 + id) * 0.10 * (q) + (h3 - 0.5) * 0.9 * (q) * up + u.air.x * 0.9 * (q) * (q), (h3 - 0.5) * 0.18 + cos((q) * 4.0 + id * 2.0) * 0.09 * (q), 0.10 + up * life * ((q) * 1.15 - 0.35 * (q) * (q))))
    float kk = clamp(k, 0.0, 1.0);
    float3 a = CAMP_SPARK(max(0.0, kk - 0.018)), b = CAMP_SPARK(kk);
    float hot = (1.0 - kk) * (1.0 - 0.75 * u.air.y);
    float3 tint = mix(float3(1.6, 0.35, 0.05), float3(5.0, 2.2, 0.65), hot * hot) * (0.6 + 0.4 * sin(t * 19.0 + id));
    return campLine(i, a, b, (1.3 + 1.5 * h2) * max(0.7, u.sky.w), tint, show * hot * smoothstep(0.0, 0.08, kk), u);
}
/// 雨：眼睛四周一圈圈的雨絲，靠近火的會被照亮
vertex CampVary campRainV(uint i [[vertex_id]], uint n [[instance_id]], constant CampU &u [[buffer(0)]]) {
    float id = float(n), t = u.fwd.w;
    float r = 0.7 + 7.5 * pow(campHash(id + 0.3), 0.8), az = 6.2832 * campHash(id + 0.7);
    float v = 6.0 + 2.5 * campHash(id + 0.9), top = 5.0, span = 6.2;
    float z = top - fmod(t * v + span * campHash(id + 0.4), span);
    float3 slant = float3(1.2 * u.air.x, 0.35 * u.air.x, -1.0);
    float3 p = float3(r * sin(az), r * cos(az), z) + float3(slant.x, slant.y, 0.0) * (top - z) * 0.15;
    float len = 0.020 * v * (0.8 + 0.5 * u.air.y);
    float df = length(p - CAMP_FIRE - float3(0, 0, 0.3));
    float3 c = float3(0.036, 0.044, 0.058) + u.fire.x * float3(0.34, 0.140, 0.040) / (0.12 + df * df) * exp(-df * 0.22);
    c += u.sky.z * float3(0.5, 0.55, 0.7);
    float a = smoothstep(0.02, 0.35, u.air.y) * smoothstep(0.7, 1.3, r);
    return campLine(i, p, p + slant * len, clamp(1.9 / r, 0.55, 2.2) * 1.5 * max(0.7, u.sky.w), c, a * step(campHash(id + 0.55), 0.25 + 0.75 * u.air.y), u);
}
/// 枝頭的水滴：tips＝[方向 x, y, z（已乘上距離，公尺）, 能動多少]、相位在 more 裡
vertex CampVary campDripV(uint i [[vertex_id]], uint n [[instance_id]], constant CampU &u [[buffer(0)]], constant float4 *tips [[buffer(1)]], constant float4 *more [[buffer(2)]]) {
    float4 tip = tips[n / 2], q = more[n / 2];
    float ph = campHash(float(n) * 1.37 + 0.21), rate = 0.65 + 0.7 * campHash(float(n) + 0.63);
    float clock = u.fx.w * rate + ph, c = fract(clock), cyc = floor(clock);
    float T = max(1.5, u.star0.w / rate), hang = 1.0 - 1.15 / T;      // 最後 1.15 秒是往下掉
    float on = step(campHash(float(n) * 0.77 + 0.5 + cyc * 0.013), u.air.w * 1.15);
    float3 d = normalize(tip.xyz); float dist = length(tip.xyz);
    float2 s = campSway(float4(0.0, tip.w, q.x, 0.0), u, atan2(d.x, d.y));
    float3 rx = normalize(float3(d.y, -d.x, 0.0) + float3(1e-5, 0, 0)), uy = cross(rx, d);
    float3 p = tip.xyz + (s.x * rx + s.y * uy) * dist;
    // 水先在枝頭慢慢變大，之後掉下來
    float grow = clamp(c / hang, 0.0, 1.0), fall = max(0.0, c - hang) * T;
    float rad = 0.0021 * pow(grow, 0.6) + 0.0004;
    p.z -= rad + 0.0018 * smoothstep(0.86, 1.0, grow) * step(c, hang);
    p.x += u.air.x * 0.5 * fall * fall;
    float z1 = p.z - 4.9 * fall * fall, z0 = z1 + 9.8 * fall * 0.014;
    float ground = -1.05;
    float alpha = on * step(ground, z1);
    float df = length(float3(p.x, p.y, z1) - CAMP_FIRE);
    float back = 0.35 + 0.65 * smoothstep(-0.2, 0.8, dot(d, normalize(CAMP_FIRE)));
    float3 col = float3(0.05, 0.065, 0.09) + u.fire.x * float3(1.9, 0.78, 0.22) * back / (0.7 + df * df);
    float wide = clamp(2.0 * rad / dist * CAMP_FOCAL * u.sky.w * 1.7, 1.2, 9.0);
    return campLine(i, float3(p.x, p.y, max(z0, z1)), float3(p.x, p.y, z1), wide, col, alpha * (0.35 + 0.65 * grow), u);
}
fragment CampOut campDripF(CampVary in [[stage_in]]) {
    float r = length(in.uv * float2(1.0, 1.0));
    float body = smoothstep(1.0, 0.6, abs(in.uv.x)) * smoothstep(1.0, 0.7, abs(in.uv.y));
    float glint = exp(-dot(in.uv - float2(0.2, 0.35), in.uv - float2(0.2, 0.35)) * 7.0);
    float rim = smoothstep(0.35, 0.95, r);
    CampOut o; o.light = float4(in.tint * (0.25 + 0.5 * rim + 1.6 * glint) * body * in.a, 0.0);
    return o;
}
/// 煙和水氣：一團團往上飄
vertex CampVary campSmokeV(uint i [[vertex_id]], uint n [[instance_id]], constant CampU &u [[buffer(0)]]) {
    float id = float(n), t = u.fwd.w, life = 3.2 + 1.6 * campHash(id + 0.31);
    float k = fract(t / life + campHash(id + 0.77)), cyc = floor(t / life + campHash(id + 0.77));
    float3 p = CAMP_FIRE + float3((campHash(id + cyc * 1.3) - 0.5) * 0.35 + 0.12 * sin(t * 0.7 + id) * k + u.air.x * 1.4 * k * k, (campHash(id * 2.0 + cyc) - 0.5) * 0.25, 0.42 + 1.55 * k * (0.7 + 0.3 * u.fire.y));
    float s = 0.09 + 0.34 * k;
    float2 q = float2((i & 1) ? 1.0 : -1.0, (i >> 1) ? 1.0 : -1.0);
    float a = 1.57 * campHash(id + 0.11) + 0.25 * t * (campHash(id + 0.9) - 0.5);
    float2 w = float2(q.x * cos(a) - q.y * sin(a), q.x * sin(a) + q.y * cos(a));
    CampVary o; o.pos = campProject(p + s * (w.x * u.right.xyz + w.y * u.up.xyz), u); o.uv = q;
    o.a = smoothstep(0.0, 0.15, k) * (1.0 - k) * (0.05 + 0.55 * u.fx.z);
    o.tint = float3(id * 3.7, u.fire.x * exp(-k * 2.2), 0.0);
    return o;
}
fragment CampOut campSmokeF(CampVary in [[stage_in]], constant CampU &u [[buffer(0)]]) {
    float r = dot(in.uv, in.uv);
    if (r > 1.0) discard_fragment();
    float n = campFbm(in.uv * 1.6 + float2(in.tint.x, -u.fwd.w * 0.35));
    float a = in.a * (1.0 - r) * (1.0 - r) * smoothstep(0.25, 0.75, n);
    float3 c = float3(0.010, 0.012, 0.016) + in.tint.y * float3(0.20, 0.085, 0.028);
    CampOut o; o.light = float4(c * a, a * 0.8);
    return o;
}

/// 烤過頭：棉花糖上的一小撮火
fragment CampOut campLick(CampVary in [[stage_in]], constant CampU &u [[buffer(0)]], texture2d_array<float> fire [[texture(0)]]) {
    constexpr sampler cs(filter::linear, address::clamp_to_zero);
    float3 c = campExpand(fire.sample(cs, float2(0.22 + 0.56 * in.uv.x, 0.10 + 0.50 * in.uv.y), uint(u.mallow.w), level(0.0)).rgb, 1.2);
    float2 e = abs(in.uv * 2.0 - 1.0);
    CampOut o; o.light = float4(c * 0.75 * smoothstep(1.0, 0.45, e.x) * smoothstep(1.0, 0.55, e.y), 0.0);
    return o;
}
/// 金星
vertex CampVary campOrbV(uint i [[vertex_id]], constant CampU &u [[buffer(0)]]) {
    float2 q = float2((i & 1) ? 1.0 : -1.0, (i >> 1) ? 1.0 : -1.0);
    float R = 2.0 * (16.0 + 14.0 * u.venus.z) * (0.85 + 0.15 * sin(u.fwd.w * 1.7)) * u.size.x / 402.0;
    CampVary o; o.pos = float4(u.venus.xy + q * R * 2.0 * u.size.zw, 0.5, 1.0); o.uv = q; o.a = R * 402.0 / u.size.x;
    o.tint = mix(float3(1.0), float3(1.0, 0.42, 0.12), 0.75 * u.venus.w);
    return o;
}
fragment CampOut campOrbF(CampVary in [[stage_in]], constant CampU &u [[buffer(0)]]) {
    float r = length(in.uv), pt = r * in.a;                       // pt＝離中心幾點
    float2 p = abs(in.uv) * in.a;
    float glow = (0.26 + 0.30 * u.venus.z) * pow(max(0.0, 1.0 - r), 2.2);
    float arm = 6.0 + 5.0 * u.venus.z;
    float cross_ = exp(-min(p.x, p.y) * 2.4) * smoothstep(arm, 0.0, max(p.x, p.y));
    float core = exp(-pt * pt * 0.22);
    CampOut o; o.light = float4((in.tint * (glow + 0.55 * cross_) + mix(in.tint, float3(1.0), 0.65) * core * 2.6) / max(0.5, u.fire.w), 0.0);
    return o;
}

// ---- 最後：像底片一樣把光變成顏色 ----
struct CampFinal { float4 color [[color(1)]]; };
static float3 campFilm(float3 x) {
    float3 v = max(float3(dot(x, float3(0.95, 0.04, 0.01)), dot(x, float3(0.045, 0.925, 0.03)), dot(x, float3(0.02, 0.10, 0.88))), float3(0.0)) * 0.78;
    v = clamp((v * (2.51 * v + 0.03)) / (v * (2.43 * v + 0.59) + 0.14), float3(0.0), float3(1.0));
    float l = dot(v, float3(0.2126, 0.7152, 0.0722));
    v = clamp(l + 1.06 * (v - l), float3(0.0), float3(1.0));
    return select(1.055 * pow(max(v, float3(1e-9)), float3(1.0 / 2.4)) - 0.055, 12.92 * v, v <= float3(0.0031308));
}
fragment CampFinal campFinish(CampVary in [[stage_in]], float4 light [[color(0)]], constant CampU &u [[buffer(0)]]) {
    float2 q = in.uv * 0.5;
    float r2 = (q.x * q.x * 0.55 + q.y * q.y) / 0.39;
    float3 x = light.rgb * u.fire.w * (1.0 - 0.34 * pow(min(r2, 1.3), 1.5));
    float3 o = campFilm(x);
    float g = campHash2(floor(in.pos.xy) + u.sun.w * 91.7) + campHash2(floor(in.pos.xy) * 1.3 + u.sun.w * 57.1) - 1.0;
    o += g * 0.020 * (0.35 + 1.1 * sqrt(o)) * (1.15 - o);
    CampFinal f; f.color = float4(clamp(o, float3(0.0), float3(1.0)), 1.0);
    return f;
}
