#version 460 core
#include <flutter/runtime_effect.glsl>

// 20 float uniforms (indices 0..19)
uniform vec2 uCenter1;      // 0..1
uniform vec2 uHalf1;        // 2..3
uniform float uRad1;        // 4
uniform float uHas2;        // 5
uniform vec2 uCenter2;      // 6..7
uniform vec2 uHalf2;        // 8..9
uniform float uRad2;        // 10
uniform float uSmoothK;     // 11
uniform float uOffsetY;     // 12
uniform float uSigma;       // 13
uniform float uAlpha;       // 14
uniform float uCutout;      // 15
uniform vec3 uShadowColor;  // 16..18
uniform float uInvDpr;      // 19

out vec4 fragColor;

float sdRoundBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - (b - vec2(r));
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

float smin(float a, float b, float k) {
  if (k <= 0.001) return min(a, b);
  float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
  return mix(b, a, h) - k * h * (1.0 - h);
}

float dither(vec2 p) {
  float n = fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453);
  return (n - 0.5) / 255.0;
}

float topLitMask(float y, vec2 center, vec2 halfSz, float sigma, float isCaustic) {
  // Pure ColorOS top-down lighting: exact 0.0 across upper contour, pooling strictly under
  // the bottom rim. In dark caustic mode, tighten onset so zero glow leaks out sides/top.
  float topFadeStart = center.y + halfSz.y * mix(0.05, 0.48, isCaustic);
  float botFull = center.y + halfSz.y + sigma * mix(0.22, 0.12, isCaustic);
  return smoothstep(topFadeStart, botFull, y);
}

float gaussFalloff(float d, float sigma) {
  float t = max(d, 0.0) / max(sigma, 1.0);
  float g = exp(-0.5 * t * t);
  float taper = clamp(1.0 - smoothstep(2.4, 3.2, t), 0.0, 1.0);
  return g * taper;
}

void main() {
  vec2 coord = FlutterFragCoord().xy;
  float isCaustic = smoothstep(0.3, 0.7, uShadowColor.r);
  float insetXMul = mix(0.24, 0.65, isCaustic);
  float insetXCap = mix(0.18, 0.28, isCaustic);
  float insetX1 = min(uSigma * insetXMul, uHalf1.x * insetXCap);
  float insetY1 = min(uSigma * 0.20, uHalf1.y * 0.18);
  vec2 shHalf1 = max(uHalf1 - vec2(insetX1, insetY1), vec2(1.0));
  float shRad1 = min(uRad1, min(shHalf1.x, shHalf1.y));
  vec2 shCenter1 = uCenter1 + vec2(0.0, uOffsetY);

  float dSh1 = sdRoundBox(coord - shCenter1, shHalf1, shRad1);
  float dObj1 = sdRoundBox(coord - uCenter1, uHalf1, uRad1);

  float shadowVal = 0.0;
  float dObj = dObj1;

  if (uHas2 > 0.5) {
    float insetX2 = min(uSigma * insetXMul, uHalf2.x * insetXCap);
    float insetY2 = min(uSigma * 0.20, uHalf2.y * 0.18);
    vec2 shHalf2 = max(uHalf2 - vec2(insetX2, insetY2), vec2(1.0));
    float shRad2 = min(uRad2, min(shHalf2.x, shHalf2.y));
    vec2 shCenter2 = uCenter2 + vec2(0.0, uOffsetY);

    float dSh2 = sdRoundBox(coord - shCenter2, shHalf2, shRad2);
    float dObj2 = sdRoundBox(coord - uCenter2, uHalf2, uRad2);
    float dShUnion = smin(dSh1, dSh2, uSmoothK);
    dObj = smin(dObj1, dObj2, uSmoothK);

    float m1 = topLitMask(coord.y, uCenter1, uHalf1, uSigma, isCaustic);
    float m2 = topLitMask(coord.y, uCenter2, uHalf2, uSigma, isCaustic);
    float w = clamp(0.5 + 0.5 * (dSh2 - dSh1) / max(uSmoothK + uSigma, 1.0), 0.0, 1.0);
    float dirM = mix(m2, m1, w);
    shadowVal = gaussFalloff(dShUnion, uSigma) * dirM;
  } else {
    float dirM = topLitMask(coord.y, uCenter1, uHalf1, uSigma, isCaustic);
    shadowVal = gaussFalloff(dSh1, uSigma) * dirM;
  }

  float cutoutMask = 1.0;
  if (uCutout > 0.5) {
    cutoutMask = smoothstep(-0.75 * uInvDpr, 0.75 * uInvDpr, dObj);
  }
  float a = uAlpha * shadowVal * cutoutMask;
  if (a > 0.001) {
    a = clamp(a + dither(coord), 0.0, 1.0);
  } else {
    a = 0.0;
  }
  fragColor = vec4(uShadowColor * a, a);
}
