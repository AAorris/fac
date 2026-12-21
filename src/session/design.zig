//! A design: the decisions that shape a factory before it is committed, its
//! goals, passes, byproduct picks, sides, and place. A design file keeps
//! them as fac's state log keeps events: one command line a decision, in
//! order, and `undo` cancels the latest still in effect. Replay is pure, so
//! a person or an agent can edit the file and open it again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const map_point = @import("../core/map_point.zig");
const command = @import("../view/command.zig");
const Command = command.Command;

/// A byproduct pick: the item as typed, and its handling as
/// `--byproduct` takes it (`recycle+sink`); `--export` is `export`.
pub const Pick = struct { item: []const u8, handling: []const u8 };

pub const Design = struct {
    /// The goals' words, as `fac plan` takes them: `rip 5 rotor 4`.
    goal: []const []const u8 = &.{},
    passes: []const []const u8 = &.{},
    /// Items taken in, made elsewhere (`--import`), as typed.
    imports: []const []const u8 = &.{},
    picks: []const Pick = &.{},
    in: ?command.Side = null,
    out: ?command.Side = null,
    /// How its floor is laid out (`--pack`), kept with it once committed;
    /// null to lay it out as the world's floors are.
    pack: ?command.Placer = null,
    place: ?map_point.MapPoint = null,
    /// Where its box stands on the map, apart from the place its nodes are
    /// picked around; the place when none.
    stand: ?map_point.MapPoint = null,
    /// How it faces on the map, in degrees clockwise: 0, 90, 180, or 270.
    turn: u16 = 0,
    /// Which way its transport line runs from the place (`--toward`).
    /// With one, the box stands with fac's ingress at the place, facing
    /// along the line: `stand` and `turn` give way to it.
    toward: ?command.Toward = null,

    pub fn eql(a: Design, b: Design) bool {
        if (!eqlWords(a.goal, b.goal) or !eqlWords(a.passes, b.passes) or !eqlWords(a.imports, b.imports)) return false;
        if (a.picks.len != b.picks.len) return false;
        for (a.picks, b.picks) |x, y| {
            if (!std.ascii.eqlIgnoreCase(x.item, y.item) or !std.mem.eql(u8, x.handling, y.handling)) return false;
        }
        return a.in == b.in and a.out == b.out and a.pack == b.pack and std.meta.eql(a.place, b.place) and std.meta.eql(a.stand, b.stand) and a.turn == b.turn and std.meta.eql(a.toward, b.toward);
    }

    /// The words after `layout floor` or `state commit`: the goals, then a
    /// flag for each choice, the sides and packing last.
    pub fn args(d: Design, arena: Allocator) Allocator.Error![]const []const u8 {
        var words: std.ArrayList([]const u8) = .fromOwnedSlice(@constCast(try d.planArgs(arena)));
        if (d.in) |side| try words.appendSlice(arena, &.{ "--in", @tagName(side) });
        if (d.out) |side| try words.appendSlice(arena, &.{ "--out", @tagName(side) });
        if (d.pack) |placer| try words.appendSlice(arena, &.{ "--pack", @tagName(placer) });
        return words.items;
    }

    /// The words after `plan`: the goals, then a flag for each pass and pick
    /// and the line, and none for the sides, which only a floor has.
    pub fn planArgs(d: Design, arena: Allocator) Allocator.Error![]const []const u8 {
        var words: std.ArrayList([]const u8) = .empty;
        try words.appendSlice(arena, d.goal);
        for (d.passes) |item| try words.appendSlice(arena, &.{ "--pass", item });
        for (d.imports) |item| try words.appendSlice(arena, &.{ "--import", item });
        for (d.picks) |pick| try words.appendSlice(arena, &.{ "--byproduct", try arena.print("{s}={s}", .{ pick.item, pick.handling }) });
        if (d.toward) |t| try words.appendSlice(arena, &.{ "--toward", try arena.print("{f}", .{t}) });
        return words.items;
    }

    /// The design in a line: `rip 5; pass iron ore; water recycle+sink; in
    /// west; place -60,000 / -212,000; stand -59,000 / -212,000; turn 90`.
    pub fn summary(d: Design, arena: Allocator) Allocator.Error![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.append(arena, if (d.goal.len > 0) try std.mem.join(arena, " ", d.goal) else "no goal yet");
        for (d.passes) |item| try parts.append(arena, try arena.print("pass {s}", .{item}));
        for (d.imports) |item| try parts.append(arena, try arena.print("import {s}", .{item}));
        for (d.picks) |pick| try parts.append(arena, try arena.print("{s} {s}", .{ pick.item, pick.handling }));
        if (d.in) |side| try parts.append(arena, try arena.print("in {t}", .{side}));
        if (d.out) |side| try parts.append(arena, try arena.print("out {t}", .{side}));
        if (d.pack) |placer| try parts.append(arena, try arena.print("pack {t}", .{placer}));
        if (d.place) |p| try parts.append(arena, try arena.print("place {f}", .{p}));
        if (d.stand) |p| try parts.append(arena, try arena.print("stand {f}", .{p}));
        if (d.turn != 0) try parts.append(arena, try arena.print("turn {d}", .{d.turn}));
        if (d.toward) |t| try parts.append(arena, try arena.print("toward {f}", .{t}));
        return std.mem.join(arena, "; ", parts.items);
    }
};

