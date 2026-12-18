#include <metal_stdlib>
#include <SwiftUI/SwiftUI.h>
using namespace metal;

// Blur only the part of the lyrics below the next line, increasing to the bottom of the panel.
// Sampling the whole rendered scroll view gives a smooth vertical change instead of a different
// blur amount for each row.
[[ stitchable ]] half4 lyricsVerticalBlur(
    float2 position,
    SwiftUI::Layer layer,
    float startY,
    float bottomY,
    float maximumRadius
) {
    float progress = clamp((position.y - startY) / max(bottomY - startY, 1.0), 0.0, 1.0);
    float radius = progress * maximumRadius;
    if (radius < 0.1) { return layer.sample(position); }

    float2 horizontal = float2(radius, 0.0);
    float2 vertical = float2(0.0, radius);
    float2 diagonal = float2(radius * 0.7071);
    float4 color = float4(layer.sample(position)) * 4.0;
    color += float4(layer.sample(position + horizontal * 0.5)) * 2.0;
    color += float4(layer.sample(position - horizontal * 0.5)) * 2.0;
    color += float4(layer.sample(position + vertical * 0.5)) * 2.0;
    color += float4(layer.sample(position - vertical * 0.5)) * 2.0;
    color += float4(layer.sample(position + horizontal));
    color += float4(layer.sample(position - horizontal));
    color += float4(layer.sample(position + vertical));
    color += float4(layer.sample(position - vertical));
    color += float4(layer.sample(position + diagonal));
    color += float4(layer.sample(position - diagonal));
    color += float4(layer.sample(position + diagonal * float2(1.0, -1.0)));
    color += float4(layer.sample(position - diagonal * float2(1.0, -1.0)));
    return half4(color / 20.0);
}
