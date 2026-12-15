pub const keep_before = 1; const unused_after = 2;
const unused_before = 1; pub const keep_after = 2;
pub const S = struct { const unused_middle = 1; pub const keep_inside = 2; };
pub const keep_multiline_start = 1; fn unusedStartShared() void {
}
fn unusedEndShared() void {
} pub const keep_multiline_end = 1;
