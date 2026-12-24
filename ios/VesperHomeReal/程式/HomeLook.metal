// 寫實房間的著色器：天空＋星星＋城市＋玻璃上的雨＋房間＋桌上的小營火＋藤蔓，全部在同一次繪圖裡完成
// 座標：x＝往右、y＝往窗外、z＝往上，原點是眼睛（公尺）
#include <metal_stdlib>
using namespace metal;

struct HomeU {
    float4 right;      // xyz、w＝水平視角一半的 tan
    float4 up;         // xyz、w＝垂直視角一半的 tan
    float4 fwd;        // xyz、w＝時間（秒）
    float4 light;      // x 檯燈、y 小營火、z 曝光倍率、w 顆粒的亂數
    float4 air;        // x 風（0～1）、y 雨、z 霧、w 玻璃有多濕（雨停後慢慢乾）
    float4 sky;        // x 星星透明度、y 雲量、z 閃電、w 目前畫布寬度÷1284
    float4 moon;       // xyz 方向、w 亮的比例（在地平線下＝-1）
    float4 sun;        // xyz 太陽方向（算月亮的陰影面）
    float4 venus;      // 金星（角色）在螢幕上的 x、y（-1～1）、z 說話音量、w 橘的程度
    float4 size;       // 畫布寬、高、1/寬、1/高
    float4 star0, star1, star2;   // 赤道座標 → 這裡的座標（三列）
    float4 dusk0, dusk1, dusk2;   // 剛天黑、快天亮時多出來的天光（上、中、地平線）；dusk0.w＝金星多亮
    float4 toy;        // 桌上的小營火：移動 x、y（1284 座標）、旋轉、離桌面多高
    float4 clock;      // 時、分四個數字的筆畫
    float4 temp;       // 溫度三個字的筆畫、w 冒號亮不亮
    float4 flame;      // x 火焰第幾張、y 火焰歪多少、z 火焰高度
};

struct HomeOut { float4 light [[color(0)]]; };
struct HomeVary { float4 pos [[position]]; float2 uv; float a; float3 tint; };
struct HomePoint { float4 pos [[position]]; float size [[point_size]]; float3 tint; };

constant float HOME_PI = 3.14159265;
constant float HOME_DEG = 57.2957795;
constant float HOME_FOCAL = 1813.0;                               // 正面那張的焦距（1284 寬的像素）
constant float HOME_COS = 0.99756405, HOME_SIN = 0.06975647;      // 往下 4 度

// ---- 小工具 ----
static float homeHash(float n) { return fract(sin(n * 12.9898) * 43758.5453); }
static float homeHash2(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }
static float homeNoise(float2 p) {
    float2 i = floor(p), f = p - i;
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(homeHash2(i), homeHash2(i + float2(1, 0)), f.x), mix(homeHash2(i + float2(0, 1)), homeHash2(i + float2(1, 1)), f.x), f.y);
}
static float homeFbm(float2 p) {
    float s = 0.0, a = 0.5;
    for (int i = 0; i < 4; i++) { s += a * homeNoise(p); p = p * 2.03 + float2(17.1, 9.2); a *= 0.5; }
    return s;
}
/// 圖檔裡存的是壓過的亮度，還原成真正的光
static float3 homeExpand(float3 y) { y = min(y, float3(0.985)); return y / ((1.0 - y) * 2.5); }
static float4 homeProject(float3 d, constant HomeU &u) {
    float x = dot(d, u.right.xyz), y = dot(d, u.up.xyz), w = dot(d, u.fwd.xyz);
    return float4(x / u.right.w, y / u.up.w, 0.5 * w, w);
}
static float3 homeRay(float2 ndc, constant HomeU &u) {
    return normalize(u.fwd.xyz + ndc.x * u.right.w * u.right.xyz + ndc.y * u.up.w * u.up.xyz);
}
/// 正面那張（往下 4 度）裡的像素 → 方向
static float3 homeFront(float2 px) {
    float x = (px.x - 642.0) / HOME_FOCAL, y = (1389.0 - px.y) / HOME_FOCAL;
    return float3(x, HOME_COS + y * HOME_SIN, -HOME_SIN + y * HOME_COS);
}
/// 方向 → 正面那張裡的像素；z＝在不在前面
static float3 homePixel(float3 d) {
    float w = d.y * HOME_COS - d.z * HOME_SIN, v = d.y * HOME_SIN + d.z * HOME_COS;
    if (w < 0.2) return float3(-9999.0, -9999.0, 0.0);
    return float3(642.0 + HOME_FOCAL * d.x / w, 1389.0 - HOME_FOCAL * v / w, 1.0);
}
/// x＝往右幾度、y＝仰角幾度
static float2 homeAngles(float3 d) { return float2(atan2(d.x, d.y), asin(clamp(d.z, -1.0, 1.0))) * HOME_DEG; }
static float2 homePanoUV(float2 a) { return float2(a.x / 360.0 + 0.5, (90.0 - a.y) / 150.0); }
/// 正面那張在這個像素佔多少（邊緣慢慢換成整圈的那張）
static float homeFrontWeight(float3 q) {
    float2 e = min(q.xy - float2(6.0), float2(1278.0, 2772.0) - q.xy);
    return q.z * smoothstep(0.0, 70.0, min(e.x, e.y));
}
/// 房間這一點是不是擋住了窗外
static float homeSolid(float3 d, float2 a, texture2d<float> pano, texture2d<float> front) {
    constexpr sampler ps(filter::linear, s_address::repeat, t_address::clamp_to_edge);
    constexpr sampler cs(filter::linear, address::clamp_to_edge);
    if (a.x < -36.0 || a.x > 70.0) return 1.0;
    float3 q = homePixel(d);
    float w = homeFrontWeight(q), s = 0.0;
    if (w < 1.0) s += (1.0 - w) * pano.sample(ps, homePanoUV(a), level(0.0)).a;
    if (w > 0.0) s += w * front.sample(cs, q.xy / float2(1284.0, 2778.0), level(0.0)).a;
    return s;
}
/// 天上的薄雲：越靠近地平線越密
static float homeClouds(float3 d, float cover, float t) {
    float z = max(d.z, 0.03) + 0.05;
    float2 p = float2(d.x * 1.7 + t * 0.004, d.y * 0.75 + t * 0.0012) / z + 40.0;
    float n = homeFbm(p) + 0.35 * homeFbm(p * 3.0 + 4.0) - 0.17;
    float th = mix(0.62, 0.20, cover);
    float el = max(asin(clamp(d.z, 0.0, 1.0)) * HOME_DEG - 3.0, 0.0);
    return smoothstep(th, th + 0.55, n) * mix(exp(-el / 26.0), 1.0, cover) * (0.55 + 0.45 * cover);
}

