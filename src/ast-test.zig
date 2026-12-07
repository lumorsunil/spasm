const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = @import("ast.zig").Node;
const CompilationContext = @import("compiler.zig").CompilationContext;
const precompile = @import("compiler.zig").precompile;
const executeCompilerActions = @import("compiler.zig").executeCompilerActions;
const Stdio = @import("stdio.zig").Stdio;

pub fn astTest(io: std.Io, allocator: Allocator, env: *std.process.Environ.Map) !u8 {
    var stdio: Stdio = .uninitialized;
    try stdio.init(io, env);

    var node_map: std.AutoHashMapUnmanaged(Node.Id, Node) = .empty;
    var ctx: CompilationContext = .{
        .io = io,
        .allocator = allocator,
        .stdio = &stdio,
        .reader_container = undefined,
        .node_map = &node_map,
        .uri = 999,
    };

    try ctx.node_map.put(allocator, 999, .{
        .uri = 999,
        .scope = 0,
        .id = 999,
        .type = .{ .source_file = "source.spasm" },
        .start = undefined,
        .end = undefined,
    });

    var bindings_map = std.StringHashMapUnmanaged(Node.Scope.Binding).empty;
    try ctx.node_map.put(allocator, 0, .{
        .uri = 999,
        .scope = 0,
        .id = 0,
        .type = .{ .scope = .{ .inner = 998, .map = &bindings_map, .labels = undefined } },
        .start = undefined,
        .end = undefined,
    });
    try ctx.node_map.put(allocator, 998, .{
        .uri = 999,
        .scope = 0,
        .id = 998,
        .type = .{ .block = .{ .children = &.{2} } },
        .start = undefined,
        .end = undefined,
    });
    try ctx.node_map.put(allocator, 1, .{
        .uri = 999,
        .scope = 0,
        .id = 1,
        .type = .{ .instruction = .{ .lda_immediate = .{ .value = .{ .literal = 5 } } } },
        .start = undefined,
        .end = undefined,
    });
    try ctx.node_map.put(allocator, 2, .{
        .uri = 999,
        .scope = 0,
        .id = 2,
        .type = .{ .binary_decl = .{ .target = .{ .file = 3 }, .base_address = 0, .node = 1 } },
        .start = undefined,
        .end = undefined,
    });
    try ctx.node_map.put(allocator, 3, .{
        .uri = 999,
        .scope = 0,
        .id = 3,
        .type = .{ .string = "test.bin" },
        .start = undefined,
        .end = undefined,
    });

    const root = 0;

    const precompile_result = try precompile(&ctx, root);
    try executeCompilerActions(&ctx, precompile_result);

    return 0;
}
