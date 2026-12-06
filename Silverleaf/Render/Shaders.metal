#include <metal_stdlib>
using namespace metal;

// Everything is camera-relative: positions arrive with the eye already subtracted,
// so precision doesn't depend on how far from the world origin the camera is.
struct FrameUniforms {
    float4x4 viewProj;   // view rotation * projection, eye at the origin
    float4 camPos;       // xyz = world eye, w = fog start
    float4 fogColor;     // rgb = fog colour, w = fog end
    float4 sunDir;       // xyz = direction towards the sun
};

struct BoxInstance {
    float4 position;     // xyz = centre relative to the camera
    float4 orientation;  // quaternion (x, y, z, w)
    float4 halfExtents;
    float4 color;
};

static float3 qrot(float4 q, float3 v) {
    float3 t = 2.0 * cross(q.xyz, v);
    return v + q.w * t + cross(q.xyz, t);
}

static float3 applyFog(float3 c, float dist, constant FrameUniforms &f) {
    float fog = smoothstep(f.camPos.w, f.fogColor.w, dist);
    return mix(c, f.fogColor.rgb, fog);
}

// MARK: Boxes (debug draw / test bodies)

constant float3 faceN[6] = { {1,0,0}, {-1,0,0}, {0,1,0}, {0,-1,0}, {0,0,1}, {0,0,-1} };
constant float3 faceU[6] = { {0,1,0}, {0,1,0}, {0,0,1}, {0,0,1}, {1,0,0}, {1,0,0} };
constant float2 quadUV[6] = { {-1,-1}, {1,-1}, {1,1}, {-1,-1}, {1,1}, {-1,1} };

struct BoxOut {
    float4 position [[position]];
    float3 normal;
    float3 rel;
    float4 color;
};

vertex BoxOut box_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                         const device BoxInstance *inst [[buffer(0)]],
                         constant FrameUniforms &f [[buffer(1)]]) {
    BoxInstance b = inst[iid];
    uint face = vid / 6;
    float3 n = faceN[face], u = faceU[face], v = cross(n, u);   // cross(u, v) == n, so CCW from outside
    float2 uv = quadUV[vid % 6];
    float3 local = (n + u * uv.x + v * uv.y) * b.halfExtents.xyz;
    float3 rel = qrot(b.orientation, local) + b.position.xyz;
    BoxOut o;
    o.position = f.viewProj * float4(rel, 1.0);
    o.normal = qrot(b.orientation, n);
    o.rel = rel;
    o.color = b.color;
    return o;
}

fragment float4 box_fragment(BoxOut in [[stage_in]], constant FrameUniforms &f [[buffer(1)]]) {
    float3 n = normalize(in.normal);
    float sun = max(dot(n, f.sunDir.xyz), 0.0);
    float sky = 0.5 + 0.5 * n.y;
    float3 c = in.color.rgb * (0.25 + 0.20 * sky + 0.70 * sun);
    return float4(applyFog(c, length(in.rel), f), 1.0);
}

// MARK: Ground (flat test plane at y = 0, follows the camera)

struct GroundOut {
    float4 position [[position]];
    float3 rel;
};

constant float2 groundCorners[6] = { {-1,-1}, {1,1}, {1,-1}, {-1,-1}, {-1,1}, {1,1} };

vertex GroundOut ground_vertex(uint vid [[vertex_id]], constant FrameUniforms &f [[buffer(1)]]) {
    float2 c = groundCorners[vid] * 6000.0;
    float3 rel = float3(c.x, -f.camPos.y, c.y);
    GroundOut o;
    o.position = f.viewProj * float4(rel, 1.0);
    o.rel = rel;
    return o;
}

static float gridLine(float2 p, float spacing) {
    float2 g = p / spacing;
    float2 w = fwidth(g);
    float2 d = abs(fract(g - 0.5) - 0.5) / max(w, 1e-5);
    return 1.0 - saturate(min(d.x, d.y));
}

fragment float4 ground_fragment(GroundOut in [[stage_in]], constant FrameUniforms &f [[buffer(1)]]) {
    float2 world = in.rel.xz + f.camPos.xz;
    float3 c = float3(0.76, 0.68, 0.55);                   // sand
    c = mix(c, c * 0.85, gridLine(world, 1.0) * 0.6);
    c = mix(c, c * 0.65, gridLine(world, 10.0));
    c *= 0.25 + 0.20 + 0.70 * max(f.sunDir.y, 0.0);
    return float4(applyFog(c, length(in.rel), f), 1.0);
}
