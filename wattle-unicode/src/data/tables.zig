//! Generated from pinned Unicode 17.0.0 UCD by tools/grapheme_data.zig.
/// Shift of the two-level property lookup.
pub const page_shift = 7;
/// Number of property-page indices.
pub const page_count = 8704;
/// Exact property-table byte extent.
pub const property_bytes = 29696;
/// Number of actual UCD property combinations.
pub const symbol_count = 18;
/// Number of minimized streaming states.
pub const state_count = 12;
/// Raw UCD property combinations in generated ID order.
pub const symbols = [_]u8{ 0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 16, 36, 37, 52, 64 };
/// Complete uncompressed UCD property inventory SHA-256.
pub const property_digest = "621a8732dd0ed162dc783f7f12e116e554ed4463201affaa4f9a6cf1abcd4cf1";
/// Version-bound exact generated property IDs.
pub const Property = enum(u8) { other, cr, lf, control, extend, regional_indicator, prepend, spacing_mark, l, v, t, lv, lvt, indic_consonant, indic_extend, indic_zwj, indic_linker, extended_pictographic };
/// Complete finite streaming state inventory.
pub const State = enum(u8) { s0, s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11 };
