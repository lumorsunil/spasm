const std = @import("std");
const Allocator = std.mem.Allocator;
const Options = @import("options.zig").Options;
const ReaderContainer = @import("reader-container.zig").ReaderContainer;
const Parser = @import("parser.zig").Parser;
const CompilationContext = @import("compiler.zig").CompilationContext;
const CompilationResult = @import("compiler.zig").CompilationResult;
const CompilerFunctions = @import("compiler.zig").CompilerFunctions;
const precompile = @import("compiler.zig").precompile;
const executeCompilerActions = @import("compiler.zig").executeCompilerActions;
const Stdio = @import("stdio.zig").Stdio;
const Node = @import("ast.zig").Node;
const PrintAST = @import("print-ast.zig").PrintAST;
const printAST = @import("print-ast.zig").printAST;
const Diagnostic = @import("diagnostic.zig").Diagnostic;

pub fn runBuild(
    io: std.Io,
    allocator: Allocator,
    stdio: *Stdio,
    build_options: Options.Command.Build,
) !u8 {
    var reader_container = ReaderContainer.init(io, allocator);
    var parser = Parser.init(allocator, &reader_container);

    const root = parser.parse(build_options.entry_file_path) catch |err| {
        return handleParserStepError(stdio, &parser, err);
    };

    var nodes_printed = std.ArrayList(Node.Id).empty;
    try printASTOutput(stdio, &parser, &nodes_printed, root);

    var ctx: CompilationContext = .{
        .io = io,
        .allocator = allocator,
        .stdio = stdio,
        .reader_container = &reader_container,
        .node_map = &parser.node_map,
        .uri = parser.uri,
    };

    const precompile_result = precompile(&ctx, root.id) catch |err| {
        return handleCompilerStepError(&ctx, &reader_container, err);
    };

    try printCompilerActions(stdio, precompile_result);
    try printScope(&ctx, &parser.node_map, &nodes_printed, root.id);

    executeCompilerActions(&ctx, precompile_result) catch |err| {
        return handleCompilerStepError(&ctx, &reader_container, err);
    };

    return 0;
}

fn handleStepError(
    stdio: *Stdio,
    ctx: anytype,
    reader_container: *ReaderContainer,
    comptime label: []const u8,
    err: anyerror,
    diagnostics: anytype,
    breadcrumbs: anytype,
) !u8 {
    try stdio.stderr_terminal.printColored(label ++ " error: {}\n", .{err}, .bright_red);
    for (diagnostics) |diagnostic| {
        try stdio.stderr().print("{f}\n", .{stdio.stderr_terminal.fmt(diagnostic)});
    }
    if (diagnostics.len > 0) {
        if (comptime @TypeOf(ctx) == *CompilationContext) {
            try printCompilerBreadcrumbs(stdio, ctx, reader_container, breadcrumbs);
        }

        return 1;
    } else if (comptime @TypeOf(ctx) == *CompilationContext) {
        try printCompilerBreadcrumbs(stdio, ctx, reader_container, breadcrumbs);
        return err;
    } else {
        return err;
    }
}

fn handleParserStepError(stdio: *Stdio, parser: *Parser, err: anyerror) !u8 {
    return handleStepError(
        stdio,
        parser,
        parser.reader_container,
        "Parser",
        err,
        parser.diagnostics.items,
        @as([]CompilationContext.Breadcrumb, &.{}),
    );
}

fn handleCompilerStepError(
    ctx: *CompilationContext,
    reader_container: *ReaderContainer,
    err: anyerror,
) !u8 {
    return handleStepError(
        ctx.stdio,
        ctx,
        reader_container,
        "Compiler",
        err,
        ctx.diagnostics.items,
        ctx.breadcrumbs.items,
    );
}

