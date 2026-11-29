#version 460 core
#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform vec2 uOrigin;
uniform vec2 uWallSize;
uniform float uRadius;
uniform float uTime;
uniform vec4 uTint;
uniform float uBright;
uniform float uFlowAngle;
uniform vec2 uSharpSize;
uniform vec2 uBlurSize;

uniform sampler2D uBlurred;
uniform sampler2D uSharp;

out vec4 fragColor;

float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec4 bilinearBounds(vec2 uv, vec2 texSize) {
  vec2 safeTex = max(texSize, vec2(1.0));
  vec2 inv = 1.0 / safeTex;
  vec2 uv00 = clamp((floor(uv * safeTex - 0.5) + 0.5) * inv, 0.0005, 0.9995);
  vec2 uv11 = clamp(uv00 + inv, 0.0005, 0.9995);
  return vec4(uv00, uv11);
}

vec3 sampleSharp(vec2 uv) {
  vec4 b = bilinearBounds(uv, uSharpSize);
  vec2 f = fract(uv * max(uSharpSize, vec2(1.0)) - 0.5);
  vec3 c00 = texture(uSharp, b.xy).rgb;
  vec3 c10 = texture(uSharp, vec2(b.z, b.y)).rgb;
  vec3 c01 = texture(uSharp, vec2(b.x, b.w)).rgb;
  vec3 c11 = texture(uSharp, b.zw).rgb;
  return mix(mix(c00, c10, f.x), mix(c01, c11, f.x), f.y);
}

vec3 sampleBlur(vec2 uv) {
  vec4 b = bilinearBounds(uv, uBlurSize);
  vec2 f = fract(uv * max(uBlurSize, vec2(1.0)) - 0.5);
  vec3 c00 = texture(uBlurred, b.xy).rgb;
  vec3 c10 = texture(uBlurred, vec2(b.z, b.y)).rgb;
  vec3 c01 = texture(uBlurred, vec2(b.x, b.w)).rgb;
  vec3 c11 = texture(uBlurred, b.zw).rgb;
  return mix(mix(c00, c10, f.x), mix(c01, c11, f.x), f.y);
}

