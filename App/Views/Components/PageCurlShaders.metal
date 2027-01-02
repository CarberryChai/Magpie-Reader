#include <metal_stdlib>
using namespace metal;

// Must match PageCurlUniforms in PageCurlMetalView.swift byte-for-byte.
struct PageCurlUniforms {
    float2 viewSize;        // Pixel dimensions of viewport
    float progress;         // Visual progress [0, 1] (0 = flat front, 1 = fully turned)
    float isDark;           // 0 = light/sepia/sage theme, 1 = dark theme
    float bleedThrough;     // Backside mirrored ink opacity (0..1)
    float shadowAmount;     // Cast shadow opacity (0..1)
    float darkEdgeHighlight;// Restrained matte dark-mode Fresnel rim lift (0..0.2)
    float pad;
    float4 paperColor;      // Premultiplied RGBA paper base color for backside blend
    float coneTheta;        // Cone half-angle in radians (pi/2 = flat)
    float coneApexY;        // Cone apex Y along spine x = 0 in normalized [0, 1] height space
    float coneRotation;     // Rotation around spine in radians [0, pi]
    float coneBlend;        // 0 = flat plane, 1 = deformed cone
    float4x4 mvp;           // Camera view-projection matrix
};

struct GridParams {
    uint cols;
    uint rows;
};

struct FullscreenOut {
    float4 position [[position]];
    float2 uv;
};

struct MeshVertexOut {
    float4 position [[position]];
    float2 uv;
    float3 normal;
    float3 worldPos;
};

struct ShadowVertexOut {
    float4 position [[position]];
    float heightZ;
    float2 uv;
};

vertex FullscreenOut pageCurlFullscreenVertex(uint vid [[vertex_id]]) {
    const float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    const float2 uvs[3] = {
        float2(0.0, 1.0),
        float2(2.0, 1.0),
        float2(0.0, -1.0)
    };
    FullscreenOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

// Exact developable cone deformation (Hong, Card, Chen 2006).
// Mirrors PageCurlSolver.deformPoint in MagpieCore.
static inline float3 conicalDeform(
    float2 uv,
    float aspect,
    float theta,
    float apexY,
    float rotation,
    float blend
) {
    float x = uv.x * aspect;
    float y = uv.y;
    if (blend <= 0.0001) {
        return float3(x, y, 0.0);
    }

    float sgn = (apexY <= 0.5) ? 1.0 : -1.0;
    float dy = sgn * (y - apexY);
    float r = sqrt(x * x + dy * dy);
    float safeTheta = clamp(theta, 0.18, M_PI_F * 0.5);
    float sinT = sin(safeTheta);
    float cosT = cos(safeTheta);

    float beta = atan2(x, dy);
    float phi = beta / sinT;

    float3 axis = float3(0.0, sgn * cosT, sinT);
    float3 up = float3(0.0, sgn * sinT, -cosT);
    float3 right = float3(1.0, 0.0, 0.0);
    float3 apex = float3(0.0, apexY, 0.0);

    float3 conePos = apex + (r * cosT) * axis + (r * sinT) * (cos(phi) * up + sin(phi) * right);
    float3 p = mix(float3(x, y, 0.0), conePos, clamp(blend, 0.0, 1.0));

    float cr = cos(rotation);
    float sr = sin(rotation);
    return float3(
        p.x * cr - p.z * sr,
        p.y,
        p.x * sr + p.z * cr
    );
}

// Pass 1: Base flat page underneath the turning sheet.
fragment half4 pageCurlBaseFragment(
    FullscreenOut in [[stage_in]],
    texture2d<half, access::sample> nextTex [[texture(0)]]
) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return nextTex.sample(s, in.uv);
}

// Pass 2: Cast shadow projected onto z = 0 from the exact 64x96 curled mesh.
// Stencil testing ensures each screen pixel receives shadow at most once (zero overlap seams).
vertex ShadowVertexOut pageCurlShadowVertex(
    uint vid [[vertex_id]],
    constant PageCurlUniforms& u [[buffer(0)]],
    constant GridParams& grid [[buffer(1)]]
) {
    uint cellCount = grid.cols * grid.rows;
    uint quadIdx = min(vid / 6, cellCount - 1);
    uint triCorner = vid % 6;

    uint col = quadIdx % grid.cols;
    uint row = quadIdx / grid.cols;
    const uint2 cornerOffsets[6] = {
        uint2(0, 0), uint2(1, 0), uint2(0, 1),
        uint2(1, 0), uint2(1, 1), uint2(0, 1)
    };
    uint2 offset = cornerOffsets[triCorner];
    float2 uv = float2(
        float(col + offset.x) / float(grid.cols),
        float(row + offset.y) / float(grid.rows)
    );

    float aspect = u.viewSize.x / max(u.viewSize.y, 1.0);
    float3 p = conicalDeform(uv, aspect, u.coneTheta, u.coneApexY, u.coneRotation, u.coneBlend);

    // Offset shadow away from subtle top-left directional light proportional to height above base page.
    float height = max(p.z, 0.0);
    float3 shadowWorld = float3(p.x + height * 0.17, p.y + height * 0.06, 0.0);

    ShadowVertexOut out;
    out.position = u.mvp * float4(shadowWorld, 1.0);
    out.heightZ = height;
    out.uv = uv;
    return out;
}

