const std = @import("std");
const Allocator = std.mem.Allocator;
const Stdio = @import("stdio.zig").Stdio;
const ast_mod = @import("ast.zig");
const Node = ast_mod.Node;
const Range = @import("tokenizer.zig").Range;
const fmt = @import("color-formatter.zig");
const ReaderContainer = @import("reader-container.zig").ReaderContainer;

// TODO: Implement optimization passes.
// TODO: Add base addresses to calculations.
// TODO: Implement constant declarations.

pub fn UriMap(comptime T: type) type {
    return std.StringHashMapUnmanaged(T);
}

pub fn NodeMap(comptime T: type) type {
    return std.AutoHashMapUnmanaged(Node.Id, T);
}

pub const CompilationContext = struct {
    io: std.Io,
    allocator: Allocator,
    stdio: *Stdio,
    reader_container: *ReaderContainer,
    node_map: *NodeMap(Node),
    binary_file_map: NodeMap(BinaryOutput) = .empty,
    scope_rel_addr_cursor_map: NodeMap(std.ArrayList(Node.Id)) = .empty,
    output_file: ?Node.Id = null,
    breadcrumbs: std.ArrayList(Breadcrumb) = .empty,
    breadcrumb_id: usize = 0,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    uri: Node.Id,

    fn nodeSlice(self: *@This(), node_id: Node.Id) ![]const u8 {
        const node = try self.getNodeById(node_id);
        const uri = try CompilerFunctions.expectSourceFile(self, node.uri);
        return self.reader_container.sliceRange(uri, node.range());
    }

    fn reportDiagnostic(
        self: *@This(),
        severity: Diagnostic.Severity,
        node: Node,
        comptime fmt_: []const u8,
        args: anytype,
    ) CompileError!void {
        try self.diagnostics.append(self.allocator, try .init(self, severity, node, fmt_, args));
    }

    pub fn tryGetNodeById(self: *@This(), id: Node.Id) ?Node {
        return self.node_map.get(id);
    }

    pub fn getNodeById(self: *@This(), id: Node.Id) CompileError!Node {
        return self.tryGetNodeById(id) orelse CompileError.NodeNotFound;
    }

    pub fn tryExpectIdentifier(self: *@This(), id: Node.Id) CompileError!?Node.Identifier {
        const node = self.tryGetNodeById(id) orelse return CompileError.NodeNotFound;
        return switch (node.type) {
            .identifier => |ident| ident,
            else => null,
        };
    }

    fn tryLookup(
        ctx: *CompilationContext,
        node: Node,
        identifier: []const u8,
    ) CompileError!?Binding {
        return switch (try ctx.tryLookupShallow(node, identifier)) {
            .binding => |binding| binding,
            .parent_scope_node => |parent_node| ctx.tryLookup(parent_node, identifier),
            .exhausted_search => null,
        };
    }

    fn tryLookupShallow(
        ctx: *CompilationContext,
        node: Node,
        identifier: []const u8,
    ) CompileError!union(enum) { exhausted_search, parent_scope_node: Node, binding: Binding } {
        const scope_node, const scope = try CompilerFunctions.expectScope(
            ctx,
            switch (node.type) {
                .scope => node.id,
                else => node.scope,
            },
        );
        if (scope.map.get(identifier)) |binding| return .{ .binding = .{ .lhs = binding.lhs, .rhs = binding.rhs, .scope = scope } };
        const parent_node, _ = try CompilerFunctions.expectScope(ctx, scope_node.scope);
        if (parent_node.id == scope_node.id) return .exhausted_search;
        return .{ .parent_scope_node = parent_node };
    }

    fn getBinaryOutput(self: *@This()) !*BinaryOutput {
        const output_file = self.output_file orelse return CompileError.EmitWhileNoOutputFile;
        return self.binary_file_map.getPtr(output_file) orelse return CompileError.BinaryOutputFileNotFound;
    }

    pub fn appendBinaryOutput(
        self: *@This(),
        output_node: BinaryOutput.OutputNode,
    ) !void {
        const binary_output = try self.getBinaryOutput();
        try binary_output.nodes.append(self.allocator, output_node);
        binary_output.cursor += output_node.maxSize(binary_output);
    }

    pub fn binaryOutputCursor(self: *@This()) !u16 {
        const binary_output = try self.getBinaryOutput();
        return binary_output.cursor;
    }

    fn EvalFn(comptime T: type, comptime R: type) type {
        return fn (ctx: *CompilationContext, node: Node, arg: T) CompileError!R;
    }

    pub fn pushCrumb(
        self: *@This(),
        node_id: Node.Id,
        comptime fmt_: []const u8,
        args: anytype,
    ) CompileError!usize {
        defer self.breadcrumb_id += 1;
        const msg = try std.fmt.allocPrint(self.allocator, fmt_, args);
        try self.breadcrumbs.append(self.allocator, .{ .message = msg, .node_id = node_id, .id = self.breadcrumb_id });
        return self.breadcrumb_id;
    }

    pub fn popCrumb(self: *@This(), breadcrumb_id: usize) void {
        var crumb = self.breadcrumbs.pop().?;
        if (crumb.id != breadcrumb_id) {
            @panic("breadcrumb id does not match");
        }
        crumb.deinit(self.allocator);
    }

    pub const BinaryOutput = struct {
        ctx: *CompilationContext,
        nodes: std.ArrayList(OutputNode) = .empty,
        cursor: u16 = 0,

        pub fn init(ctx: *CompilationContext) @This() {
            return .{ .ctx = ctx };
        }

        pub fn find(self: *@This(), id: usize) *OutputNode {
            return &self.nodes.items[id];
        }

        pub fn findLabel(self: *@This(), label_node_id: usize) ?*OutputNode {
            for (self.nodes.items) |*output_node| {
                if (output_node.* == .label and output_node.label.type == .node_id and output_node.label.type.node_id == label_node_id) {
                    return output_node;
                }
            } else return null;
        }

        pub fn maxAddr(self: *@This(), id: usize) u16 {
            var addr: u16 = 0;

            for (self.nodes.items[0..id]) |node| {
                addr += node.maxSize(self);
            }

            return addr;
        }

        pub const OutputNode = union(enum) {
            instruction: Instruction,
            label: Label,
            bytes: []const u8,

            pub fn maxSize(self: @This(), ctx: *BinaryOutput) u16 {
                return switch (self) {
                    .bytes => |s| @intCast(s.len),
                    inline else => |s| s.maxSize(ctx),
                };
            }

            pub fn emit(
                self: @This(),
                ctx: *BinaryOutput,
                writer: *std.Io.Writer,
            ) CompileError!void {
                return switch (self) {
                    .bytes => |s| writer.writeAll(s),
                    inline else => |s| s.emit(ctx, writer),
                };
            }
        };

        pub const Instruction = union(enum) {
            implicit: Implicit,
            immediate: Immediate,
            absolute: Absolute,
            absolute_label: AbsoluteLabel,
            addressed_literal: AddressedLiteral,
            addressed_label: AddressedLabel,

            pub fn maxSize(self: @This(), ctx: *BinaryOutput) u16 {
                return switch (self) {
                    inline else => |s| s.maxSize(ctx),
                };
            }

            pub fn emit(
                self: @This(),
                ctx: *BinaryOutput,
                writer: *std.Io.Writer,
            ) CompileError!void {
                return switch (self) {
                    inline else => |s| s.emit(ctx, writer),
                };
            }

            pub const Implicit = struct {
                opcode: u8,

                pub fn maxSize(_: @This(), _: *BinaryOutput) u16 {
                    return 1;
                }

                pub fn emit(
                    self: @This(),
                    _: *BinaryOutput,
                    writer: *std.Io.Writer,
                ) CompileError!void {
                    try writer.writeByte(self.opcode);
                }
            };

            pub const Immediate = struct {
                opcode: u8,
                value: u8,

                pub fn maxSize(_: @This(), _: *BinaryOutput) u16 {
                    return 2;
                }

                pub fn emit(
                    self: @This(),
                    _: *BinaryOutput,
                    writer: *std.Io.Writer,
                ) CompileError!void {
                    try writer.writeAll(&.{ self.opcode, self.value });
                }
            };

            pub const Absolute = struct {
                opcode: u8,
                addr: u16,

                pub fn maxSize(_: @This(), _: *BinaryOutput) u16 {
                    return 3;
                }

                pub fn emit(
                    self: @This(),
                    _: *BinaryOutput,
                    writer: *std.Io.Writer,
                ) CompileError!void {
                    try writer.writeAll(&.{ self.opcode, @truncate(self.addr) });
                    try writer.writeByte(@truncate(self.addr >> 8));
                }
            };

            pub const AddressedLiteral = struct {
                zero_opcode: u8,
                absolute_opcode: u8,
                addr: u16,

                pub fn opcode(self: @This()) u8 {
                    if (self.addr < 0x100) return self.zero_opcode;
                    return self.absolute_opcode;
                }

                pub fn maxSize(self: @This(), _: *BinaryOutput) u16 {
                    if (self.addr < 0x100) return 2;
                    return 3;
                }

                pub fn emit(
                    self: @This(),
                    _: *BinaryOutput,
                    writer: *std.Io.Writer,
                ) std.Io.Writer.Error!void {
                    try writer.writeAll(&.{ self.opcode(), @truncate(self.addr) });
                    if (self.addr < 0x100) return;
                    try writer.writeByte(@truncate(self.addr >> 8));
                }
            };

            pub const AddressedLabel = struct {
                zero_opcode: u8,
                absolute_opcode: u8,
                label: Node.Id,

                pub fn opcode(self: @This(), label_max_addr: u16) u8 {
                    if (label_max_addr < 0x100) return self.zero_opcode;
                    return self.absolute_opcode;
                }

                pub fn maxSize(self: @This(), ctx: *BinaryOutput) u16 {
                    const binary_output_label = ctx.findLabel(self.label) orelse return 3;
                    const label_max_addr = binary_output_label.label.max_addr;
                    if (label_max_addr < 0x100) return 2;
                    return 3;
                }

                pub fn emit(
                    self: @This(),
                    ctx: *BinaryOutput,
                    writer: *std.Io.Writer,
                ) CompileError!void {
                    const binary_output_label = ctx.findLabel(self.label) orelse {
                        const label_node = try ctx.ctx.getNodeById(self.label);
                        const label_source = try ctx.ctx.nodeSlice(self.label);
                        try ctx.ctx.reportDiagnostic(.err, label_node, "label not found: {s}", .{label_source});
                        return CompileError.LabelNotFound;
                    };
                    const label_addr = binary_output_label.label.max_addr;
                    try writer.writeAll(&.{ self.opcode(label_addr), @truncate(label_addr) });
                    if (label_addr < 0x100) return;
                    try writer.writeByte(@truncate(label_addr >> 8));
                }
            };

            pub const AbsoluteLabel = struct {
                opcode: u8,
                label: Node.Id,

                pub fn maxSize(_: @This(), _: *BinaryOutput) u16 {
                    return 3;
                }

                pub fn emit(
                    self: @This(),
                    ctx: *BinaryOutput,
                    writer: *std.Io.Writer,
                ) CompileError!void {
                    const binary_output_label = ctx.findLabel(self.label) orelse {
                        const label_node = try ctx.ctx.getNodeById(self.label);
                        const label_source = try ctx.ctx.nodeSlice(self.label);
                        try ctx.ctx.reportDiagnostic(.err, label_node, "label not found: {s}\nlabels:\n{f}", .{ label_source, formatRegisteredLabels(ctx) });
                        return CompileError.LabelNotFound;
                    };
                    const label_addr = binary_output_label.label.max_addr;
                    try writer.writeAll(&.{ self.opcode, @truncate(label_addr) });
                    try writer.writeByte(@truncate(label_addr >> 8));
                }
            };
        };

        fn formatRegisteredLabels(ctx: *BinaryOutput) struct {
            ctx: *BinaryOutput,
            pub fn format(
                self: @This(),
                writer: *std.Io.Writer,
            ) std.Io.Writer.Error!void {
                for (self.ctx.nodes.items) |node| {
                    switch (node) {
                        .label => |label| {
                            const label_node = self.ctx.ctx.getNodeById(label.identifierId()) catch |err| {
                                return writer.print("error getting label: {}", .{err});
                            };
                            const uri = (self.ctx.ctx.getNodeById(label_node.uri) catch |err| {
                                return writer.print("error getting label: {}", .{err});
                            }).type.source_file;
                            const label_source = self.ctx.ctx.nodeSlice(label.identifierId()) catch |err| {
                                return writer.print("error getting label: {}", .{err});
                            };
                            try writer.print("{s}:{f}: {s}", .{
                                uri,
                                label_node.range(),
                                label_source,
                            });
                        },
                        else => continue,
                    }
                }
            }
        } {
            return .{ .ctx = ctx };
        }

        pub const Label = struct {
            type: Type,
            max_addr: u16,

            pub fn identifierId(self: @This()) Node.Id {
                return switch (self.type) {
                    .node_id => |node_id| node_id,
                    .plus => |plus| plus,
                };
            }

            pub fn maxSize(_: @This(), _: *BinaryOutput) u16 {
                return 0;
            }

            pub fn emit(
                _: @This(),
                _: *BinaryOutput,
                _: *std.Io.Writer,
            ) CompileError!void {}

            pub const Type = union(enum) {
                node_id: Node.Id,
                plus: Node.Id,
            };
        };
    };

    pub const Breadcrumb = struct {
        id: usize,
        node_id: Node.Id,
        message: []const u8,

        pub fn deinit(self: *@This(), allocator: Allocator) void {
            allocator.free(self.message);
        }

        pub fn clone(self: *@This(), allocator: Allocator) Allocator.Error!@This() {
            var copy = self.*;
            copy.message = try allocator.dupe(u8, self.message);
            return copy;
        }

        pub fn format(
            self: @This(),
            writer: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            try writer.print("{s}", .{self.message});
        }
    };

    pub const Diagnostic = struct {
        inner: InnerDiagnostic,
        breadcrumbs: []const Breadcrumb,

        pub fn init(
            ctx: *CompilationContext,
            severity: Severity,
            node: Node,
            comptime fmt_: []const u8,
            args: anytype,
        ) CompileError!@This() {
            const breadcrumbs = try ctx.allocator.dupe(Breadcrumb, ctx.breadcrumbs.items);
            for (breadcrumbs) |*crumb| crumb.* = try crumb.clone(ctx.allocator);

            return .{
                .inner = .{
                    .uri = try CompilerFunctions.expectSourceFile(ctx, node.uri),
                    .message = try std.fmt.allocPrint(ctx.allocator, fmt_, args),
                    .severity = severity,
                    .range = node.range(),
                },
                .breadcrumbs = breadcrumbs,
            };
        }

        pub fn formatTerminal(
            self: @This(),
            terminal: fmt.Terminal,
        ) fmt.Terminal.Error!void {
            try terminal.print("{f}", .{self.inner});
        }

        const InnerDiagnostic = @import("diagnostic.zig").Diagnostic;
        pub const Severity = InnerDiagnostic.Severity;
    };
};