fn printCompilerBreadcrumbs(
    stdio: *Stdio,
    ctx: *CompilationContext,
    reader_container: *ReaderContainer,
    breadcrumbs: anytype,
) !void {
    for (breadcrumbs) |crumb| {
        const node = try ctx.getNodeById(crumb.node_id);
        const range = node.range();
        const uri = try CompilerFunctions.expectSourceFile(ctx, node.uri);
        const node_source = try reader_container.slice(uri, range.start.index, range.end.index);
        try stdio.stderr().print("while {f} the expression: {s}\n", .{ stdio.stderr_terminal.fmt(crumb), node_source });
    }
}

fn printASTOutput(
    stdio: *Stdio,
    parser: *Parser,
    nodes_printed: *std.ArrayList(Node.Id),
    root: Node,
) !void {
    for (parser.breadcrumbs.items) |crumb| {
        try stdio.stderr().print("{f}\n", .{crumb});
    }

    try printAST(.init(
        parser.allocator,
        stdio.stderr_terminal,
        root,
        &parser.node_map,
        nodes_printed,
    ));
    nodes_printed.clearRetainingCapacity();
}

fn printScope(
    ctx: *CompilationContext,
    node_map: *std.AutoHashMapUnmanaged(Node.Id, Node),
    nodes_printed: *std.ArrayList(Node.Id),
    scope_node_id: Node.Id,
) !void {
    try ctx.stdio.stderr().writeAll("scope of ");

    const scope_node, const scope = try CompilerFunctions.expectScope(ctx, scope_node_id);
    const inner_node = ctx.tryGetNodeById(scope.inner) orelse return error.ScopeInnerNodeNotFound;
    // if (inner_node.type == .source_file) {
    if (scope_node.isRoot()) {
        try ctx.stdio.stderr().print("{s}", .{try CompilerFunctions.expectSourceFile(ctx, scope_node.uri)});
    } else {
        try ctx.stdio.stderr().print("(id:{})", .{inner_node.id});
    }

    try ctx.stdio.stderr().writeAll(": {\n");

    var binding_it = scope.map.iterator();
    while (binding_it.next()) |b_entry| {
        try ctx.stdio.stderr().print("  {s} = ", .{b_entry.key_ptr.*});
        if (ctx.tryGetNodeById(b_entry.value_ptr.rhs)) |node| {
            var printASTCtx: PrintAST = .init(
                ctx.allocator,
                ctx.stdio.stderr_terminal,
                node,
                node_map,
                nodes_printed,
            );
            printASTCtx.depth = 1;
            try printAST(printASTCtx);
        } else {
            try ctx.stdio.stderr().writeAll("null\n");
        }
    }

    try ctx.stdio.stderr().writeAll("}\n");

    // var scope_it = ctx.scope_map.iterator();
    // while (scope_it.next()) |entry| {
    // const key_node = ctx.getNodeById(entry.key_ptr.*) orelse return error.ScopeKeyNodeNotFound;
    // if (key_node.type == .source_file) {
    //     try ctx.stdio.stderr().print("{s}", .{key_node.type.source_file});
    // } else {
    //     try ctx.stdio.stderr().print("{}", .{entry.key_ptr.*});
    // }
    //
    // try ctx.stdio.stderr().writeAll(": {{\n");
    //
    // var binding_it = entry.value_ptr.map.iterator();
    // while (binding_it.next()) |b_entry| {
    //     try ctx.stdio.stderr().print("  {s} = ", .{b_entry.key_ptr.*});
    //     if (ctx.getNodeById(b_entry.value_ptr.*)) |node| {
    //         var printASTCtx: PrintAST = .init(
    //             ctx.allocator,
    //             ctx.stdio.stderr_terminal,
    //             node,
    //             node_map,
    //             nodes_printed,
    //         );
    //         printASTCtx.depth = 1;
    //         try printAST(printASTCtx);
    //     } else {
    //         try ctx.stdio.stderr().writeAll("null\n");
    //     }
    // }
    //
    // try ctx.stdio.stderr().writeAll("}\n");
    // }
}

fn printCompilerActions(
    stdio: *Stdio,
    precompile_result: CompilationResult,
) !void {
    for (precompile_result.actions.items) |action| {
        try stdio.stderr().print("compiler action: {f}\n", .{action});
    }
}