// ---- 玻璃上的雨：每顆水珠裡是上下顛倒的小小夜景；幾顆大的慢慢往下滑、留下一條水痕 ----
/// 水珠裡的一點 q（-1～1）→ xy＝看到的方向偏多少、z＝邊緣暗多少、w＝亮點
static float4 homeBead(float2 q, float seed) {
    float an = atan2(q.y, q.x), l = length(q) * (1.0 + 0.10 * sin(an * 2.0 + seed * 9.0) + 0.06 * sin(an * 3.0 + seed * 23.0));
    if (l > 1.0) return float4(0.0);
    float2 s = q - float2(-0.38, -0.30);
    return float4(q * (-0.55 - 0.45 * l * l), smoothstep(0.45, 1.0, l) * smoothstep(-0.9, 0.7, q.y + 0.3), exp(-dot(s, s) * 60.0));
}
static float4 homeDrop(float2 p, float cell, float keep, float seed) {
    float2 i = floor(p / cell), f = p / cell - i;
    float h = homeHash2(i + seed);
    if (h > keep) return float4(0.0);
    float2 c = float2(0.28 + 0.44 * homeHash2(i + seed + 3.7), 0.28 + 0.44 * homeHash2(i + seed + 8.1));
    float k = homeHash2(i + seed + 5.3), r = 0.07 + 0.19 * k * k;
    float2 q = (f - c) / r;
    if (abs(q.x) > 1.3 || abs(q.y) > 1.3) return float4(0.0);
    return homeBead(float2(q.x, q.y * 0.88), h * 7.0 + k);
}
static float4 homeGlass(float3 d, constant HomeU &u) {
    float wet = u.air.w;
    if (wet < 0.01 || d.y < 0.2) return float4(0.0);
    float2 p = float2(d.x, d.z) / d.y;                            // 玻璃上的位置（約 1 公尺遠）
    float4 g = homeDrop(p + 0.37, 0.030, 0.46 * wet, 21.0);
    if (g.x == 0.0 && g.y == 0.0) g = homeDrop(p, 0.013, 0.50 * wet, 1.0);
    // 往下滑的
    float col = floor(p.x / 0.045), h = homeHash(col + 0.37);
    if (h < 0.55 * wet) {
        float speed = 0.012 + 0.05 * homeHash(col + 4.1), span = 1.5;
        float t = u.fwd.w * speed + homeHash(col + 9.3) * span;
        float k = floor(t / span), y = 0.75 - (t - k * span) - 0.02 * sin(t * 9.0 + col);
        float x = (col + 0.3 + 0.4 * homeHash(col + k * 1.7)) * 0.045 + 0.0022 * sin(p.y * 60.0 + col * 5.0) + 0.0016 * sin(p.y * 23.0 + col);
        float2 q = float2(p.x - x, p.y - y) / float2(0.0044, 0.0060);
        float4 b = homeBead(float2(q.x * (1.0 + 0.25 * q.y), q.y), h);
        if (b.x != 0.0 || b.y != 0.0) return b;
        float trail = smoothstep(0.0030, 0.0012, abs(p.x - x)) * smoothstep(0.0, 0.006, p.y - y) * smoothstep(0.34, 0.02, p.y - y);
        if (trail > 0.0) g = float4(-0.45 * trail * (p.x - x) / 0.0030, 0.0, 0.25 * trail * smoothstep(0.0008, 0.0026, abs(p.x - x)), 0.0);
    }
    return g;
}
static float3 homeBend(float3 d, float4 g) { return normalize(d + float3(g.x, 0.0, g.y) * 0.24); }

