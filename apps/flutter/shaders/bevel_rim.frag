#version 460 core
#include <flutter/runtime_effect.glsl>

// 20 float uniforms (indices 0..19)
uniform vec2 uCenter;       // 0..1
uniform vec2 uHalfSize;     // 2..3
uniform float uRadius;      // 4
uniform float uWidth;       // 5
uniform vec4 uTopColor;     // 6..9
uniform vec4 uMidColor;     // 10..13
uniform vec4 uBotColor;     // 14..17
uniform float uAlphaScale;  // 18
uniform float uInvDpr;      // 19

out vec4 fragColor;

float sdSmoothStadium(vec2 ap, vec2 b, float r) {
  float L = b.x - r;
  float u = clamp(L / max(0.28 * r, 1.0), 0.0, 1.0);
  float p0x = -0.28 * u;
  float p1x = mix(0.2652165, 0.0502525, u);
  float p2x = mix(0.5195705, 0.4142136, u);
  float p2y = mix(0.8946432, 1.0, u);
  float p3x = 0.70710678;
  float p3y = 0.70710678;

  vec2 q = (ap - vec2(L, 0.0)) / max(r, 1.0);
  if (q.x <= p0x) return ap.y - r;
  if (q.x >= q.y && q.x >= 0.0) return (length(q) - 1.0) * r;

  float t = clamp((q.x - p0x) / max(p3x - p0x, 0.01), 0.0, 1.0);
  for (int i = 0; i < 4; i++) {
    float mt = 1.0 - t;
    float bx = mt * mt * mt * p0x + 3.0 * mt * mt * t * p1x + 3.0 * mt * t * t * p2x + t * t * t * p3x;
    float by = mt * mt * mt * 1.0 + 3.0 * mt * mt * t * 1.0 + 3.0 * mt * t * t * p2y + t * t * t * p3y;
    float dx = 3.0 * mt * mt * (p1x - p0x) + 6.0 * mt * t * (p2x - p1x) + 3.0 * t * t * (p3x - p2x);
    float dy = 6.0 * mt * t * (p2y - 1.0) + 3.0 * t * t * (p3y - p2y);
    float ddx = 6.0 * mt * (p2x - 2.0 * p1x + p0x) + 6.0 * t * (p3x - 2.0 * p2x + p1x);
    float ddy = 6.0 * mt * (p2y - 1.0) + 6.0 * t * (p3y - 2.0 * p2y + 1.0);
    float ex = bx - q.x;
    float ey = by - q.y;
    float f = ex * dx + ey * dy;
    float fp = dx * dx + dy * dy + ex * ddx + ey * ddy;
    t = clamp(t - f / max(fp, 1e-4), 0.0, 1.0);
  }
  float mt = 1.0 - t;
  float bx = mt * mt * mt * p0x + 3.0 * mt * mt * t * p1x + 3.0 * mt * t * t * p2x + t * t * t * p3x;
  float by = mt * mt * mt * 1.0 + 3.0 * mt * mt * t * 1.0 + 3.0 * mt * t * t * p2y + t * t * t * p3y;
  float dx = 3.0 * mt * mt * (p1x - p0x) + 6.0 * mt * t * (p2x - p1x) + 3.0 * t * t * (p3x - p2x);
  float dy = 6.0 * mt * t * (p2y - 1.0) + 3.0 * t * t * (p3y - p2y);
  float sgn = ((q.x - bx) * (-dy) + (q.y - by) * dx) >= 0.0 ? 1.0 : -1.0;
  return sgn * length(q - vec2(bx, by)) * r;
}

float sdSuperRoundBox(vec2 p, vec2 b, float r) {
  float halfMin = max(min(b.x, b.y), 1.0);
  if (r >= halfMin * 0.96 && b.x > b.y * 1.22) {
    float stadBlend = smoothstep(1.22, 1.38, b.x / max(b.y, 1.0));
    vec2 qR = abs(p) - (b - vec2(r));
    float dRound = length(max(qR, 0.0)) + min(max(qR.x, qR.y), 0.0) - r;
    return mix(dRound, sdSmoothStadium(abs(p), b, halfMin), stadBlend);
  }
  float circleProx = clamp((r / halfMin - 0.72) / 0.28, 0.0, 1.0);
  float n = mix(2.8, 2.0, circleProx);
  vec2 q = abs(p) - (b - vec2(r));
  if (q.x > 0.0 && q.y > 0.0 && r > 0.5) {
    float ux = max(q.x / r, 1e-5);
    float uy = max(q.y / r, 1e-5);
    float px = pow(ux, n);
    float py = pow(uy, n);
    float w = px + py;
    float a = pow(w, 1.0 / n);
    float gx = px / ux;
    float gy = py / uy;
    float grad = (a / w) * sqrt(gx * gx + gy * gy);
    return r * (a - 1.0) / max(grad, 1e-4);
  }
  return max(q.x, q.y) - r;
}

