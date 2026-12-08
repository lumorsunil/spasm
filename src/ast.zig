const std = @import("std");
const CompilationContext = @import("compiler.zig").CompilationContext;
const Token = @import("tokenizer.zig").Token;
const Range = @import("tokenizer.zig").Range;

pub const Node = struct {
    uri: Id,
    scope: Id,
    id: Id,
    type: Type,
    start: Token,
    end: Token,

    pub fn range(self: @This()) Range {
        return .init(self.start.start, self.end.end);
    }

    pub fn isRoot(self: @This()) bool {
        return self.id == self.scope;
    }

    pub const Id = usize;

    pub const Type = union(enum) {
        expr_u8: ExprU8,
        expr_u16: ExprU16,
        instruction: Instruction,
        emit: Emit,
        block: Block,
        binary_decl: BinaryDecl,
        binary_operation: BinaryOperation,
        string: []const u8,
        identifier: Identifier,
        label: Label,
        plus: Plus,
        plus_label: PlusLabel,
        declaration: Declaration,
        source_file: []const u8,
        scope: Scope,

        pub fn format(
            self: @This(),
            writer: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            try writer.print("{t}:", .{self});
            try switch (self) {
                .string => |s| writer.print("\"{s}\"", .{s}),
                .identifier, .source_file => |s| writer.writeAll(s),
                inline else => |s| {
                    if (comptime std.meta.hasMethod(@TypeOf(s), "format")) {
                        try writer.print("{f}", .{s});
                    } else {
                        try writer.print("{any}", .{s});
                    }
                },
            };
        }
    };

    pub const Instruction = union(enum) {
        lda_immediate: struct {
            value: ExprU8,
            pub const mnemonic = "lda";
            pub const opcode = 0xA9;
        },
        lda_label: struct {
            label: Node.Id,
            pub const mnemonic = "lda";
            pub const zero_opcode = 0xA5;
            pub const absolute_opcode = 0xAD;
        },
        // lda_literal_addr: struct {
        //     addr: u16,
        //     pub const mnemonic = "lda";
        //     pub const zero_opcode = 0xA5;
        //     pub const absolute_opcode = 0xAD;
        // },
        jmp_literal: struct {
            addr: ExprU16,
            pub const mnemonic = "jmp";
            pub const opcode = 0x4C;
        },
        jmp_label: struct {
            label: Node.Id,
            pub const mnemonic = "jmp";
            pub const opcode = 0x4C;
        },
    };

    pub const ExprU8 = union(enum) {
        literal: u8,

        pub fn evaluate(self: @This(), ctx: *CompilationContext) !u8 {
            _ = ctx;
            return switch (self) {
                .literal => |s| s,
            };
        }
    };

    pub const ExprU16 = union(enum) {
        literal: u16,

        pub fn evaluate(self: @This(), ctx: *CompilationContext) !u16 {
            _ = ctx;
            return switch (self) {
                .literal => |s| s,
            };
        }
    };

    pub const Identifier = []const u8;

    pub const Label = struct {
        identifier: Id,
    };

    pub const Plus = void;

    pub const PlusLabel = Id;

    pub const Emit = struct {
        node: Id,
    };

    pub const Block = struct {
        children: []const Id,
    };

    pub const BinaryDecl = struct {
        target: Target,
        base_address: Id,
        node: Id,

        pub const Target = union(enum) {
            virtual,
            file: Id,
        };
    };

    pub const BinaryOperation = struct {
        op: BinaryOp,
        lhs: Id,
        rhs: Id,

        pub const BinaryOp = enum {
            assign,
            add,
            subtract,
            multiply,
            divide,
            member_access,

            pub fn format(
                self: @This(),
                writer: *std.Io.Writer,
            ) std.Io.Writer.Error!void {
                const s = switch (self) {
                    .assign => "=",
                    .add => "+",
                    .subtract => "-",
                    .multiply => "*",
                    .divide => "/",
                    .member_access => ".",
                };

                try writer.writeAll(s);
            }
        };
    };

    pub const Declaration = struct {
        identifier: []const u8,
        type_expr: Id,
        initializer: Id,
    };

    pub const Scope = struct {
        labels: *std.StringArrayHashMapUnmanaged(void),
        map: *std.StringHashMapUnmanaged(Binding),
        inner: Id,

        pub const Binding = struct {
            lhs: Id,
            rhs: Id,
        };
    };
};