vertex HomeVary homeFull(uint i [[vertex_id]]) {
    float2 p = float2(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0);
    HomeVary o; o.pos = float4(p, 0.0, 1.0); o.uv = p; o.a = 1.0; o.tint = float3(1.0);
    return o;
}

// ---- 天空 ----
fragment HomeOut homeSky(HomeVary in [[stage_in]], constant HomeU &u [[buffer(0)]], texture2d<float> pano [[texture(0)]], texture2d<float> front [[texture(1)]]) {
    HomeOut o; o.light = float4(0.0, 0.0, 0.0, 1.0);
    float3 d = homeRay(in.uv, u);
    if (homeSolid(d, homeAngles(d), pano, front) > 0.996) return o;      // 牆和窗框後面不用算
    d = homeBend(d, homeGlass(d, u));
    float el = asin(clamp(d.z, -1.0, 1.0)) * HOME_DEG, t = clamp(el / 40.0, 0.0, 1.0);
    float a = (1.0 - exp(-t * 7.0)) / 0.99908812, b = pow(clamp((t - 0.12) / 0.88, 0.0, 1.0), 0.8);
    const float3 top = float3(0.0058, 0.0100, 0.0240), mid = float3(0.0125, 0.0165, 0.0310), low = float3(0.0300, 0.0275, 0.0350);
    float3 c = low + (mid - low) * a + (top - mid) * b;
    c += mix(mix(u.dusk2.rgb, u.dusk1.rgb, smoothstep(0.0, 0.45, t)), u.dusk0.rgb, smoothstep(0.35, 1.0, t));
    float cloud = homeClouds(d, u.sky.y, u.fwd.w);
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
            float mare = 0.86 + 0.30 * homeFbm(p * 4.6 + 3.0) - 0.50 * smoothstep(0.42, 0.62, homeFbm(p * 1.5 + 11.0));
            float disc = smoothstep(1.03, 0.97, r) * (1.0 - 0.85 * cloud);
            c += float3(1.02, 0.98, 0.88) * mare * (l + 0.006) * disc;            // 暗的那一邊就是天空的顏色，只有一點點地球照過去的光
        }
    }
    // 雲被城市的燈照亮一點點；陰天整片都是
    c = c * (1.0 - (0.25 + 0.45 * u.sky.y) * cloud) + cloud * float3(0.0215, 0.0205, 0.0265) * (1.0 + 0.5 * u.sky.y);
    // 霧：越靠近地平線越濃
    c = mix(c, float3(0.040, 0.040, 0.050), clamp(u.air.z * 1.25 * exp(-max(el, 0.0) / 24.0), 0.0, 0.94));
    c += u.sky.z * float3(0.55, 0.60, 0.80) * (0.25 + 0.75 * cloud);
    o.light = float4(c, 1.0);
    return o;
}

// ---- 星星：每顆 [赤經, 赤緯, 星等, 色指數] ----
vertex HomePoint homeStarV(uint i [[vertex_id]], constant HomeU &u [[buffer(0)]], constant float4 *stars [[buffer(1)]]) {
    float4 s = stars[i];
    float ra = s.x / HOME_DEG, de = s.y / HOME_DEG;
    float3 e = float3(cos(de) * cos(ra), cos(de) * sin(ra), sin(de));
    float3 d = float3(dot(e, u.star0.xyz), dot(e, u.star1.xyz), dot(e, u.star2.xyz));
    HomePoint o;
    o.pos = homeProject(d, u);
    float air = 1.0 / max(0.08, d.z + 0.06);                 // 越靠近地平線越暗、越會閃
    float flux = pow(10.0, -0.4 * (s.z - 2.0)) * pow(0.80, min(air, 12.0) - 1.0);
    float ph = 6.28 * homeHash(float(i) + 0.5);
    float tw = 1.0 - 0.16 * min(air / 4.0, 1.0) * (0.5 + 0.5 * sin(u.fwd.w * (2.2 + ph * 0.5) + ph * 9.0));
    float k = max(u.sky.w, 0.5);
    o.size = clamp(4.4 * k * (1.0 + 0.10 * sqrt(max(flux, 0.0))), 2.6, 12.0);
    float3 cold = float3(0.70, 0.82, 1.0), mid = float3(1.0, 0.97, 0.92), warm = float3(1.0, 0.72, 0.46);
    float b = clamp(s.w, -0.3, 1.8);
    o.tint = (b < 0.5 ? mix(cold, mid, (b + 0.3) / 0.8) : mix(mid, warm, (b - 0.5) / 1.3)) * pow(max(flux, 0.0), 0.60) * 1.30 * tw * u.sky.x * (1.0 - 0.9 * min(1.0, u.air.z * 1.3)) * (1.0 - 0.85 * homeClouds(d, u.sky.y, u.fwd.w));
    if (d.z < 0.0 || d.y < 0.1 || flux < 0.0015) { o.pos = float4(2, 2, 2, 1); o.size = 1.0; }
    return o;
}
fragment HomeOut homeStarF(HomePoint in [[stage_in]], float2 p [[point_coord]]) {
    float2 q = p * 2.0 - 1.0;
    HomeOut o; o.light = float4(in.tint * exp(-dot(q, q) * 3.6) * smoothstep(1.0, 0.7, dot(q, q)), 0.0);
    return o;
}