pub const CompilerFunctions = struct {
    const CIF = CompilerInternalFunctions;
    const w = Crumbler.wrapWithCrumb;

    pub const evaluateAsU8 = w(CIF.evaluateAsU8, "evaluateAsU8");
    pub const evaluateAsU16 = w(CIF.evaluateAsU16, "evaluateAsU16");
    pub const evaluateBinaryOperationAsU16 = w(CIF.evaluateBinaryOperationAsU16, "evaluateBinaryOperationAsU16");
    pub const evaluateBinaryOperationAsLabel = w(CIF.evaluateBinaryOperationAsLabel, "evaluateBinaryOperationAsLabel");
    pub const evaluateMemberAccessAsU16 = w(CIF.evaluateMemberAccessAsU16, "evaluateMemberAccessAsU16");
    pub const evaluateMemberAccessAsLabel = w(CIF.evaluateMemberAccessAsLabel, "evaluateMemberAccessAsLabel");
    pub const evaluateAsLabel = w(CIF.evaluateAsLabel, "evaluateAsLabel");
    pub const compileBinary = w(CIF.compileBinary, "compileBinary");
    pub const compileBlock = w(CIF.compileBlock, "compileBlock");
    pub const compileInstruction = w(CIF.compileInstruction, "compileInstruction");
    pub const compileExprU8 = w(CIF.compileExprU8, "compileExprU8");
    pub const compileExprU16 = w(CIF.compileExprU16, "compileExprU16");
    pub const compileIdentifier = w(CIF.compileIdentifier, "compileIdentifier");
    pub const compileEmit = w(CIF.compileEmit, "compileEmit");
    pub const compileScope = w(CIF.compileScope, "compileScope");
    pub const compileBinaryOp = w(CIF.compileBinaryOp, "compileBinaryOp");
    pub const compileLabel = w(CIF.compileLabel, "compileLabel");
    pub const compilePlus = w(CIF.compilePlus, "compilePlus");
    pub const compilePlusLabel = w(CIF.compilePlusLabel, "compilePlusLabel");
    pub const matchInstruction = w(CIF.matchInstruction, "matchInstruction");
    pub const matchDeclaration = w(CIF.matchDeclaration, "matchDeclaration");
    pub const expectIdentifier = w(CIF.expectIdentifier, "expectIdentifier");
    pub const expectSourceFile = w(CIF.expectSourceFile, "expectSourceFile");
    pub const expectString = w(CIF.expectString, "expectString");
    pub const expectScope = w(CIF.expectScope, "expectScope");
    pub const lookup = w(CIF.lookup, "lookup");
    pub const lookupExpect = CIF.lookupExpect;
};

