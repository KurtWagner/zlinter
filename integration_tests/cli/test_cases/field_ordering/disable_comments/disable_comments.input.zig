pub const DisabledCurrentFirst = enum { // zlinter-disable-current-line field_ordering
    z,
    a,
};

pub const DisabledCurrentLater = enum { // zlinter-disable-current-line field_ordering
    a,
    z,
    b,
};

// zlinter-disable-next-line field_ordering
pub const DisabledNextLater = union(enum) {
    a: u32,
    z: u32,
    b: u32,
};

pub const DisabledFieldLine = enum {
    a,
    z, // zlinter-disable-current-line field_ordering
    b,
};

pub const DisabledSplitExtern = extern
struct { // zlinter-disable-current-line field_ordering
    b: u32,
    a: u32,
};

pub const OuterDisabled = struct { // zlinter-disable-current-line field_ordering
    z: enum {
        b,
        a,
    },
    a: u32,
};

// zlinter-disable field_ordering
pub const ReenabledInside = enum {
    // zlinter-enable field_ordering
    a,
    z,
    b,
};
