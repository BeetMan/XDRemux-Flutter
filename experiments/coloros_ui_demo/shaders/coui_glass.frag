#version 460 core
#include <flutter/runtime_effect.glsl>

// 13 float uniforms (indices 0..12) + 1 sampler2D
uniform vec2 uSize;          // 0..1 (populated automatically by ui.ImageFilter.shader)
uniform vec4 uMixColor;      // 2..5
uniform vec4 uBlendColor;    // 6..9
uniform float uColorDodge;   // 10
uniform float uLuminosity;   // 11
uniform float uNativeOrder;  // 12

uniform sampler2D uTexture;

out vec4 fragColor;

float lum(vec3 c) {
  return dot(c, vec3(0.3, 0.59, 0.11));
}

vec3 setLum(vec3 s, vec3 d) {
  float sLum = lum(s);
  float dLum = lum(d);
  vec3 c = d + (sLum - dLum);
  float mn = min(min(c.x, c.y), c.z);
  float mx = max(max(c.x, c.y), c.z);
  if (mn < 0.0) {
    return sLum + ((c - sLum) * sLum) / max(sLum - mn, 1e-4);
  } else if (mx > 1.0) {
    return sLum + ((c - sLum) * (1.0 - sLum)) / max(mx - sLum, 1e-4);
  }
  return c;
}

float ov(float s, float d) {
  return (d < 0.5) ? 2.0 * s * d : 1.0 - 2.0 * (1.0 - s) * (1.0 - d);
}

vec3 ov3(vec3 s, vec3 d) {
  return vec3(ov(s.x, d.x), ov(s.y, d.y), ov(s.z, d.z));
}

float slightDither(vec2 p) {
  float n = fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453);
  return mix(-0.005, 0.005, n);
}

void main() {
  vec2 coord = FlutterFragCoord().xy;
  // The inner blur supplies a rasterized, top-left origin texture on GLES too.
  vec2 uv = coord / max(uSize, vec2(1.0));
  vec4 col = texture(uTexture, uv);
  if (col.a <= 0.0001) {
    fragColor = vec4(0.0);
  } else {
    float invA = 1.0 / col.a;
    vec3 rgb = col.rgb * invA;

    if (uNativeOrder > 0.5) {
      vec3 first = (uColorDodge > 0.5)
          ? clamp(rgb / max(vec3(1.0) - uBlendColor.rgb, vec3(1e-4)), 0.0, 1.0)
          : ov3(uBlendColor.rgb, rgb);
      rgb = mix(rgb, first, uBlendColor.a);
      vec3 second = (uLuminosity > 0.5) ? setLum(uMixColor.rgb, rgb) : uMixColor.rgb;
      rgb = mix(rgb, second, uMixColor.a);
    } else {
      vec3 mixTarget = (uLuminosity > 0.5) ? setLum(uMixColor.rgb, rgb) : uMixColor.rgb;
      rgb = mix(rgb, mixTarget, uMixColor.a);
      vec3 blended = (uColorDodge > 0.5)
          ? (rgb / max(vec3(1.0) - uBlendColor.rgb, vec3(1e-4)))
          : ov3(uBlendColor.rgb, rgb);
      rgb = mix(rgb, blended, uBlendColor.a);
    }

    rgb = clamp(rgb + slightDither(coord), 0.0, 1.0);
    fragColor = vec4(rgb * col.a, col.a);
  }
}