const CompilerInternalFunctions = struct {
    const CF = CompilerFunctions;

    fn expectIdentifier(
        ctx: *CompilationContext,
        id: Node.Id,
    ) CompileError!struct { Node, Node.Identifier } {
        const node = ctx.tryGetNodeById(id) orelse return CompileError.NodeNotFound;
        return switch (node.type) {
            .identifier => |ident| .{ node, ident },
            else => {
                try ctx.reportDiagnostic(.err, node, "expected identifier, found: {t}", .{node.type});
                return CompileError.InvalidNodeType;
            },
        };
    }

    fn expectSourceFile(ctx: *CompilationContext, id: Node.Id) CompileError![]const u8 {
        const node = ctx.tryGetNodeById(id) orelse return CompileError.NodeNotFound;
        return switch (node.type) {
            .source_file => |s| s,
            else => CompileError.InvalidNodeType,
        };
    }

    fn expectString(ctx: *CompilationContext, id: Node.Id) CompileError![]const u8 {
        const node = ctx.tryGetNodeById(id) orelse return CompileError.NodeNotFound;
        return switch (node.type) {
            .string => |s| s,
            else => CompileError.InvalidNodeType,
        };
    }

    fn expectScope(ctx: *CompilationContext, id: Node.Id) CompileError!struct { Node, Node.Scope } {
        const node = ctx.tryGetNodeById(id) orelse return CompileError.NodeNotFound;
        return switch (node.type) {
            .scope => |s| .{ node, s },
            else => {
                // try ctx.reportDiagnostic(.err, node, "expected scope, found: {t}", .{node.type});
                return CompileError.InvalidNodeType;
            },
        };
    }

    fn lookup(
        ctx: *CompilationContext,
        node: Node,
        identifier: []const u8,
    ) CompileError!Binding {
        return try ctx.tryLookup(node, identifier) orelse {
            try ctx.reportDiagnostic(.err, node, "undefined identifier \"{s}\" in scope", .{identifier});
            return CompileError.UndefinedIdentifier;
        };
    }

    fn lookupExpect(
        ctx: *CompilationContext,
        node: Node,
        identifier: []const u8,
        comptime T: type,
    ) CompileError!struct { Node, T } {
        const tag: std.meta.Tag(Node.Type) = comptime for (std.meta.fields(Node.Type)) |field| {
            if (field.type == T) break std.meta.stringToEnum(std.meta.Tag(Node.Type), field.name).?;
        } else @compileError("invalid node type " ++ @typeName(T));

        const result =
            brk: switch (try ctx.tryLookupShallow(node, identifier)) {
                .exhausted_search => {
                    try ctx.reportDiagnostic(.err, node, "undefined identifier \"{s}\" in scope", .{identifier});
                    return CompileError.UndefinedIdentifier;
                },
                .parent_scope_node => |parent_node| CF.lookupExpect(
                    ctx,
                    parent_node,
                    identifier,
                    T,
                ),
                .binding => |binding| {
                    const binding_node = try ctx.getNodeById(binding.rhs);
                    break :brk switch (node.type) {
                        tag => |s| .{ binding_node, s },
                        else => {
                            const scope_source = try ctx.nodeSlice(binding_node.scope);
                            try ctx.reportDiagnostic(
                                .err,
                                node,
                                "expected {t}, found: {t}\nin scope: {f}",
                                .{ tag, node.type, formatScope(
                                    scope_source,
                                    binding.scope,
                                ) },
                            );
                            break :brk CompileError.InvalidNodeType;
                        },
                    };
                },
            };

        return Crumbler.crumbler("lookupExpect_" ++ @typeName(T), ctx, node, result);
    }

    const ScopeFormatter = struct {
        scope_source: []const u8,
        scope: Node.Scope,

        pub fn init(scope_source: []const u8, scope: Node.Scope) @This() {
            return .{ .scope_source = scope_source, .scope = scope };
        }

        pub fn format(
            self: @This(),
            writer: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            try writer.print("source: {s}\n", .{self.scope_source});
            try writer.writeAll("bindings: {\n");
            var it = self.scope.map.iterator();
            while (it.next()) |entry| try writer.print("  {s} = {}\n", .{
                entry.key_ptr.*,
                entry.value_ptr.*,
            });
            try writer.writeAll("}\n");
        }
    };

    fn formatScope(scope_source: []const u8, scope: Node.Scope) ScopeFormatter {
        return .init(scope_source, scope);
    }

    fn evaluateAsU8(
        ctx: *CompilationContext,
        node_id: Node.Id,
    ) CompileError!u8 {
        const node = try ctx.getNodeById(node_id);

        return switch (node.type) {
            .expr_u8 => |expr_u8| try expr_u8.evaluate(ctx),
            else => {
                try ctx.reportDiagnostic(.err, node, "expected u8, found: {t}", .{node.type});
                return CompileError.InvalidNodeType;
            },
        };
    }

    fn evaluateAsU16(
        ctx: *CompilationContext,
        node_id: Node.Id,
    ) CompileError!u16 {
        const node = try ctx.getNodeById(node_id);

        return switch (node.type) {
            .expr_u16 => |expr_u16| expr_u16.evaluate(ctx),
            .binary_operation => |binary_op| CF.evaluateBinaryOperationAsU16(ctx, node, binary_op),
            else => {
                try ctx.reportDiagnostic(.err, node, "expected u16, found: {t}", .{node.type});
                return CompileError.InvalidNodeType;
            },
        };
    }

    fn evaluateBinaryOperationAsU16(
        ctx: *CompilationContext,
        node: Node,
        binary_op: Node.BinaryOperation,
    ) CompileError!u16 {
        return switch (binary_op.op) {
            .member_access => CF.evaluateMemberAccessAsU16(ctx, node, binary_op),
            else => {
                try ctx.reportDiagnostic(.err, node, "expected u16, found: {t}", .{node.type});
                return CompileError.InvalidNodeType;
            },
        };
    }

    fn evaluateBinaryOperationAsLabel(
        ctx: *CompilationContext,
        node: Node,
        binary_op: Node.BinaryOperation,
    ) CompileError!Node.Id {
        return switch (binary_op.op) {
            .member_access => CF.evaluateMemberAccessAsLabel(ctx, node, binary_op),
            else => {
                try ctx.reportDiagnostic(.err, node, "expected label, found: {t}", .{node.type});
                return CompileError.InvalidNodeType;
            },
        };
    }

    fn evaluateMemberAccessAsU16(
        ctx: *CompilationContext,
        node: Node,
        member_access: Node.BinaryOperation,
    ) CompileError!u16 {
        const rhs_id = try CF.evaluateMemberAccessAsLabel(ctx, node, member_access);
        return CF.evaluateAsU16(ctx, rhs_id);
    }

    fn evaluateMemberAccessAsLabel(
        ctx: *CompilationContext,
        node: Node,
        member_access: Node.BinaryOperation,
    ) CompileError!Node.Id {
        const lhs_node, const lhs_identifier = try Crumbler.crumbler(
            "lhs",
            ctx,
            node,
            CF.expectIdentifier(ctx, member_access.lhs),
        );
        const rhs_scope, _ = try Crumbler.crumbler(
            "lhs",
            ctx,
            node,
            CF.lookupExpect(ctx, lhs_node, lhs_identifier, Node.Scope),
        );
        _, const rhs_identifier = try Crumbler.crumbler(
            "rhs",
            ctx,
            node,
            CF.expectIdentifier(ctx, member_access.rhs),
        );
        const binding = try CF.lookup(ctx, rhs_scope, rhs_identifier);
        return binding.lhs;
    }

    fn evaluateAsLabel(
        ctx: *CompilationContext,
        node_id: Node.Id,
    ) CompileError!usize {
        const node = try ctx.getNodeById(node_id);

        return switch (node.type) {
            .identifier => |s| (try CF.lookup(ctx, node, s)).lhs,
            .plus => node_id,
            .binary_operation => |s| CF.evaluateBinaryOperationAsLabel(ctx, node, s),
            else => {
                try ctx.reportDiagnostic(.err, node, "expected label, found: {t}", .{node.type});
                return CompileError.InvalidNodeType;
            },
        };
    }
    fn compileBinary(
        ctx: *CompilationContext,
        _: Node,
        binary: Node.BinaryDecl,
    ) CompileError!CompilationResult {
        return compile(ctx, binary.node);
    }

    fn compileBlock(
        ctx: *CompilationContext,
        _: Node,
        block: Node.Block,
    ) CompileError!CompilationResult {
        var result: CompilationResult = .empty;

        for (block.children) |child| {
            try result.merge(ctx.allocator, try compile(ctx, child));
        }

        return result;
    }

    fn compileInstruction(
        ctx: *CompilationContext,
        _: Node,
        instr: Node.Instruction,
    ) CompileError!CompilationResult {
        switch (instr) {
            .lda_immediate => |s| {
                try ctx.appendBinaryOutput(.{ .instruction = .{ .immediate = .{
                    .opcode = @TypeOf(s).opcode,
                    .value = try s.value.evaluate(ctx),
                } } });
            },
            // .lda_literal_addr => |s| {
            //     try ctx.appendBinaryOutput(.{ .instruction = .{ .addressed_literal = .{
            //         .zero_opcode = @TypeOf(s).zero_opcode,
            //         .absolute_opcode = @TypeOf(s).absolute_opcode,
            //         .addr = s.addr,
            //     } } });
            // },
            .lda_label => |s| {
                try ctx.appendBinaryOutput(.{ .instruction = .{ .addressed_label = .{
                    .zero_opcode = @TypeOf(s).zero_opcode,
                    .absolute_opcode = @TypeOf(s).absolute_opcode,
                    .label = try CF.evaluateAsLabel(ctx, s.label),
                } } });
            },
            .jmp_literal => |s| {
                try ctx.appendBinaryOutput(.{ .instruction = .{ .absolute = .{
                    .opcode = @TypeOf(s).opcode,
                    .addr = try s.addr.evaluate(ctx),
                } } });
            },
            .jmp_label => |s| {
                try ctx.appendBinaryOutput(.{ .instruction = .{ .absolute_label = .{
                    .opcode = @TypeOf(s).opcode,
                    .label = try CF.evaluateAsLabel(ctx, s.label),
                } } });
            },
        }

        return .empty;
    }

    fn compileExprU8(
        ctx: *CompilationContext,
        _: Node,
        expr_u8: Node.ExprU8,
    ) CompileError!CompilationResult {
        const bytes = try ctx.allocator.alignedAlloc(u8, null, 1);
        switch (expr_u8) {
            .literal => |literal| bytes[0] = literal,
        }
        try ctx.appendBinaryOutput(.{ .bytes = bytes });

        return .empty;
    }

    fn compileExprU16(
        ctx: *CompilationContext,
        _: Node,
        expr_u16: Node.ExprU16,
    ) CompileError!CompilationResult {
        const bytes = try ctx.allocator.alignedAlloc(u8, null, 2);
        switch (expr_u16) {
            .literal => |literal| {
                bytes[0] = @intCast(literal & 0x00FF);
                bytes[1] = @intCast((literal & 0xFF00) >> 8);
            },
        }
        try ctx.appendBinaryOutput(.{ .bytes = bytes });

        return .empty;
    }

    fn compileIdentifier(
        ctx: *CompilationContext,
        node: Node,
        ident: Node.Identifier,
    ) CompileError!CompilationResult {
        const binding = try CF.lookup(ctx, node, ident);
        // TODO: check this out, seems like a bug
        return compile(ctx, binding.rhs);
    }

    fn compileEmit(
        ctx: *CompilationContext,
        node: Node,
        emit: Node.Emit,
    ) CompileError!CompilationResult {
        _, const identifier = try CF.expectIdentifier(ctx, emit.node);
        const label_id = (try CF.lookup(ctx, node, identifier)).lhs;
        try ctx.appendBinaryOutput(.{ .label = .{
            .type = .{ .node_id = label_id },
            .max_addr = try ctx.binaryOutputCursor(),
        } });
        return compile(ctx, emit.node);
    }

    fn compileScope(
        ctx: *CompilationContext,
        _: Node,
        scope: Node.Scope,
    ) CompileError!CompilationResult {
        return compile(ctx, scope.inner);
    }

    fn compileBinaryOp(
        ctx: *CompilationContext,
        node: Node,
        binary_op: Node.BinaryOperation,
    ) CompileError!CompilationResult {
        if (try CF.matchInstruction(ctx, node, binary_op)) |instr| {
            return CF.compileInstruction(ctx, node, instr);
        } else if (try CF.matchDeclaration(ctx, node, binary_op)) |decl| {
            const label_id = (try CF.lookup(ctx, node, decl.identifier)).lhs;
            try ctx.appendBinaryOutput(.{ .label = .{
                .type = .{ .node_id = label_id },
                .max_addr = try ctx.binaryOutputCursor(),
            } });
            return compile(ctx, decl.value);
        } else {
            return CompileError.NotYetImplemented;
        }
    }

    fn compileLabel(
        ctx: *CompilationContext,
        _: Node,
        label: Node.Label,
    ) CompileError!CompilationResult {
        try ctx.appendBinaryOutput(.{ .label = .{
            .type = .{ .node_id = label.identifier },
            .max_addr = try ctx.binaryOutputCursor(),
        } });
        return .empty;
    }

    fn compilePlus(
        _: *CompilationContext,
        _: Node,
        _: Node.Plus,
    ) CompileError!CompilationResult {
        return .empty;
    }

    fn compilePlusLabel(
        ctx: *CompilationContext,
        _: Node,
        plus_label: Node.PlusLabel,
    ) CompileError!CompilationResult {
        try ctx.appendBinaryOutput(.{ .label = .{
            .type = .{ .plus = plus_label },
            .max_addr = try ctx.binaryOutputCursor(),
        } });
        return .empty;
    }

    fn matchInstruction(
        ctx: *CompilationContext,
        node: Node,
        binary_op: Node.BinaryOperation,
    ) CompileError!?Node.Instruction {
        const identifier = try ctx.tryExpectIdentifier(binary_op.lhs) orelse return null;

        if (std.mem.eql(u8, identifier, "a")) {
            return switch (binary_op.op) {
                .assign => {
                    const rhs_node = try ctx.getNodeById(binary_op.rhs);
                    return switch (rhs_node.type) {
                        .expr_u8 => .{ .lda_immediate = .{
                            .value = .{ .literal = try CF.evaluateAsU8(ctx, binary_op.rhs) },
                        } },
                        .identifier, .binary_operation => .{ .lda_label = .{
                            .label = rhs_node.id,
                        } },
                        else => {
                            try ctx.reportDiagnostic(
                                .err,
                                node,
                                "expected u8 or identifier, found: {t}",
                                .{rhs_node.type},
                            );
                            return CompileError.InvalidInstruction;
                        },
                    };
                },
                else => {
                    try ctx.reportDiagnostic(.err, node, "invalid instruction", .{});
                    return CompileError.InvalidInstruction;
                },
            };
        } else if (std.mem.eql(u8, identifier, "pc")) {
            return switch (binary_op.op) {
                .assign => {
                    const rhs_node = try ctx.getNodeById(binary_op.rhs);
                    return switch (rhs_node.type) {
                        .expr_u16 => .{ .jmp_literal = .{
                            .addr = .{ .literal = try CF.evaluateAsU16(ctx, binary_op.rhs) },
                        } },
                        .identifier, .binary_operation, .plus => .{ .jmp_label = .{
                            .label = rhs_node.id,
                        } },
                        else => {
                            try ctx.reportDiagnostic(
                                .err,
                                node,
                                "expected u16 or identifier, found: {t}",
                                .{rhs_node.type},
                            );
                            return CompileError.InvalidInstruction;
                        },
                    };
                },
                else => {
                    try ctx.reportDiagnostic(.err, node, "invalid instruction", .{});
                    return CompileError.InvalidInstruction;
                },
            };
        }

        return null;
    }

    const Declaration = struct {
        identifier: Node.Identifier,
        value: Node.Id,
    };

    fn matchDeclaration(
        ctx: *CompilationContext,
        _: Node,
        binary_op: Node.BinaryOperation,
    ) CompileError!?Declaration {
        if (binary_op.op != .assign) return null;
        const identifier = try ctx.tryExpectIdentifier(binary_op.lhs) orelse return null;

        return .{
            .identifier = identifier,
            .value = binary_op.rhs,
        };
    }
};

