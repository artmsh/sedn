//! What src/property_test.zig sees of sedn: a module of its own, so that the tests
//! engine.zig pulls in run in their own binary only.
pub const engine = @import("engine.zig");
pub const doc = @import("doc.zig");
pub const hook = @import("hook.zig");