fn eqlWords(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.ascii.eqlIgnoreCase(x, y)) return false;
    }
    return true;
}

pub const ReplayError = Allocator.Error || error{NothingToUndo};

/// The decisions still in effect, in order: each `undo` cancels the latest
/// one before it. `NothingToUndo` when an undo has nothing left.
pub fn effective(arena: Allocator, log: []const Command) ReplayError![]const Command {
    var kept: std.ArrayList(Command) = .empty;
    for (log) |c| {
        std.debug.assert(c.isDecision());
        if (c == .undo) {
            if (kept.items.len == 0) return error.NothingToUndo;
            kept.items.len -= 1;
        } else try kept.append(arena, c);
    }
    return kept.items;
}

/// What a log of decisions comes to.
pub fn replay(arena: Allocator, log: []const Command) ReplayError!Design {
    var d: Design = .{};
    var passes: std.ArrayList([]const u8) = .empty;
    var imports: std.ArrayList([]const u8) = .empty;
    var picks: std.ArrayList(Pick) = .empty;
    for (try effective(arena, log)) |c| switch (c) {
        .goal => |words| d.goal = words,
        .pass => |item| if (!contains(passes.items, item)) try passes.append(arena, item),
        .import => |item| if (!contains(imports.items, item)) try imports.append(arena, item),
        .@"export" => |item| try addPick(arena, &picks, .{ .item = item, .handling = "export" }),
        .byproduct => |text| {
            const at = std.mem.findScalar(u8, text, '=').?; // the parser checked
            try addPick(arena, &picks, .{ .item = text[0..at], .handling = text[at + 1 ..] });
        },
        .in => |side| d.in = side,
        .out => |side| d.out = side,
        .pack => |placer| d.pack = placer,
        .place => |p| d.place = p,
        .stand => |p| d.stand = p,
        .turn => |degrees| d.turn = degrees,
        .toward => |t| d.toward = if (t == .none) null else t,
        else => unreachable, // `effective` keeps decisions only
    };
    d.passes = passes.items;
    d.imports = imports.items;
    d.picks = picks.items;
    return d;
}

fn contains(items: []const []const u8, item: []const u8) bool {
    for (items) |have| {
        if (std.ascii.eqlIgnoreCase(have, item)) return true;
    }
    return false;
}

/// A later pick of the same item replaces the earlier.
fn addPick(arena: Allocator, picks: *std.ArrayList(Pick), new: Pick) Allocator.Error!void {
    for (picks.items) |*have| {
        if (std.ascii.eqlIgnoreCase(have.item, new.item)) {
            have.* = new;
            return;
        }
    }
    try picks.append(arena, new);
}

/// Reads a design file: a decision a line, `#` comments and blank lines
/// skipped. `BadLine` with `bad_line` set, counted from 1, when a line is
/// not a decision, and `NothingToUndo` with it set to the undo's line when
/// an undo has nothing left; nothing of such a file is used, as with the
/// state log.
pub fn parseFile(arena: Allocator, text: []const u8, bad_line: *usize) (Allocator.Error || error{ BadLine, NothingToUndo })![]const Command {
    var log: std.ArrayList(Command) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    // Decisions in effect so far, as `effective` counts them.
    var in_effect: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const c = command.parse(arena, line) catch |err| switch (err) {
            error.Empty => continue,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                bad_line.* = number;
                return error.BadLine;
            },
        };
        if (!c.isDecision()) {
            bad_line.* = number;
            return error.BadLine;
        }
        if (c == .undo) {
            if (in_effect == 0) {
                bad_line.* = number;
                return error.NothingToUndo;
            }
            in_effect -= 1;
        } else in_effect += 1;
        try log.append(arena, c);
    }
    return log.items;
}

