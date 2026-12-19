//! Default Window protocol surface. DMA-BUF and DRM syncobj are opt-in.
const bindings = @import("bindings");

/// Core Wayland bindings.
pub const wl = bindings.wl;
/// Stable XDG shell and XDG activation bindings.
pub const xdg = bindings.xdg;
/// Standard logical output bindings.
pub const zxdg = bindings.zxdg;
/// Layer-shell bindings.
pub const zwlr = bindings.zwlr;

/// Presentation and cursor extensions admitted in every Window build.
pub const wp = struct {
    /// Viewporter binding.
    pub const Viewporter = bindings.wp.Viewporter;
    /// Viewport binding.
    pub const Viewport = bindings.wp.Viewport;
    /// FractionalScaleManagerV1 binding.
    pub const FractionalScaleManagerV1 = bindings.wp.FractionalScaleManagerV1;
    /// FractionalScaleV1 binding.
    pub const FractionalScaleV1 = bindings.wp.FractionalScaleV1;
    /// CursorShapeManagerV1 binding.
    pub const CursorShapeManagerV1 = bindings.wp.CursorShapeManagerV1;
    /// CursorShapeDeviceV1 binding.
    pub const CursorShapeDeviceV1 = bindings.wp.CursorShapeDeviceV1;
};

/// Input extensions admitted in every Window build.
pub const zwp = struct {
    /// TabletManagerV2 binding.
    pub const TabletManagerV2 = bindings.zwp.TabletManagerV2;
    /// TabletSeatV2 binding.
    pub const TabletSeatV2 = bindings.zwp.TabletSeatV2;
    /// TabletToolV2 binding.
    pub const TabletToolV2 = bindings.zwp.TabletToolV2;
    /// TabletV2 binding.
    pub const TabletV2 = bindings.zwp.TabletV2;
    /// TabletPadRingV2 binding.
    pub const TabletPadRingV2 = bindings.zwp.TabletPadRingV2;
    /// TabletPadStripV2 binding.
    pub const TabletPadStripV2 = bindings.zwp.TabletPadStripV2;
    /// TabletPadGroupV2 binding.
    pub const TabletPadGroupV2 = bindings.zwp.TabletPadGroupV2;
    /// TabletPadV2 binding.
    pub const TabletPadV2 = bindings.zwp.TabletPadV2;
    /// TabletPadDialV2 binding.
    pub const TabletPadDialV2 = bindings.zwp.TabletPadDialV2;
    /// TextInputV3 binding.
    pub const TextInputV3 = bindings.zwp.TextInputV3;
    /// TextInputManagerV3 binding.
    pub const TextInputManagerV3 = bindings.zwp.TextInputManagerV3;
    /// PrimarySelectionDeviceManagerV1 binding.
    pub const PrimarySelectionDeviceManagerV1 = bindings.zwp.PrimarySelectionDeviceManagerV1;
    /// PrimarySelectionDeviceV1 binding.
    pub const PrimarySelectionDeviceV1 = bindings.zwp.PrimarySelectionDeviceV1;
    /// PrimarySelectionOfferV1 binding.
    pub const PrimarySelectionOfferV1 = bindings.zwp.PrimarySelectionOfferV1;
    /// PrimarySelectionSourceV1 binding.
    pub const PrimarySelectionSourceV1 = bindings.zwp.PrimarySelectionSourceV1;
};