// ---- 窗外的城市 ----
fragment HomeOut homeCity(HomeVary in [[stage_in]], constant HomeU &u [[buffer(0)]], texture2d<float> pano [[texture(0)]], texture2d<float> front [[texture(1)]],
                          texture2d<float> info [[texture(2)]], texture2d<float> city [[texture(3)]]) {
    constexpr sampler ps(filter::linear, s_address::repeat, t_address::clamp_to_edge);
    constexpr sampler zs(filter::linear, address::clamp_to_zero);
    HomeOut o; o.light = float4(0.0);
    float3 d = homeRay(in.uv, u);
    float2 a = homeAngles(d);
    if (homeSolid(d, a, pano, front) > 0.996) return o;
    float4 g = homeGlass(d, u);
    if (g.x != 0.0 || g.y != 0.0) { d = homeBend(d, g); a = homeAngles(d); }
    float t = u.fwd.w;
    // 樹：風吹得輕輕晃
    float tree = info.sample(ps, homePanoUV(a), level(0.0)).b, haze = 1.0 - 0.75 * tree;
    float gust = 0.5 + 0.5 * sin(t * 0.55 + a.x * 0.11) * sin(t * 0.31 + a.x * 0.05 + 1.3), am = tree * u.air.x * (0.35 + 0.9 * gust);
    float2 s = am * float2(0.075 * sin(t * 1.9 + a.x * 1.3 + a.y * 0.7) + 0.040 * sin(t * 3.7 + a.x * 4.1 - a.y * 2.9), 0.035 * sin(t * 2.6 + a.x * 2.7 + a.y * 3.1));
    a += s;
    float2 uv = float2((a.x + 34.0) / 102.0, (28.0 - a.y) / 68.0);
    float4 c;
    if (g.x != 0.0 || g.y != 0.0) {                              // 水珠裡縮得很小：多取幾點平均，不會一粒一粒
        const float2 e = float2(0.0034, 0.0051);
        c = (city.sample(zs, uv + e * float2(0.4, 1.0), level(0.0)) + city.sample(zs, uv + e * float2(-1.0, 0.4), level(0.0))
             + city.sample(zs, uv + e * float2(-0.4, -1.0), level(0.0)) + city.sample(zs, uv + e * float2(1.0, -0.4), level(0.0))) * 0.25;
    } else {
        c = city.sample(zs, uv, level(0.0));
    }
    c.rgb = homeExpand(c.rgb);
    // 陰天和雨：遠的灰一點；霧：越遠越白
    float gloom = 0.10 * max(0.0, u.sky.y - 0.5) + 0.22 * u.air.y;
    c.rgb = c.rgb * (1.0 - 0.6 * gloom * haze);
    float f = clamp(u.air.z * (0.55 + 0.45 * smoothstep(-22.0, 2.0, a.y)) + 0.7 * gloom, 0.0, 0.92) * haze * smoothstep(26.0, 4.0, a.y);
    c.rgb = c.rgb * (1.0 - f) + float3(0.040, 0.040, 0.050) * f; c.a = c.a * (1.0 - f) + f;
    c.rgb += u.sky.z * c.a * float3(0.045, 0.052, 0.075);
    // 水珠的邊緣暗一點、有一個檯燈的小亮點
    c.rgb *= 1.0 - 0.55 * g.z; c.a += (1.0 - c.a) * 0.55 * g.z;
    c.rgb += g.w * float3(0.30, 0.20, 0.11) * u.light.x;
    o.light = c;
    return o;
}