float dither(vec2 p) {
  float n = fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453);
  return (n - 0.5) / 255.0;
}

void main() {
  vec2 coord = FlutterFragCoord().xy;
  vec2 p = coord - uCenter;
  float d = sdSuperRoundBox(p, uHalfSize, uRadius);
  float nearOuter = uWidth * 1.10;
  float farOuter = uWidth * 0.78;
  float aa = 0.75 * uInvDpr;
  if (d > 1.2 * uInvDpr || d < -nearOuter - 1.5 * uInvDpr) {
    fragColor = vec4(0.0);
    return;
  }

  float shapeMask = 1.0 - smoothstep(-aa, aa, d);

  // ColorOS 17 ShadowEdge.blendEdge inner bright lip + pow(sdf, 4.0) * 0.8 + 0.2 * sdf decay.
  float lipPx = min(1.5 * uInvDpr, uWidth * 0.24);
  float nearRaw = smoothstep(-nearOuter, -lipPx, d);
  float n2 = nearRaw * nearRaw;
  float nearBevel = (n2 * n2) * 0.8 + 0.2 * nearRaw;

  float farRaw = smoothstep(-farOuter, -lipPx, d);
  float f2 = farRaw * farRaw;
  float farBevel = (f2 * f2) * 0.8 + 0.2 * farRaw;

  // Symmetric top-down Manhattan perimeter distance (top = 0.0, mid-sides = 0.5, bottom = 1.0).
  vec2 hs = max(uHalfSize, vec2(1.0));
  float distanceAll = (hs.x + hs.y) * 2.0;
  float pLen = max(length(p), 1e-4);
  vec2 dir = p / pLen;
  vec2 dirAbs = abs(dir);
  vec2 posN = min(dirAbs.xy * hs.yx / max(vec2(0.001), dirAbs.yx), hs);
  posN.y *= (dir.y >= 0.0 ? 1.0 : -1.0);
  float distNear = (posN.y > hs.y - 0.01) ? (distanceAll - posN.x) : (posN.x + (posN.y + hs.y));
  float normNear = clamp(distNear / distanceAll, 0.0, 1.0);
  float normFar = 1.0 - normNear;

  float halfMin = min(hs.x, hs.y);
  float halfMax = max(hs.x, hs.y);
  // Keep isCircle == 1.0 across full 1.11x drag stretch (aspect <= 1.24).
  float isCircle = (1.0 - clamp((halfMax / halfMin - 1.24) / 0.30, 0.0, 1.0)) *
      clamp((uRadius / halfMin - 0.72) / 0.28, 0.0, 1.0);
  float cornerNorm = hs.x / distanceAll;
  float nearFadeStart = mix(cornerNorm * 0.45, 0.06, isCircle);
  float nearFadeEnd = min(mix(cornerNorm + 0.07, 0.36, isCircle), 0.48);
  float farFadeStart = mix(cornerNorm * 0.40, 0.04, isCircle);
  float farFadeEnd = min(mix(cornerNorm + 0.05, 0.32, isCircle), 0.47);

  float topW = smoothstep(nearFadeEnd, nearFadeStart, normNear);
  float botW = smoothstep(farFadeEnd, farFadeStart, normFar);
  float midW = clamp(1.0 - topW - botW, 0.0, 1.0);

  float aNear = uTopColor.a * topW * nearBevel;
  float aFar = uBotColor.a * botW * farBevel;
  float aMid = uMidColor.a * midW * nearBevel;
  float a = clamp(aNear + aFar + aMid, 0.0, 1.0) * shapeMask * uAlphaScale;
  if (a <= 0.001) {
    fragColor = vec4(0.0);
    return;
  }
  a = clamp(a + dither(coord), 0.0, 1.0);

  float wSum = max(aNear + aFar + aMid, 1e-4);
  vec3 rgb = (uTopColor.rgb * aNear + uBotColor.rgb * aFar + uMidColor.rgb * aMid) / wSum;
  fragColor = vec4(rgb * a, a);
}
