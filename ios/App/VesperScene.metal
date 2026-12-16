// 主畫面的樹：隨風輕輕擺動（SwiftUI distortionEffect 用）
#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

[[ stitchable ]] float2 vesperSway(float2 position, float time, float amp) {
    // 越上面擺越多，樹根附近幾乎不動
    float lift = clamp(1.0 - position.y / 900.0, 0.15, 1.0);
    float gust = 0.6 + 0.4 * sin(time * 0.37 + position.x * 0.004);
    float dx = amp * lift * gust
             * sin(time * 1.6 + position.y * 0.08)
             * sin(time * 0.7 + position.x * 0.02);
    return position + float2(clamp(dx, -3.5, 3.5), 0.0);
}