// ---- 雨絲（只在窗外） ----
vertex HomeVary homeRainV(uint i [[vertex_id]], uint n [[instance_id]], constant HomeU &u [[buffer(0)]]) {
    float id = float(n), t = u.fwd.w;
    float r = 2.2 + 11.0 * pow(homeHash(id + 0.3), 0.8), az = -0.62 + 1.85 * homeHash(id + 0.7);
    float v = 6.5 + 2.5 * homeHash(id + 0.9), span = 5.0 + r * 1.2, top = span * 0.62;
    float z = top - fmod(t * v + span * homeHash(id + 0.4), span);
    float3 slant = float3(-1.0 * u.air.x - 0.12, 0.0, -1.0);
    float3 p = float3(r * sin(az), r * cos(az), z) + float3(slant.x, 0.0, 0.0) * (top - z);
    float3 q = p + slant * 0.016 * v;
    HomeVary o; o.uv = float2(0.0); o.a = 0.0; o.tint = float3(0.060, 0.062, 0.074) + u.sky.z * float3(0.5, 0.55, 0.7);
    float4 pa = homeProject(p, u), pb = homeProject(q, u);
    if (pa.w < 0.1 || pb.w < 0.1 || homeHash(id + 0.55) > 0.25 + 0.75 * u.air.y) { o.pos = float4(2, 2, 2, 1); return o; }
    float2 sa = pa.xy / pa.w * u.size.xy * 0.5, sb = pb.xy / pb.w * u.size.xy * 0.5;
    float2 dir = sb - sa; float len = max(length(dir), 0.01);
    dir = dir / len;
    float wide = clamp(5.0 / r, 0.7, 2.0) * 1.5 * max(0.7, u.sky.w), e = (i & 1) ? 1.0 : 0.0, sd = (i >> 1) ? 1.0 : -1.0;
    float2 c = (e > 0.5 ? sb + dir * wide * 0.5 : sa - dir * wide * 0.5) + float2(-dir.y, dir.x) * sd * wide * 0.5;
    o.pos = float4(c / (u.size.xy * 0.5), 0.5, 1.0);
    o.uv = float2(sd, e * 2.0 - 1.0);
    o.a = smoothstep(0.02, 0.35, u.air.y) * clamp(6.0 / r, 0.35, 1.0);
    return o;
}
fragment HomeOut homeRainF(HomeVary in [[stage_in]]) {
    HomeOut o; o.light = float4(in.tint * exp(-in.uv.x * in.uv.x * 3.0) * smoothstep(1.0, 0.55, abs(in.uv.y)) * in.a, 0.0);
    return o;
}

// ---- 房間 ----
/// 閃電：窗外的白光掃進來，東西還是自己的顏色
static float3 homeBolt(float4 c, constant HomeU &u) {
    float l = dot(c.rgb, float3(0.30, 0.59, 0.11));
    return u.sky.z * (mix(float3(l), c.rgb, 0.55) * float3(0.70, 0.80, 1.00) + float3(0.0038, 0.0045, 0.0062) * c.a);
}
constant float4 HOME_DESK = float4(0.0, 1960.0, 1284.0, 740.0);    // 影子那張蓋住的範圍（正面那張的座標）
constant float3 HOME_GLOW = float3(0.0200, 0.0064, 0.0014);        // 小營火照在桌上的光
fragment HomeOut homeRoom(HomeVary in [[stage_in]], constant HomeU &u [[buffer(0)]], texture2d<float> pano [[texture(0)]], texture2d<float> front [[texture(1)]],
                          texture2d<float> info [[texture(2)]], texture2d<float> finfo [[texture(3)]], texture2d<float> shade [[texture(4)]]) {
    constexpr sampler ps(filter::linear, s_address::repeat, t_address::clamp_to_edge);
    constexpr sampler cs(filter::linear, address::clamp_to_edge);
    float3 d = homeRay(in.uv, u);
    float2 uv = homePanoUV(homeAngles(d));
    float3 q = homePixel(d);
    float w = homeFrontWeight(q);
    float4 c = float4(0.0), r = float4(0.0);
    if (w < 1.0) {
        c = pano.sample(ps, uv, level(0.0)); c.rgb = homeExpand(c.rgb);
        r = info.sample(ps, uv, level(0.0));
    }
    if (w > 0.0) {
        float2 v = q.xy / float2(1284.0, 2778.0);
        float4 g = front.sample(cs, v, level(0.0)); g.rgb = homeExpand(g.rgb);
        c = mix(c, g, w); r = mix(r, finfo.sample(cs, v, level(0.0)), w);
    }
    // 檯燈跟著她的聲音變亮、小營火一閃一閃：只有照得到的地方跟著變
    c.rgb *= 1.0 + r.r * (u.light.x - 1.0) + r.g * (u.light.y - 1.0);
    if (w > 0.0 && q.y > HOME_DESK.y && q.y < HOME_DESK.y + HOME_DESK.w) {
        float e = w * smoothstep(0.0, 50.0, q.y - HOME_DESK.y) * smoothstep(0.0, 50.0, HOME_DESK.y + HOME_DESK.w - q.y);
        // 小營火的影子（r）和照在桌上的光（g）：跟著它左右走，拿高了就淡掉
        float4 sh = shade.sample(cs, (q.xy - float2(u.toy.x, 0.0) - HOME_DESK.xy) / HOME_DESK.zw, level(0.0));
        c.rgb *= 1.0 - e * sh.x * exp(-u.toy.w / 70.0) * smoothstep(0.9, 0.2, abs(u.toy.z) * 0.6);
        c.rgb += e * sh.y * sh.y * HOME_GLOW * u.light.y * exp(-u.toy.w / 260.0);
    }
    c.rgb += homeBolt(c, u) * smoothstep(-0.2, 0.9, d.y);
    HomeOut o; o.light = c;
    return o;
}