/// Why a design file does not read, for `parseFile`'s error and line.
pub fn problem(arena: Allocator, path: []const u8, text: []const u8, err: error{ BadLine, NothingToUndo }, line: usize) Allocator.Error![]const u8 {
    return switch (err) {
        error.BadLine => arena.print("{s} line {d} is not a decision: '{s}'", .{ path, line, lineAt(text, line) }),
        error.NothingToUndo => arena.print("{s} line {d} is an undo with nothing left to undo", .{ path, line }),
    };
}

/// Line `number` of `text`, counted from 1, trimmed.
pub fn lineAt(text: []const u8, number: usize) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        if (n == number) return std.mem.trim(u8, line, " \t\r");
    }
    return "";
}

/// The first line of a new design file.
pub const header = "# fac design: a decision a line, in order; 'fac design <file>' replays it\n";

const testing = std.testing;

fn parseAll(arena: Allocator, lines: []const []const u8) ![]const Command {
    var log: std.ArrayList(Command) = .empty;
    for (lines) |line| try log.append(arena, try command.parse(arena, line));
    return log.items;
}

test "replay folds decisions; a later pick or side replaces the earlier" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try replay(a, try parseAll(a, &.{
        "goal rip 5",
        "pass iron ore",
        "pass Iron Ore",
        "import screws",
        "import Screws",
        "export water",
        "byproduct water=recycle+sink",
        "in north",
        "in west",
        "place 1,000 / 2,000",
        "goal rip 10",
    }));
    try testing.expectEqualStrings("rip 10; pass iron ore; import screws; water recycle+sink; in west; place 1,000 / 2,000", try d.summary(a));
    const words = try d.args(a);
    try testing.expectEqualStrings("rip 10 --pass iron ore --import screws --byproduct water=recycle+sink --in west", try std.mem.join(a, " ", words));
}

test "a turn is a decision: the last stands, a quarter turn is not a flag of the floor, and undo takes it back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const log = try parseAll(a, &.{ "goal rip 5", "place 1,000 / 2,000", "turn 90", "turn 270" });
    const d = try replay(a, log);
    try testing.expectEqual(@as(u16, 270), d.turn);
    try testing.expectEqualStrings("rip 5; place 1,000 / 2,000; turn 270", try d.summary(a));
    // The turn is the box's on the map: fac lays the floor out the same.
    try testing.expectEqualStrings("rip 5", try std.mem.join(a, " ", try d.args(a)));
    try testing.expectEqualStrings("rip 5", try std.mem.join(a, " ", try d.planArgs(a)));
    const undone = try replay(a, try parseAll(a, &.{ "goal rip 5", "turn 90", "turn 270", "undo" }));
    try testing.expectEqual(@as(u16, 90), undone.turn);
    const none = try replay(a, try parseAll(a, &.{ "goal rip 5", "turn 90", "undo" }));
    try testing.expectEqual(@as(u16, 0), none.turn);
    try testing.expectEqualStrings("rip 5", try none.summary(a));
    // Turning to where it already faces changes nothing.
    try testing.expect(none.eql(try replay(a, try parseAll(a, &.{ "goal rip 5", "turn 0" }))));
}

test "a line is a decision that plan, floor, and commit all take, and undo takes it back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try replay(a, try parseAll(a, &.{ "goal rip 5", "place 1,000 / 2,000", "toward best", "toward -40,000 / -140,000", "in north" }));
    try testing.expectEqualStrings("rip 5; in north; place 1,000 / 2,000; toward -40,000 / -140,000", try d.summary(a));
    try testing.expectEqualStrings("rip 5 --toward -40,000 / -140,000", try std.mem.join(a, " ", try d.planArgs(a)));
    try testing.expectEqualStrings("rip 5 --toward -40,000 / -140,000 --in north", try std.mem.join(a, " ", try d.args(a)));
    // No line: the box is placed by hand again.
    try testing.expect((try replay(a, try parseAll(a, &.{ "goal rip 5", "toward best", "toward none" }))).eql(try replay(a, try parseAll(a, &.{"goal rip 5"}))));
    const undone = try replay(a, try parseAll(a, &.{ "goal rip 5", "toward best", "toward 0 / 0", "undo" }));
    try testing.expectEqual(command.Toward.best, undone.toward.?);
    try testing.expectEqualStrings("rip 5 --toward best", try std.mem.join(a, " ", try undone.planArgs(a)));
}