pub const CompileAction = union(enum) {
    virtual: Virtual,
    create_binary_file: CreateBinaryFile,

    pub const Virtual = struct {
        node: Node.Id,

        pub fn format(
            self: @This(),
            writer: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            try writer.print("bin virtual id:{}", .{self.node});
        }
    };

    pub const CreateBinaryFile = struct {
        node: Node.Id,
        file_path: Node.Id,

        pub fn format(
            self: @This(),
            writer: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            try writer.print("bin file_path:{} id:{}", .{ self.file_path, self.node });
        }
    };

    pub fn format(
        self: @This(),
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        switch (self) {
            inline else => |s| try writer.print("{f}", .{s}),
        }
    }
};

pub const CompilationResult = struct {
    actions: std.ArrayList(CompileAction) = .empty,

    pub const empty = @This(){};

    pub fn init(
        allocator: Allocator,
        actions: []const CompileAction,
    ) !@This() {
        return .{
            .actions = .fromOwnedSlice(try allocator.dupe(CompileAction, actions)),
        };
    }

    pub fn merge(
        self: *CompilationResult,
        allocator: Allocator,
        other: CompilationResult,
    ) !void {
        try self.actions.appendSlice(allocator, other.actions.items);
    }
};

pub fn precompile(
    ctx: *CompilationContext,
    node_id: Node.Id,
) CompileError!CompilationResult {
    const node = ctx.tryGetNodeById(node_id) orelse return CompileError.NodeNotFound;

    return switch (node.type) {
        .binary_decl => |binary| precompileBinary(ctx, node, binary),
        .block => |block| precompileBlock(ctx, node, block),
        .binary_operation => |binary_op| precompileBinaryOp(ctx, node, binary_op),
        .scope => |scope| precompileScope(ctx, node, scope),
        .emit => |emit| precompileEmit(ctx, node, emit),
        .label => |label| precompileLabel(ctx, node, label),
        .instruction,
        .identifier,
        .expr_u8,
        .expr_u16,
        .string,
        .declaration,
        .source_file,
        .plus,
        .plus_label,
        => .empty,
    };
}