fragment half4 pageCurlShadowFragment(
    ShadowVertexOut in [[stage_in]],
    constant PageCurlUniforms& u [[buffer(0)]]
) {
    if (u.progress <= 0.0001 || u.shadowAmount <= 0.0001) {
        return half4(0.0h);
    }
    // Tight near the spine/crease, gently softening as the curled paper rises off the base page.
    float distanceAtten = exp(-in.heightZ * 2.2);
    float edgeFade = smoothstep(0.0, 0.06, in.uv.x);
    float alpha = clamp(u.shadowAmount * distanceAtten * edgeFade, 0.0, 0.65);
    return half4(0.0h, 0.0h, 0.0h, half(alpha));
}

// Pass 3: Deformed 64x96 two-sided developable conical page mesh.
vertex MeshVertexOut pageCurlMeshVertex(
    uint vid [[vertex_id]],
    constant PageCurlUniforms& u [[buffer(0)]],
    constant GridParams& grid [[buffer(1)]]
) {
    uint cellCount = grid.cols * grid.rows;
    uint quadIdx = min(vid / 6, cellCount - 1);
    uint triCorner = vid % 6;

    uint col = quadIdx % grid.cols;
    uint row = quadIdx / grid.cols;
    const uint2 cornerOffsets[6] = {
        uint2(0, 0), uint2(1, 0), uint2(0, 1),
        uint2(1, 0), uint2(1, 1), uint2(0, 1)
    };
    uint2 offset = cornerOffsets[triCorner];
    float2 uv = float2(
        float(col + offset.x) / float(grid.cols),
        float(row + offset.y) / float(grid.rows)
    );

    float aspect = u.viewSize.x / max(u.viewSize.y, 1.0);
    float3 p = conicalDeform(uv, aspect, u.coneTheta, u.coneApexY, u.coneRotation, u.coneBlend);

    // Finite-difference surface normal (clamped backward at max edges so border normals stay stable).
    float eps = 1.0 / 256.0;
    float uStep = (uv.x + eps <= 1.0) ? eps : -eps;
    float vStep = (uv.y + eps <= 1.0) ? eps : -eps;
    float3 pu = (conicalDeform(float2(uv.x + uStep, uv.y), aspect, u.coneTheta, u.coneApexY, u.coneRotation, u.coneBlend) - p) * sign(uStep);
    float3 pv = (conicalDeform(float2(uv.x, uv.y + vStep), aspect, u.coneTheta, u.coneApexY, u.coneRotation, u.coneBlend) - p) * sign(vStep);
    float3 n = normalize(cross(pv, pu));
    if (!isfinite(n.x) || !isfinite(n.y) || !isfinite(n.z)) {
        n = float3(0.0, 0.0, 1.0);
    }

    MeshVertexOut out;
    out.position = u.mvp * float4(p, 1.0);
    out.uv = uv;
    out.normal = n;
    out.worldPos = p;
    return out;
}

fragment half4 pageCurlMeshFragment(
    MeshVertexOut in [[stage_in]],
    bool isFrontFacing [[front_facing]],
    texture2d<half, access::sample> frontTex [[texture(0)]],
    constant PageCurlUniforms& u [[buffer(0)]]
) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

    if (u.progress <= 0.0001) {
        return frontTex.sample(s, in.uv);
    }

    float3 n = normalize(in.normal);
    if (!isFrontFacing) {
        n = -n;
    }

    // Soft top-left directional light keeping white paper crisp and bright.
    float3 lightDir = normalize(float3(-0.22, -0.14, 0.965));
    float ndl = clamp(dot(n, lightDir), 0.0, 1.0);

    // Subtle matte grazing rim lift (no harsh glossy plastic stripe).
    float grazing = pow(clamp(1.0 - abs(n.z), 0.0, 1.0), 1.6);

    half4 src = frontTex.sample(s, in.uv);
    if (isFrontFacing) {
        if (u.isDark > 0.5) {
            float shade = 0.88 + 0.12 * ndl;
            float rim = grazing * u.darkEdgeHighlight;
            half3 rgb = clamp(src.rgb * half(shade) + half3(rim), 0.0h, 1.0h);
            return half4(rgb, 1.0h);
        } else {
            // Preserve crisp bright light-mode paper while gently sculpting curved folds.
            float shade = 0.955 + 0.045 * ndl;
            return half4(clamp(src.rgb * half(shade), 0.0h, 1.0h), 1.0h);
        }
    } else {
        half3 paper = half3(u.paperColor.rgb);
        float effectiveBleed = (u.isDark > 0.5) ? (u.bleedThrough * 0.85) : u.bleedThrough;
        half3 backBase = mix(paper, src.rgb, half(effectiveBleed));
        if (u.isDark > 0.5) {
            float shade = 0.84 + 0.16 * ndl;
            float rim = grazing * u.darkEdgeHighlight;
            half3 rgb = clamp(backBase * half(shade) + half3(rim), 0.0h, 1.0h);
            return half4(rgb, 1.0h);
        } else {
            // Crisp slight warmth/shade distinction on curled backside lip.
            float shade = 0.90 + 0.10 * ndl;
            return half4(clamp(backBase * half(shade), 0.0h, 1.0h), 1.0h);
        }
    }
}
