//! Every test of retrofit's sources: names, the series reader, binary patches, the tree, a
//! patch of git's own, the output folder, a patch made and renewed, the fuzz target and the
//! README's promises.

test {
    _ = @import("testing/name_test.zig");
    _ = @import("testing/series_test.zig");
    _ = @import("testing/binary_test.zig");
    _ = @import("testing/tree_test.zig");
    _ = @import("testing/git_test.zig");
    _ = @import("testing/place_test.zig");
    _ = @import("testing/edit_test.zig");
    _ = @import("testing/fuzz_test.zig");
    _ = @import("testing/contract_test.zig");
}