pub fn precompileBlock(
    ctx: *CompilationContext,
    _: Node,
    block: Node.Block,
) CompileError!CompilationResult {
    var result: CompilationResult = .empty;

    for (block.children) |child| {
        try result.merge(ctx.allocator, try precompile(ctx, child));
    }

    return result;
}

pub fn precompileBinary(
    ctx: *CompilationContext,
    node: Node,
    binary: Node.BinaryDecl,
) CompileError!CompilationResult {
    var inner_result = try precompile(ctx, binary.node);

    try inner_result.merge(ctx.allocator, switch (binary.target) {
        .virtual => try .init(
            ctx.allocator,
            &.{.{ .virtual = .{ .node = node.id } }},
        ),
        .file => |file_path| try .init(
            ctx.allocator,
            &.{.{ .create_binary_file = .{
                .node = node.id,
                .file_path = file_path,
            } }},
        ),
    });

    return inner_result;
}

pub fn precompileBinaryOp(
    ctx: *CompilationContext,
    node: Node,
    binary_op: Node.BinaryOperation,
) CompileError!CompilationResult {
    if (binary_op.op != .assign) return .empty;

    if (try CompilerFunctions.matchInstruction(ctx, node, binary_op)) |_| return .empty;
    const decl = try CompilerFunctions.matchDeclaration(ctx, node, binary_op) orelse return .empty;
    const identifier = decl.identifier;
    _, const scope = try CompilerFunctions.expectScope(ctx, node.scope);

    if (scope.map.contains(identifier)) {
        try ctx.reportDiagnostic(.err, node, "duplicate binding of identifier \"{s}\"", .{identifier});
        return CompileError.DuplicateBinding;
    }

    const rhs_result = try precompile(ctx, binary_op.rhs);

    try scope.map.put(ctx.allocator, identifier, .{
        .lhs = binary_op.lhs,
        .rhs = binary_op.rhs,
    });

    return rhs_result;
}