// ---- 桌上的小營火 ----
constant float4 HOME_TOYS = float4(120.0, 2050.0, 1060.0, 450.0);  // 模型那張在正面那張裡的位置
/// rect＝這一個模型在正面那張裡的範圍
vertex HomeVary homeToyV(uint i [[vertex_id]], constant HomeU &u [[buffer(0)]], constant float4 &rect [[buffer(1)]], constant float4 &move [[buffer(2)]]) {
    float2 q = float2(i & 1, i >> 1), p = rect.xy + q * rect.zw, c = rect.xy + 0.5 * rect.zw;
    float cs = cos(move.z), sn = sin(move.z);
    float2 r = p - c;
    HomeVary o; o.pos = homeProject(homeFront(c + float2(r.x * cs - r.y * sn, r.x * sn + r.y * cs) + move.xy), u);
    o.uv = (p - HOME_TOYS.xy) / HOME_TOYS.zw; o.a = 1.0; o.tint = float3(1.0);
    return o;
}
fragment HomeOut homeToyF(HomeVary in [[stage_in]], constant HomeU &u [[buffer(0)]], texture2d<float> toys [[texture(0)]], texture2d<float> tinfo [[texture(1)]]) {
    constexpr sampler zs(filter::linear, address::clamp_to_zero);
    float4 c = toys.sample(zs, in.uv, level(0.0)), r = tinfo.sample(zs, in.uv, level(0.0));
    c.rgb = homeExpand(c.rgb) * (1.0 + r.r * (u.light.x - 1.0) + r.g * (u.light.y - 1.0));
    c.rgb += homeBolt(c, u);
    HomeOut o; o.light = c;
    return o;
}
/// 小營火的火：腳跟著模型走，火一直往上
vertex HomeVary homeFlameV(uint i [[vertex_id]], constant HomeU &u [[buffer(0)]], constant float4 &rect [[buffer(1)]]) {
    float2 q = float2(i & 1, i >> 1);
    float2 foot = float2(647.05, 2345.8) - (rect.xy + 0.5 * rect.zw);
    float cs = cos(u.toy.z), sn = sin(u.toy.z);
    foot = rect.xy + 0.5 * rect.zw + float2(foot.x * cs - foot.y * sn, foot.x * sn + foot.y * cs) + u.toy.xy;
    float h = 97.4 * u.flame.z;
    float2 p = foot + float2((q.x - 0.5) * 88.2 + u.flame.y * (1.0 - q.y) * h, (q.y * 1.0 - 0.965) * h);
    HomeVary o; o.pos = homeProject(homeFront(p), u); o.uv = q; o.a = 1.0; o.tint = float3(1.0);
    return o;
}
fragment HomeOut homeFlameF(HomeVary in [[stage_in]], constant HomeU &u [[buffer(0)]], texture2d_array<float> fire [[texture(0)]]) {
    constexpr sampler zs(filter::linear, address::clamp_to_zero);
    float k = floor(u.flame.x), f = u.flame.x - k;
    float4 a = fire.sample(zs, in.uv, uint(k), level(0.0)), b = fire.sample(zs, in.uv, uint(k + 1.0 > 121.5 ? 0.0 : k + 1.0), level(0.0));
    float4 c = float4(mix(homeExpand(a.rgb), homeExpand(b.rgb), f), mix(a.a, b.a, f));
    // 火尖沒有光的地方不要壓暗後面，不然會多一小塊黑影
    HomeOut o; o.light = float4(c.rgb * (0.50 + 0.18 * (u.light.y - 0.8)), min(c.a * 0.35, dot(c.rgb, float3(0.35, 0.50, 0.15))));
    return o;
}
// ---- 電子鐘的數字：跟模型一樣的七段字，時間和溫度是現在的 ----
static float homeSeg(float2 p, float2 a, float2 b, float t) {       // 兩頭尖的一段
    float2 d = b - a; float l = length(d); d = d / l;
    float2 q = p - a;
    float x = dot(q, d), y = abs(q.x * d.y - q.y * d.x), r = 0.5 * t;
    return max(y - r, max(y - (x - 0.1 * t), y - (l - 0.1 * t - x)) * 0.7071);
}
/// 一個字離筆畫多遠；mask 的 0～6 位元＝上、右上、右下、下、左下、左上、中間，7＝小圓圈（度）
static float homeDigit(float2 p, float h, float mask, float t) {
    int m = int(mask + 0.5);
    float w = 0.52 * h, r = 0.5 * t, s = 1e3;
    if (m & 1) s = min(s, homeSeg(p, float2(r, h - r), float2(w - r, h - r), t));
    if (m & 2) s = min(s, homeSeg(p, float2(w - r, 0.5 * h), float2(w - r, h - r), t));
    if (m & 4) s = min(s, homeSeg(p, float2(w - r, r), float2(w - r, 0.5 * h), t));
    if (m & 8) s = min(s, homeSeg(p, float2(r, r), float2(w - r, r), t));
    if (m & 16) s = min(s, homeSeg(p, float2(r, r), float2(r, 0.5 * h), t));
    if (m & 32) s = min(s, homeSeg(p, float2(r, 0.5 * h), float2(r, h - r), t));
    if (m & 64) s = min(s, homeSeg(p, float2(r, 0.5 * h), float2(w - r, 0.5 * h), t));
    if (m & 128) s = min(s, abs(length(p - float2(0.156 * h, 0.844 * h)) - 0.0975 * h) - 0.0325 * h);
    return s;
}
constant float2 HOME_CLOCK = float2(0.150, 0.056);                  // 鐘面多大（公尺）
vertex HomeVary homeClockV(uint i [[vertex_id]], constant HomeU &u [[buffer(0)]]) {
    float2 q = float2(i & 1, i >> 1) * HOME_CLOCK;
    // 鐘往後仰 7 度、朝左轉 3 度
    const float cx = 0.99256724, sx = -0.12169768, cz = 0.99862953, sz = -0.05233596;
    float3 l = float3(q.x, -0.0009, q.y), a = float3(l.x, l.y * cx - l.z * sx, l.y * sx + l.z * cx);
    float3 p = float3(a.x * cz - a.y * sz, a.x * sz + a.y * cz, a.z) + float3(-0.205, 0.908, 0.110 - 0.440);
    HomeVary o; o.pos = homeProject(p, u); o.uv = q; o.a = 1.0; o.tint = float3(1.0, 0.70, 0.40);
    return o;
}
fragment HomeOut homeClockF(HomeVary in [[stage_in]], constant HomeU &u [[buffer(0)]]) {
    float2 p = in.uv - float2(0.0155, 0.0150);
    p.x -= p.y * 0.10;                                              // 字微微往右斜
    const float h = 0.0260, t = 0.00338, step_ = 0.52 * 0.0260 + 0.0260 * 0.192, k = 0.0150;
    float s = homeDigit(p, h, u.clock.x, t);
    s = min(s, homeDigit(p - float2(step_, 0.0), h, u.clock.y, t));
    float x = 2.0 * step_;
    float dots = min(length(p - float2(x + 0.7 * t, 0.3 * h)), length(p - float2(x + 0.7 * t, 0.7 * h))) - 0.62 * t;
    x += 2.6 * t;
    s = min(s, homeDigit(p - float2(x, 0.0), h, u.clock.z, t));
    s = min(s, homeDigit(p - float2(x + step_, 0.0), h, u.clock.w, t));
    float2 q = in.uv - float2(0.1040, 0.0150);
    q.x -= q.y * 0.10;
    const float ks = 0.52 * 0.0150 + 0.0150 * 0.192, kt = 0.00195;
    float2 z = min(float2(homeDigit(q, k, u.temp.x, kt), homeDigit(q - float2(ks, 0.0), k, u.temp.y, kt)), float2(homeDigit(q - float2(2.0 * ks, 0.0), k, 128.0, kt), homeDigit(q - float2(2.0 * ks + 0.416 * k, 0.0), k, u.temp.z, kt)));
    float small = min(z.x, z.y);
    // 邊緣大約一個像素寬；旁邊一圈淡淡的光
    float e = 0.00042 / max(0.4, u.sky.w);
    float on = smoothstep(e, -e, s) + u.temp.w * smoothstep(e, -e, dots), lit = smoothstep(e, -e, small);
    float2 b = min(in.uv, HOME_CLOCK - in.uv);
    float halo = (0.050 * exp(-max(s, 0.0) * 420.0) + 0.022 * exp(-max(small, 0.0) * 420.0)) * smoothstep(0.0, 0.006, min(b.x, b.y));
    HomeOut o; o.light = float4(in.tint * (0.60 * on + 0.42 * lit + halo), 0.0);
    return o;
}

