// SPDX-License-Identifier: Apache-2.0

//! Sample program merged into a universal binary by `zig build check-universal`,
//! and the executable of the sample app in `zig build check-dmg`.

const builtin = @import("builtin");

pub fn main() void {
    @import("std").debug.print("hello from {t}\n", .{builtin.cpu.arch});
}
