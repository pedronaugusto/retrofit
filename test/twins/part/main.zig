//! Runs the upstream as its series leaves it: `f` returns what that series makes it.
extern fn f() c_int;

pub fn main() u8 {
    return if (f() == @import("options").returns) 0 else 1;
}