test "planArgs carry the choices of the plan and not the sides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try replay(a, try parseAll(a, &.{ "goal rip 5", "pass iron ore", "byproduct water=recycle+sink", "in north", "out south" }));
    try testing.expectEqualStrings("rip 5 --pass iron ore --byproduct water=recycle+sink", try std.mem.join(a, " ", try d.planArgs(a)));
    try testing.expectEqualStrings("rip 5 --pass iron ore --byproduct water=recycle+sink --in north --out south", try std.mem.join(a, " ", try d.args(a)));
}

test "a packing is a decision the floor and commit take, and the plan does not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try replay(a, try parseAll(a, &.{ "goal rip 5", "pack spine", "in north", "pack anneal" }));
    try testing.expectEqual(command.Placer.anneal, d.pack.?);
    try testing.expectEqualStrings("rip 5; in north; pack anneal", try d.summary(a));
    try testing.expectEqualStrings("rip 5 --in north --pack anneal", try std.mem.join(a, " ", try d.args(a)));
    try testing.expectEqualStrings("rip 5", try std.mem.join(a, " ", try d.planArgs(a)));
    const undone = try replay(a, try parseAll(a, &.{ "goal rip 5", "pack spine", "pack anneal", "undo" }));
    try testing.expectEqual(command.Placer.spine, undone.pack.?);
    try testing.expect(!undone.eql(d));
    const none = try replay(a, try parseAll(a, &.{ "goal rip 5", "pack spine", "undo" }));
    try testing.expectEqual(@as(?command.Placer, null), none.pack);
}

test "undo cancels the latest decision still in effect, one at a time" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try replay(a, try parseAll(a, &.{ "goal rip 5", "pass iron ore", "in north", "undo", "undo" }));
    try testing.expect(d.eql(try replay(a, try parseAll(a, &.{"goal rip 5"}))));
    try testing.expectError(error.NothingToUndo, replay(a, try parseAll(a, &.{ "goal rip 5", "undo", "undo" })));
}

test "a design file names its bad line; a file's replay equals applying its lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bad: usize = 0;
    const log = try parseFile(a, header ++ "goal rip 5\n\n# comment\npass iron ore\r\n", &bad);
    try testing.expectEqual(@as(usize, 2), log.len);
    try testing.expectError(error.BadLine, parseFile(a, "goal rip 5\ncamera top\n", &bad));
    try testing.expectEqual(@as(usize, 2), bad);
    try testing.expectError(error.BadLine, parseFile(a, "goal rip\n", &bad));
    try testing.expectEqual(@as(usize, 1), bad);
    try testing.expectError(error.NothingToUndo, parseFile(a, "undo\n", &bad));
    // The undo's own line, not the file's last.
    try testing.expectError(error.NothingToUndo, parseFile(a, "goal rip 5\nundo\nundo\n# end\npass iron ore\n", &bad));
    try testing.expectEqual(@as(usize, 3), bad);
    try testing.expectEqualStrings("x.design line 3 is an undo with nothing left to undo", try problem(a, "x.design", "", error.NothingToUndo, bad));
    try testing.expectEqualStrings("x.design line 2 is not a decision: 'camera top'", try problem(a, "x.design", "goal rip 5\n camera top \n", error.BadLine, 2));
}

test "random bytes never crash the design reader" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0xde5194);
    const random = prng.random();
    const alphabet = " \n#'=-.,/0123456789abcdefgilnoprstuvwx";
    var text: [96]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintLessThan(usize, text.len);
        for (text[0..len]) |*ch| ch.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        var bad: usize = 0;
        const log = parseFile(arena.allocator(), text[0..len], &bad) catch continue; // a refusal is an answer
        _ = try replay(arena.allocator(), log);
    }
}
