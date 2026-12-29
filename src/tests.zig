//! Every test of retrofit's sources: names, the series reader, the tree, the output folder, the fuzz target and the README's promises.

test {
    _ = @import("testing/name_test.zig");
    _ = @import("testing/series_test.zig");
    _ = @import("testing/tree_test.zig");
    _ = @import("testing/place_test.zig");
    _ = @import("testing/fuzz_test.zig");
    _ = @import("testing/contract_test.zig");
}