pub fn precompileScope(
    ctx: *CompilationContext,
    _: Node,
    scope: Node.Scope,
) CompileError!CompilationResult {
    return precompile(ctx, scope.inner);
}

pub fn precompileEmit(
    ctx: *CompilationContext,
    node: Node,
    emit: Node.Emit,
) CompileError!CompilationResult {
    const identifier = try ctx.tryExpectIdentifier(emit.node) orelse return .empty;
    _, const scope = try CompilerFunctions.expectScope(ctx, node.scope);

    if (scope.labels.contains(identifier)) {
        try ctx.reportDiagnostic(.err, node, "duplicate emit of identifier \"{s}\"", .{identifier});
        return CompileError.DuplicateBinding;
    }

    try scope.labels.put(ctx.allocator, identifier, {});

    return .empty;
}

pub fn precompileLabel(
    ctx: *CompilationContext,
    node: Node,
    label: Node.Label,
) CompileError!CompilationResult {
    const identifier = try ctx.tryExpectIdentifier(label.identifier) orelse return .empty;
    _, const scope = try CompilerFunctions.expectScope(ctx, node.scope);

    try scope.map.put(ctx.allocator, identifier, .{
        .lhs = label.identifier,
        .rhs = node.id,
    });

    if (scope.labels.contains(identifier)) {
        try ctx.reportDiagnostic(.err, node, "duplicate emit of identifier \"{s}\"", .{identifier});
        return CompileError.DuplicateBinding;
    }

    try scope.labels.put(ctx.allocator, identifier, {});

    return .empty;
}