// ---- 窗邊的藤蔓：吊著的，越下面晃得越多，每條慢半拍 ----
fragment HomeOut homePlant(HomeVary in [[stage_in]], constant HomeU &u [[buffer(0)]], texture2d<float> plant [[texture(0)]]) {
    constexpr sampler zs(filter::linear, address::clamp_to_zero);
    HomeOut o; o.light = float4(0.0);
    float2 a = homeAngles(homeRay(in.uv, u));
    if (a.x < -64.0 || a.x > 6.0 || a.y < -5.5) return o;
    float t = u.fwd.w, dn = pow(clamp((46.0 - a.y) / 38.0, 0.0, 1.3), 1.25);
    float gust = 0.5 + 0.5 * sin(t * 0.55 - 0.9) * sin(t * 0.31 + 0.4), k = u.air.x * (0.30 + 0.75 * gust);
    float2 s = k * dn * float2(0.62 * sin(t * 1.25 + a.x * 0.16) + 0.22 * sin(t * 2.3 + a.x * 0.35 + a.y * 0.10), 0.10 * sin(t * 1.7 + a.x * 0.3));
    s += k * float2(0.06 * sin(t * 4.1 + a.x * 1.1 + a.y * 0.9), 0.05 * sin(t * 3.3 + a.y * 1.2));
    a += s;
    float4 c = plant.sample(zs, float2((a.x + 62.0) / 66.0, (76.0 - a.y) / 80.0), level(0.0));
    o.light = float4(homeExpand(c.rgb) * (1.0 + 0.93 * (u.light.x - 1.0) + u.sky.z * 1.5), c.a);
    return o;
}

