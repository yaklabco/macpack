// SPDX-License-Identifier: Apache-2.0

//! The example app: it says which architecture it runs as.

const builtin = @import("builtin");

pub fn main() void {
    @import("std").debug.print("hello from {t}\n", .{builtin.cpu.arch});
}
