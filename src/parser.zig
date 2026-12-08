const std = @import("std");
const Allocator = std.mem.Allocator;
const ast_mod = @import("ast.zig");
const Node = ast_mod.Node;
const Range = @import("tokenizer.zig").Range;
const Tokenizer = @import("tokenizer.zig").Tokenizer;
const Token = @import("tokenizer.zig").Token;
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const Location = @import("tokenizer.zig").Location;
const ReaderContainer = @import("reader-container.zig").ReaderContainer;

pub const Parser = struct {
    allocator: Allocator,
    reader_container: *ReaderContainer,
    breadcrumbs: std.ArrayList(Breadcrumb) = .empty,
    breadcrumb_depth: usize = 0,
    uri: Node.Id = undefined,

    // {{{ Snapshottable state
    scope_id: Node.Id = 0,
    node_id: Node.Id = 0,
    node_map: std.AutoHashMapUnmanaged(Node.Id, Node) = .empty,
    tokenizer: Tokenizer = undefined,
    peek_buffer: std.ArrayList(Token) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    marker: Token = .empty,
    last_token: Token = .empty,
    // }}}

    pub fn init(
        allocator: Allocator,
        reader_container: *ReaderContainer,
    ) @This() {
        return .{
            .allocator = allocator,
            .reader_container = reader_container,
        };
    }

    fn nextToken(self: *@This()) Error!Token {
        const next = brk: {
            if (self.peek_buffer.items.len > 0) {
                break :brk self.peek_buffer.orderedRemove(0);
            }

            break :brk try self.tokenizer.next();
        };

        self.last_token = next;

        return next;
    }

    fn peekToken(self: *@This()) Error!Token {
        if (self.peek_buffer.items.len > 0) {
            return self.peek_buffer.items[0];
        }

        const tok = try self.tokenizer.next();
        try self.peek_buffer.append(self.allocator, tok);

        return tok;
    }

    fn reportDiagnostic(
        self: *@This(),
        severity: Diagnostic.Severity,
        range: Range,
        comptime fmt: []const u8,
        args: anytype,
    ) Error!void {
        const uri = try self.getNodeAsSourceFile(self.uri);

        try self.diagnostics.append(self.allocator, .{
            .uri = uri,
            .message = try std.fmt.allocPrint(self.allocator, fmt, args),
            .severity = severity,
            .range = range,
        });
    }

    fn crumble(self: *@This(), comptime fmt: []const u8, args: anytype) !void {
        try self.breadcrumbs.append(self.allocator, .{
            .label = try std.fmt.allocPrint(self.allocator, fmt, args),
            .depth = self.breadcrumb_depth,
        });
    }

    fn incBreadcrumbDepth(self: *@This()) void {
        self.breadcrumb_depth += 1;
    }

    fn decBreadcrumbDepth(self: *@This()) void {
        self.breadcrumb_depth -= 1;
    }

    pub fn parse(
        self: *@This(),
        entry_uri: []const u8,
    ) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        const scope = self.pushScope();

        const entry_uri_node = try self.mkNode(.{ .source_file = entry_uri }, .empty);

        self.uri = entry_uri_node.id;
        const entry = try self.reader_container.request(entry_uri);
        errdefer self.reader_container.dispose(entry_uri);

        self.tokenizer = Tokenizer.init(self.allocator, &entry.interface);

        const start = try self.peekToken();

        const nodes = try self.parseNodes();
        const node_ids = try self.allocator.alloc(Node.Id, nodes.len);
        for (node_ids, nodes) |*node_id, node| node_id.* = node.id;

        const block_node = try self.mkNode(.{ .block = .{ .children = node_ids } }, start);

        return self.popScope(scope, block_node.id);
    }

    fn mark(self: *@This()) void {
        self.marker = self.last_token;
    }

    fn parseNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        self.mark();

        return self.parseOneOf(.{ parseMultiNode, parseSingleNode });
    }

    fn parseOneOf(self: *@This(), parsers: anytype) Error!Node {
        const start = try self.peekToken();

        return inline for (parsers) |parser| {
            if (try self.tryParse(parser)) |result| break result;
        } else {
            try self.reportDiagnostic(.err, start.range(), "expected expression, found: {t}", .{start.tag});
            return Error.UnexpectedToken;
        };
    }

    fn parseSingleNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        const tok = try self.peekToken();
        if (tok.tag == .eof) {
            try self.reportDiagnostic(.err, tok.range(), "expected expression, found eof", .{});
            return Error.UnexpectedEOF;
        }

        return switch (tok.tag) {
            .identifier => try self.parseIdentifierNode(),
            .number => try self.parseNumberNode(),
            .string => try self.parseStringNode(),
            .open_brace => try self.parseBlockNode(),
            .plus => try self.parsePlusNode(),
            else => {
                try self.reportDiagnostic(.err, tok.range(), "expected expression, found: {t}", .{tok.tag});
                return Error.UnexpectedToken;
            },
        };
    }

    fn parseMultiNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        return try self.parseBinaryOperationNode();
    }

    fn skipToNextLine(self: *@This(), cur_line: usize) Error!void {
        try self.crumble("{s}", .{@src().fn_name});

        while (true) {
            const tok = try self.peekToken();
            if (tok.tag == .eof) return;
            if (tok.start.line > cur_line) {
                return;
            }
            _ = try self.nextToken();
        }
    }

    fn tryParse(self: *@This(), f: anytype) !?brk: {
        const ErrorUnion = (switch (@typeInfo(@TypeOf(f))) {
            .@"fn" => |s| s.return_type,
            .pointer => |s| @typeInfo(s.child).@"fn".return_type,
            else => @compileError("Invalid input type " ++ @typeName(@TypeOf(f))),
        }) orelse void;
        break :brk @typeInfo(ErrorUnion).error_union.payload;
    } {
        const snapshot = try self.mkSnapshot();

        if (f(self)) |success| {
            return success;
        } else |err| {
            try snapshot.restore(self, err);
            return null;
        }
    }

    // fn parseInstruction(self: *@This()) Error!Node {
    //     try self.crumble("{s}", .{@src().fn_name});
    //     self.incBreadcrumbDepth();
    //     defer self.decBreadcrumbDepth();
    //
    //     const tok = try self.peekToken();
    //     if (tok.tag == .eof) {
    //         try self.reportDiagnostic(.err, tok.range(), "expected instruction, found eof", .{});
    //         return Error.UnexpectedEOF;
    //     }
    //
    //     return switch (tok.tag) {
    //         .identifier => {
    //             _ = try self.nextToken();
    //             if (std.mem.eql(u8, tok.lexeme, "a")) {
    //                 _ = try self.expectTag(.equal);
    //                 const value = try self.parseNode();
    //                 return try self.mkNode(.{ .instruction = .{
    //                     .lda_immediate = .{ .value = value.type.expr_u8 },
    //                 } });
    //             } else if (std.mem.eql(u8, tok.lexeme, "pc")) {
    //                 _ = try self.expectTag(.equal);
    //                 const value = try self.parseNode();
    //                 _ = value;
    //                 return try self.mkNode(.{ .instruction = .{
    //                     .jmp_absolute = .{ .addr = .{ .literal = 0 } },
    //                 } });
    //             } else return Error.UnexpectedToken;
    //         },
    //         else => Error.UnexpectedToken,
    //     };
    // }

    fn parseIdentifierNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        const identifier = try self.expectIdentifier();
        const start = identifier;

        if (std.mem.eql(u8, identifier.lexeme, "bin")) {
            return self.parseBinaryDeclarationNode();
        } else if (std.mem.eql(u8, identifier.lexeme, "emit")) {
            return self.parseEmitNode();
        }

        const identifier_node = try self.mkNode(.{ .identifier = identifier.lexeme }, start);

        const next_tok = try self.peekToken();
        if (next_tok.tag != .colon) return identifier_node;
        _ = try self.nextToken();

        return self.mkNode(.{ .label = .{ .identifier = identifier_node.id } }, start);
    }

    fn parseNumberNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        const number = try self.expectNumber();
        const start = number.tok;

        return switch (number.size()) {
            1 => self.mkNode(.{ .expr_u8 = .{ .literal = @intCast(number.value) } }, start),
            2 => self.mkNode(.{ .expr_u16 = .{ .literal = @intCast(number.value) } }, start),
            else => {
                std.log.err("Invalid number size; Expected 1 or 2 bytes, found: {} in number {}", .{ number.size(), number.value });
                return Error.InvalidNumber;
            },
        };
    }

    fn parseStringNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        const string = try self.expectString();
        const start = string.tok;
        return self.mkNode(.{ .string = string.string }, start);
    }

    fn parseBinaryDeclarationNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});

        const start = self.last_token;
        const tok = try self.nextToken();

        const target: Node.BinaryDecl.Target = switch (tok.tag) {
            .string => .{ .file = (try self.mkStringNode(tok)).id },
            .identifier => if (std.mem.eql(u8, "virtual", tok.lexeme)) .virtual else return Error.UnexpectedToken,
            else => return Error.UnexpectedToken,
        };

        self.incBreadcrumbDepth();
        const base_addr = try self.parseNode();
        const inner = try self.parseNode();
        self.decBreadcrumbDepth();

        return self.mkNode(.{ .binary_decl = .{
            .target = target,
            .base_address = base_addr.id,
            .node = inner.id,
        } }, start);
    }

    fn parseEmitNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        const start = self.last_token;
        const inner = try self.parseNode();

        return self.mkNode(.{ .emit = .{ .node = inner.id } }, start);
    }

    fn parseBinaryOperationNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        return try self._parseBinaryOperation(BinaryOpBinding.min_binding);
    }

    fn _parseBinaryOperation(self: *@This(), min_binding: usize) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        var lhs = try self.parseSingleNode();
        const start = lhs.start;

        while (try self.tryParse(expectBinaryOp)) |op| {
            const bin_op, const binding = BinaryOpBinding.get(op) catch |err| {
                try self.reportDiagnostic(.err, op.range(), "expected binary operator, found: {t}", .{op.tag});
                return err;
            };
            const lhs_binding, const rhs_binding = binding;
            if (lhs_binding < min_binding) {
                break;
            }

            const rhs = try self._parseBinaryOperation(rhs_binding);
            lhs = try self.mkNode(.{ .binary_operation = .{
                .op = bin_op,
                .lhs = lhs.id,
                .rhs = rhs.id,
            } }, start);
        }

        return lhs;
    }

    fn parseBlockNode(self: *@This()) Error!Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        const start = try self.expectTag(.open_brace);

        const scope = self.pushScope();

        const children = try self.parseNodes();
        const children_ids = try self.allocator.alloc(Node.Id, children.len);
        for (children_ids, children) |*child_id, child| child_id.* = child.id;

        _ = try self.expectTag(.close_brace);

        const block_node = try self.mkNode(.{ .block = .{ .children = children_ids } }, start);

        return self.popScope(scope, block_node.id);
    }

    fn parsePlusNode(self: *@This()) Error!Node {
        const start = try self.expectTag(.plus);
        const plus_node = try self.mkNode(.plus, start);
        if ((try self.peekToken()).tag != .colon) return plus_node;
        _ = try self.nextToken();
        return self.mkNode(.{ .plus_label = plus_node.id }, start);
    }

    fn parseNodes(self: *@This()) Error![]Node {
        try self.crumble("{s}", .{@src().fn_name});
        self.incBreadcrumbDepth();
        defer self.decBreadcrumbDepth();

        var nodes: std.ArrayList(Node) = .empty;

        while (try self.tryParse(parseNode)) |node| {
            try nodes.append(self.allocator, node);
        }

        return nodes.toOwnedSlice(self.allocator);
    }

    fn expectTag(self: *@This(), tag: Token.Tag) Error!Token {
        try self.crumble("{s} ({t})", .{ @src().fn_name, tag });

        const tok = try self.nextToken();
        if (tok.tag != tag) return Error.UnexpectedToken;
        return tok;
    }

    fn expectIdentifier(self: *@This()) Error!Token {
        try self.crumble("{s}", .{@src().fn_name});

        return self.expectTag(.identifier);
    }

    fn expectNumber(self: *@This()) Error!Number {
        try self.crumble("{s}", .{@src().fn_name});

        const tok = try self.expectTag(.number);

        if (tok.lexeme.len == 1) return .{
            .tok = tok,
            .base = 10,
            .value = tok.lexeme[0] - '0',
        };

        const mode = Tokenizer.NumberMode.fromSelector(tok.lexeme[1]).?;
        const base = mode.toBase();
        const value = try std.fmt.parseInt(usize, tok.lexeme, base);

        return .{ .tok = tok, .base = base, .value = value };
    }

    const String = struct {
        tok: Token,
        string: []const u8,
    };

    fn expectString(self: *@This()) Error!String {
        try self.crumble("{s}", .{@src().fn_name});

        const tok = try self.expectTag(.string);
        return .{
            .tok = tok,
            .string = stringTokenValue(tok),
        };
    }

    fn expectBinaryOp(self: *@This()) Error!Token {
        try self.crumble("{s}", .{@src().fn_name});

        const tok = try self.nextToken();

        return switch (tok.tag) {
            .equal, .dot => tok,
            else => {
                try self.reportDiagnostic(.err, tok.range(), "expected binary operator, found: {t}", .{tok.tag});
                return Error.UnexpectedToken;
            },
        };
    }

    fn stringTokenValue(token: Token) []const u8 {
        return token.lexeme[1 .. token.lexeme.len - 1];
    }

    const Number = struct {
        tok: Token,
        base: u5,
        value: usize,

        pub fn size(self: @This()) usize {
            if (self.value == 0) return 1;
            const f: f32 = @floatFromInt(self.value);
            return @ceil(@log2(f + 1) / 8.0);
        }
    };

    fn pushScope(self: *@This()) Node.Id {
        const prev_scope_id = self.scope_id;
        const new_scope_id = self.genNodeId();
        self.scope_id = new_scope_id;
        return prev_scope_id;
    }

    fn popScope(self: *@This(), prev_scope_id: Node.Id, inner_id: Node.Id) Error!Node {
        const new_scope_id = self.scope_id;
        self.scope_id = prev_scope_id;
        return self.mkScopeNode(new_scope_id, inner_id);
    }

    fn genNodeId(self: *@This()) Node.Id {
        const id = self.node_id;
        self.node_id += 1;
        return id;
    }

    fn mkNodeWithId(
        self: *@This(),
        id: Node.Id,
        node_type: Node.Type,
        start: Token,
    ) Error!Node {
        const node = Node{
            .uri = self.uri,
            .scope = self.scope_id,
            .id = id,
            .type = node_type,
            .start = start,
            .end = self.last_token,
        };

        try self.crumble("{s} ({f}) [{f}]", .{ @src().fn_name, node_type, node.range() });

        try self.node_map.put(self.allocator, node.id, node);

        return node;
    }

    fn mkNode(self: *@This(), node_type: Node.Type, start: Token) Error!Node {
        const id = self.genNodeId();
        return self.mkNodeWithId(id, node_type, start);
    }

    fn mkStringNode(self: *@This(), tok: Token) Error!Node {
        return self.mkNode(.{ .string = stringTokenValue(tok) }, tok);
    }

    fn mkScopeNode(self: *@This(), own_id: Node.Id, inner: Node.Id) Error!Node {
        const labels = try self.allocator.create(std.StringArrayHashMapUnmanaged(void));
        labels.* = .empty;
        const map = try self.allocator.create(std.StringHashMapUnmanaged(Node.Scope.Binding));
        map.* = .empty;
        const start = self.node_map.get(inner).?.start;
        return self.mkNodeWithId(own_id, .{ .scope = .{
            .labels = labels,
            .map = map,
            .inner = inner,
        } }, start);
    }

    pub fn mkSnapshot(self: *Parser) !Snapshot {
        try self.crumble("snapshot taken", .{});
        return .init(self.allocator, self);
    }

    fn getNodeAsSourceFile(self: *Parser, id: Node.Id) ![]const u8 {
        const node = self.node_map.get(id) orelse return Error.NodeNotFound;

        return switch (node.type) {
            .source_file => |s| s,
            else => Error.InvalidSourceFileNode,
        };
    }

    pub const Snapshot = struct {
        scope_id: Node.Id,
        node_id: Node.Id,
        reader_offset: u64,
        tokenizer_marker: Location,
        tokenizer_cursor: Location,
        peek_buffer: []const Token,
        diagnostics_len: usize,
        marker: Token,
        last_token: Token,

        pub fn init(allocator: Allocator, target: *Parser) !@This() {
            const uri = target.node_map.get(target.uri).?.type.source_file;
            const file_reader = try target.reader_container.request(uri);

            return .{
                .scope_id = target.scope_id,
                .node_id = target.node_id,
                .reader_offset = file_reader.logicalPos(),
                .tokenizer_marker = target.tokenizer.reader.marker,
                .tokenizer_cursor = target.tokenizer.reader.cursor,
                .peek_buffer = try allocator.dupe(Token, target.peek_buffer.items),
                .diagnostics_len = target.diagnostics.items.len,
                .marker = target.marker,
                .last_token = target.last_token,
            };
        }

        pub fn restore(self: @This(), target: *Parser, err: anyerror) !void {
            try target.crumble("restore snapshot (err: {})", .{err});
            if (target.diagnostics.items.len > self.diagnostics_len) {
                try target.crumble("discarded diagnostics:", .{});
                target.incBreadcrumbDepth();
                defer target.decBreadcrumbDepth();

                for (target.diagnostics.items[self.diagnostics_len..]) |d| {
                    try target.crumble("{f}", .{d});
                }
            }

            target.scope_id = self.scope_id;
            if (target.node_id > self.node_id) {
                for (self.node_id + 1..target.node_id) |node_id| {
                    _ = target.node_map.remove(node_id);
                }
                target.node_id = self.node_id;
            }
            target.diagnostics.shrinkRetainingCapacity(self.diagnostics_len);
            target.peek_buffer.clearRetainingCapacity();
            for (self.peek_buffer) |peek| target.peek_buffer.appendAssumeCapacity(peek);
            const uri = try target.getNodeAsSourceFile(target.uri);
            const file_reader = try target.reader_container.request(uri);
            try file_reader.seekTo(self.reader_offset);
            target.tokenizer.reader.marker = self.tokenizer_marker;
            target.tokenizer.reader.cursor = self.tokenizer_cursor;
            target.marker = self.marker;
            target.last_token = self.last_token;
        }
    };

    pub const Breadcrumb = struct {
        label: []const u8,
        depth: usize,

        const indentation_width = 2;

        pub fn format(
            self: @This(),
            writer: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            try writer.splatByteAll(' ', self.depth * indentation_width);
            try writer.print("{s}", .{self.label});
        }
    };

    const binary_op_precedence_list: BinaryOpBinding.PrecedenceList = &.{
        .init(.left, &.{.assign}),
        .init(.left, &.{ .add, .subtract }),
        .init(.left, &.{ .multiply, .divide }),
    };

    const BinaryOpBinding = struct {
        const min_binding: usize = 0;
        const BindingPowers = struct { usize, usize };
        const PrecedenceList = []const PrecedenceOperators;
        const PrecedenceOperators = struct {
            associativity: Associativity,
            operators: []const Node.BinaryOperation.BinaryOp,

            const Associativity = enum { left, right };

            fn init(
                associativity: Associativity,
                operators: []const Node.BinaryOperation.BinaryOp,
            ) @This() {
                return .{ .associativity = associativity, .operators = operators };
            }
        };
        const cached_binding_powers = calculateBindingPowers(binary_op_precedence_list);

        fn calculateBindingPowers(
            precedence_list: PrecedenceList,
        ) std.EnumArray(Node.BinaryOperation.BinaryOp, BindingPowers) {
            var map = std.EnumArray(Node.BinaryOperation.BinaryOp, BindingPowers).initUndefined();
            var cur = min_binding + 1;

            for (precedence_list) |ops| {
                const min = cur;
                const max = cur + 1;

                const binding_powers: BindingPowers = switch (ops.associativity) {
                    .left => .{ max, min },
                    .right => .{ min, max },
                };

                for (ops.operators) |op| {
                    map.set(op, binding_powers);
                }

                cur += 2;
            }

            return map;
        }

        fn get(op_tok: Token) Error!struct { Node.BinaryOperation.BinaryOp, BindingPowers } {
            const op: Node.BinaryOperation.BinaryOp = switch (op_tok.tag) {
                .equal => .assign,
                .plus => .add,
                .minus => .subtract,
                .star => .multiply,
                .forward_slash => .divide,
                .dot => .member_access,
                else => return Error.InvalidBinaryOperator,
            };

            const binding_powers = cached_binding_powers.get(op);

            return .{ op, binding_powers };
        }
    };

    pub const Error = error{
        UnexpectedToken,
        UnexpectedEOF,
        ExpectedMore,
        InvalidNumber,
        InvalidBinaryOperator,
        NodeNotFound,
        InvalidSourceFileNode,
    } || Allocator.Error || Tokenizer.Error || std.fmt.ParseIntError || ReaderContainer.Error || std.Io.File.SeekError;
};