void main() {
  vec2 frag = FlutterFragCoord().xy;
  vec2 safeSize = max(uSize, vec2(2.0));
  vec2 halfSize = safeSize * 0.5;
  float maxR = min(halfSize.x, halfSize.y) - 0.5;
  float r = clamp(uRadius - 0.5, 0.0, max(0.0, maxR));

  vec2 p = frag - halfSize;
  float d = sdRoundedBox(p, halfSize - vec2(0.5), r);
  float edgeAlpha = smoothstep(0.75, -0.75, d);
  if (edgeAlpha <= 0.001) {
    fragColor = vec4(0.0);
    return;
  }

  // SDF 向内法线（指向卡片中心）
  float eps = 1.0;
  float dx = sdRoundedBox(p + vec2(eps, 0.0), halfSize - vec2(0.5), r) -
             sdRoundedBox(p - vec2(eps, 0.0), halfSize - vec2(0.5), r);
  float dy = sdRoundedBox(p + vec2(0.0, eps), halfSize - vec2(0.5), r) -
             sdRoundedBox(p - vec2(0.0, eps), halfSize - vec2(0.5), r);
  vec2 grad = vec2(dx, dy);
  float gradLen = length(grad);
  vec2 n = gradLen > 0.0001 ? -(grad / gradLen) : vec2(0.0);

  // 轻薄凸面微倒角折射剖面：边缘精致折射，不侵入卡片正文
  float rimWidth = clamp(min(safeSize.x, safeSize.y) * 0.09, 12.0, 22.0);
  float depth = clamp(-d / rimWidth, 0.0, 1.0);
  float dome = 1.0 - depth;
  float lensSlope = dome / sqrt(max(0.22, 1.0 - dome * dome));
  float interiorMask = smoothstep(0.0, 0.32, depth);

  // 解析单向层流波（零噪声循环，沿 uFlowAngle 平稳推进并直接求解析导数）
  vec2 flowDir = vec2(cos(uFlowAngle), sin(uFlowAngle));
  vec2 flowPerp = vec2(-flowDir.y, flowDir.x);
  vec2 worldPos = uOrigin * 0.4 + frag;
  float along = dot(worldPos, flowDir);
  float across = dot(worldPos, flowPerp);

  float p1 = along * 0.020 - uTime * 1.15 + across * 0.003;
  float p2 = along * 0.037 - uTime * 1.75 - across * 0.004;
  float p3 = along * 0.011 - uTime * 0.65 + across * 0.008;
  float h0 = 0.48 * sin(p1) + 0.26 * sin(p2) + 0.34 * sin(p3);
  float dAlong = 0.48 * 0.020 * cos(p1) + 0.26 * 0.037 * cos(p2) + 0.34 * 0.011 * cos(p3);
  float dAcross = 0.48 * 0.003 * cos(p1) - 0.26 * 0.004 * cos(p2) + 0.34 * 0.008 * cos(p3);
  vec2 fluidGrad = flowDir * (dAlong * 18.0) + flowPerp * (dAcross * 12.0);

  // 克制的边缘折射与微色散 + 内部单向流体微折射
  vec2 wallSize = max(uWallSize, vec2(1.0));
  vec2 rimOffset = -n * lensSlope * rimWidth * 0.72;
  vec2 flowOffset = fluidGrad * (24.0 * interiorMask + 6.0 * (1.0 - dome));

  vec2 uvR = clamp((uOrigin + frag + rimOffset * 0.93 + flowOffset * 0.98) / wallSize, 0.001, 0.999);
  vec2 uvG = clamp((uOrigin + frag + rimOffset * 1.00 + flowOffset * 1.00) / wallSize, 0.001, 0.999);
  vec2 uvB = clamp((uOrigin + frag + rimOffset * 1.07 + flowOffset * 1.02) / wallSize, 0.001, 0.999);

  vec3 sharpSample = sampleSharp(uvG);
  if (dome > 0.01) {
    float rCh = sampleSharp(uvR).r;
    float bCh = sampleSharp(uvB).b;
    sharpSample = vec3(rCh, sharpSample.g, bCh);
  }
  vec3 blurSample = sampleBlur(uvG);

  // 内部保持一定清晰壁纸透光避免灰雾，外缘倒角全清晰高折射
  float crest = smoothstep(0.42, 0.96, h0);
  float sharpMix = mix(0.28, 1.0, smoothstep(0.85, 0.05, depth));
  vec3 refracted = mix(blurSample, sharpSample, sharpMix);

  // 提升折射底图饱和度与微对比度，消除磨砂发灰
  float luma = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  refracted = mix(vec3(luma), refracted, 1.24);
  refracted = clamp((refracted - 0.5) * 1.08 + 0.5, 0.0, 1.0);

  // 轻量化莫奈底色融合 + 仅作用于波峰与迎光斜面的流体焦散
  float tintAlpha = clamp(uTint.a, 0.0, 1.0) * 0.42;
  vec3 tinted = mix(refracted, uTint.rgb, tintAlpha);

  float caustic = pow(crest, 3.0) * mix(0.08, 0.05, uBright) * interiorMask;
  vec3 fluidNormal = normalize(vec3(fluidGrad * 0.9, 1.0));
  vec3 studioLight = normalize(vec3(-0.45, -0.55, 0.70));
  float sheenDot = smoothstep(0.73, 0.94, dot(fluidNormal, studioLight));
  float fluidSheen = sheenDot * sheenDot * mix(0.11, 0.07, uBright) * interiorMask;

  // 克制柔和的菲涅尔玻璃倒角高光与亮边
  vec2 lightDir = normalize(vec2(-0.62, -0.78));
  float rimLight = clamp(dot(n, -lightDir) * 0.5 + 0.5, 0.0, 1.0);
  float counterLight = clamp(dot(n, lightDir) * 0.5 + 0.5, 0.0, 1.0);
  float fresnel = pow(1.0 - depth, 3.8);
  float rimEdge = smoothstep(1.4, 0.2, -d);
  float specular = (0.24 * rimLight + 0.10 * counterLight) * fresnel +
                   (0.34 * rimLight + 0.14 * counterLight) * rimEdge;

  vec3 specColor = mix(vec3(1.0), uTint.rgb, 0.08);
  vec3 finalRgb = tinted +
                  specColor * (caustic + fluidSheen) +
                  specColor * specular * mix(0.55, 0.45, uBright);
  finalRgb = clamp(finalRgb, 0.0, 1.0);

  fragColor = vec4(finalRgb * edgeAlpha, edgeAlpha);
}