/// 金星
vertex HomeVary homeOrbV(uint i [[vertex_id]], constant HomeU &u [[buffer(0)]]) {
    float2 q = float2((i & 1) ? 1.0 : -1.0, (i >> 1) ? 1.0 : -1.0);
    float R = 2.0 * (16.0 + 14.0 * u.venus.z) * (0.85 + 0.15 * sin(u.fwd.w * 1.7)) * u.size.x / 402.0;
    HomeVary o; o.pos = float4(u.venus.xy + q * R * 2.0 * u.size.zw, 0.5, 1.0); o.uv = q; o.a = R * 402.0 / u.size.x;
    o.tint = mix(float3(1.0), float3(1.0, 0.42, 0.12), 0.75 * u.venus.w);
    return o;
}
fragment HomeOut homeOrbF(HomeVary in [[stage_in]], constant HomeU &u [[buffer(0)]]) {
    float r = length(in.uv), pt = r * in.a;                       // pt＝離中心幾點
    float2 p = abs(in.uv) * in.a;
    float glow = (0.26 + 0.30 * u.venus.z) * pow(max(0.0, 1.0 - r), 2.2);
    float arm = 6.0 + 5.0 * u.venus.z;
    float rays = exp(-min(p.x, p.y) * 2.4) * smoothstep(arm, 0.0, max(p.x, p.y));
    float core = exp(-pt * pt * 0.22);
    HomeOut o; o.light = float4((in.tint * (glow + 0.55 * rays) + mix(in.tint, float3(1.0), 0.65) * core * 2.6) * u.dusk0.w / max(0.5, u.light.z), 0.0);
    return o;
}

// ---- 最後：像底片一樣把光變成顏色 ----
struct HomeFinal { float4 color [[color(1)]]; };
static float3 homeFilm(float3 x) {
    float3 v = max(float3(dot(x, float3(0.95, 0.04, 0.01)), dot(x, float3(0.045, 0.925, 0.03)), dot(x, float3(0.02, 0.10, 0.88))), float3(0.0)) * 0.78;
    v = clamp((v * (2.51 * v + 0.03)) / (v * (2.43 * v + 0.59) + 0.14), float3(0.0), float3(1.0));
    float l = dot(v, float3(0.2126, 0.7152, 0.0722));
    v = clamp(l + 1.06 * (v - l), float3(0.0), float3(1.0));
    return select(1.055 * pow(max(v, float3(1e-9)), float3(1.0 / 2.4)) - 0.055, 12.92 * v, v <= float3(0.0031308));
}
fragment HomeFinal homeFinish(HomeVary in [[stage_in]], float4 light [[color(0)]], constant HomeU &u [[buffer(0)]]) {
    float2 q = in.uv * 0.5;
    float r2 = (q.x * q.x * 0.55 + q.y * q.y) / 0.39;
    float3 o = homeFilm(light.rgb * u.light.z * (1.0 - 0.22 * pow(min(r2, 1.3), 1.5)));
    float g = homeHash2(floor(in.pos.xy) + u.light.w * 91.7) + homeHash2(floor(in.pos.xy) * 1.3 + u.light.w * 57.1) - 1.0;
    o += g * 0.017 * (0.35 + 1.1 * sqrt(o)) * (1.15 - o);
    HomeFinal f; f.color = float4(clamp(o, float3(0.0), float3(1.0)), 1.0);
    return f;
}