pub fn compile(
    ctx: *CompilationContext,
    node_id: Node.Id,
) CompileError!CompilationResult {
    const node = ctx.tryGetNodeById(node_id) orelse return CompileError.NodeNotFound;
    const CF = CompilerFunctions;

    return switch (node.type) {
        .binary_decl => |binary| CF.compileBinary(ctx, node, binary),
        .block => |block| CF.compileBlock(ctx, node, block),
        .instruction => |instr| CF.compileInstruction(ctx, node, instr),
        .expr_u8 => |expr_u8| CF.compileExprU8(ctx, node, expr_u8),
        .expr_u16 => |expr_u16| CF.compileExprU16(ctx, node, expr_u16),
        .identifier => |ident| CF.compileIdentifier(ctx, node, ident),
        .emit => |emit| CF.compileEmit(ctx, node, emit),
        .scope => |scope| CF.compileScope(ctx, node, scope),
        .binary_operation => |binary_op| CF.compileBinaryOp(ctx, node, binary_op),
        .label => |label| CF.compileLabel(ctx, node, label),
        .plus => |plus| CF.compilePlus(ctx, node, plus),
        .plus_label => |plus_label| CF.compilePlusLabel(ctx, node, plus_label),
        .declaration => {
            try ctx.reportDiagnostic(.err, node, "node type {t} not yet implemented", .{node.type});
            return CompileError.NotYetImplemented;
        },
        .string => CompileError.ComptimeEncountered,
        .source_file => CompileError.InvalidNodeType,
    };
}

