// Gamique Editor entity-ID picking fragment shader (outputs r32_uint entity_index + 1; 0 = background).

cbuffer PickFragUniform : register(b0, space3) {
    uint entity_id;
    uint flags;
    uint _pad0;
    uint _pad1;
};

uint main() : SV_Target0 {
    return entity_id;
}
