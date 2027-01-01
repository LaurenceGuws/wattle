cbuffer Ink : register(b0) {
    uint rgb;
};

float4 vertex(uint index : SV_VertexID) : SV_Position {
    float2 corner = float2((index << 1) & 2, index & 2);
    return float4(corner * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

float4 fragment() : SV_Target {
    uint3 channels = uint3((rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255);
    return float4(float3(channels) / 255.0, 1.0);
}