const crumb_labels = .{
    .expectSourceFile = "expecting source file in",
    .expectIdentifier = "expecting identifier in",
    .expectScope = "expecting scope in",
    .expectString = "expecting string in",
    .lookup = "looking up",
    .@"lookupExpect_ast.Node.Scope" = "looking up as scope in",
    .compileBinary = "evaluating a binary declaration in",
    .compileBlock = "evaluating a block in",
    .compileInstruction = "evaluating an instruction in",
    .compileExprU8 = "evaluating an expr u8 in",
    .compileExprU16 = "evaluating an expr u16 in",
    .compileIdentifier = "evaluating an identifier in",
    .compileEmit = "evaluating an emit in",
    .compileScope = "evaluating a scope in",
    .compileBinaryOp = "evaluating a binary operation in",
    .compileLabel = "evaluating a label declaration in",
    .compilePlus = "evaluating an anonymous label in",
    .compilePlusLabel = "evaluating an anonymous label declaration in",
    .matchInstruction = "matching instruction on",
    .matchDeclaration = "matching declaration on",
    .evaluateAsU8 = "evaluating as a u8 in",
    .evaluateAsU16 = "evaluating as a u16 in",
    .evaluateBinaryOperationAsU16 = "evaluating a binary operation as a u16 in",
    .evaluateBinaryOperationAsLabel = "evaluating a binary operation as a label in",
    .evaluateMemberAccessAsU16 = "evaluating a member access as a u16 in",
    .evaluateMemberAccessAsLabel = "evaluating a member access as a label in",
    .evaluateAsLabel = "evaluating as a label in",
    .lhs = "evaluating as the left-hand side in",
    .rhs = "evaluating as the right-hand side in",
};

pub const CompileError = error{
    BinaryOutputFileNotFound,
    ComptimeEncountered,
    InvalidNodeType,
    DuplicateBinding,
    EmitWhileNoOutputFile,
    NodeNotFound,
    NotYetImplemented,
    ScopeNotFound,
    UndefinedIdentifier,
    InvalidInstruction,
    LabelNotFound,
} || std.mem.Allocator.Error || ReaderContainer.Error || std.Io.Writer.Error;

pub fn writeBinaryOutput(
    _: *CompilationContext,
    binary_output: *CompilationContext.BinaryOutput,
    writer: *std.Io.Writer,
) !void {
    for (binary_output.nodes.items) |output_node| {
        try output_node.emit(binary_output, writer);

        // switch (output_node) {
        //     .bytes => |bytes| try writer.writeAll(bytes),
        //     .instruction => |instr| {
        //         switch (instr) {
        //             .lda_immediate => |lda_immediate| {
        //                 try writer.writeByte(@TypeOf(lda_immediate).opcode);
        //                 try writer.writeByte(try lda_immediate.value.evaluate(ctx));
        //             },
        //             .jmp_absolute => |jmp_absolute| {
        //                 try writer.writeByte(@TypeOf(jmp_absolute).opcode);
        //                 const addr = try jmp_absolute.addr.evaluate(ctx);
        //                 try writer.writeByte(@truncate(addr));
        //                 try writer.writeByte(@truncate(addr >> 8));
        //             },
        //         }
        //     },
        // }

        try writer.flush();
    }
}

pub fn executeCompilerActions(
    ctx: *CompilationContext,
    result: CompilationResult,
) ExecuteError!void {
    for (result.actions.items) |action| {
        if (action != .virtual) continue;
        try executeVirtual(ctx, action.virtual);
    }

    for (result.actions.items) |action| {
        if (action != .create_binary_file) continue;
        try executeCreateBinaryFile(ctx, action.create_binary_file);
    }
}

pub fn executeVirtual(
    ctx: *CompilationContext,
    action: CompileAction.Virtual,
) ExecuteError!void {
    ctx.output_file = null;
    _ = try compile(ctx, action.node);
}

pub fn executeCreateBinaryFile(
    ctx: *CompilationContext,
    action: CompileAction.CreateBinaryFile,
) ExecuteError!void {
    const file_path = try CompilerFunctions.expectString(ctx, action.file_path);
    try ctx.stdio.stderr().print("creating binary file: {s}\n", .{file_path});

    if (ctx.binary_file_map.contains(action.file_path)) {
        return ExecuteError.DuplicateOutputFile;
    }

    try ctx.binary_file_map.put(ctx.allocator, action.file_path, .init(ctx));
    ctx.output_file = action.file_path;

    _ = try compile(ctx, action.node);

    const file = try std.Io.Dir.cwd().createFile(ctx.io, file_path, .{});
    defer file.close(ctx.io);

    var write_buffer: [8]u8 = undefined;
    var file_writer = file.writer(ctx.io, &write_buffer);
    const writer = &file_writer.interface;

    const binary_file_output = ctx.binary_file_map.getPtr(action.file_path).?;
    try writeBinaryOutput(ctx, binary_file_output, writer);
}

pub const ExecuteError = error{
    NodeNotFound,
    DuplicateOutputFile,
    DuplicateVirtualNode,
} || CompileError || std.Io.File.OpenError || std.Io.Writer.Error;

const Crumbler = struct {
    fn crumbler(
        comptime crumble_label_name: []const u8,
        ctx: *CompilationContext,
        node_arg: anytype,
        result: anytype,
    ) @TypeOf(result) {
        const node_id = if (comptime @TypeOf(node_arg) == Node.Id) node_arg else node_arg.id;
        const crumb_id = try ctx.pushCrumb(node_id, @field(crumb_labels, crumble_label_name), .{});

        if (result) |success| {
            ctx.popCrumb(crumb_id);
            return success;
        } else |err| {
            return err;
        }
    }

    fn wrapWithCrumb(comptime f: anytype, comptime fn_name: []const u8) @TypeOf(f) {
        comptime {
            const F = @TypeOf(f);
            const R = @typeInfo(F).@"fn".return_type orelse void;
            const params = @typeInfo(F).@"fn".params;
            const NodeArg = params[1].type orelse void;
            const Arg = (if (params.len == 3) params[2].type else null) orelse void;

            if (params.len == 2) {
                return struct {
                    pub fn wrapped1(ctx: *CompilationContext, node_arg: NodeArg) R {
                        return crumbler(fn_name, ctx, node_arg, f(ctx, node_arg));
                    }
                }.wrapped1;
            } else if (params.len == 3) {
                return struct {
                    pub fn wrapped2(ctx: *CompilationContext, node_arg: NodeArg, arg: Arg) R {
                        return crumbler(fn_name, ctx, node_arg, f(ctx, node_arg, arg));
                    }
                }.wrapped2;
            } else {
                @compileError("invalid number of arguments for crumbling function: " ++ fn_name);
            }
        }
    }
};

pub const Binding = struct {
    lhs: Node.Id,
    rhs: Node.Id,
    scope: Node.Scope,
};
