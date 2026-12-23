// SPDX-License-Identifier: MPL-2.0

//! The course of a generation: what each receiver hears of it, and what it
//! leaves however it ends.

const std = @import("std");
const effects = @import("effects");

const scenes = @import("../scenes.zig");

const Bench = scenes.Bench;
const Scene = scenes.Scene;
const ann_side = scenes.ann_side;
const cy_side = scenes.cy_side;
const delta = scenes.delta;
const first = scenes.first;
const operator = scenes.operator;
const received = scenes.received;
const roomy = scenes.roomy;
const testing = std.testing;

test "a streamed generation reaches each receiver as it may see it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    const thought = try bench.report(generation, delta(0, .hidden, "She is early."));

    try testing.expectEqual(1, received(thought, operator, .@"generation.delta"));
    try testing.expectEqual(0, received(thought, ann_side, .@"generation.delta"));
    try testing.expectEqual(0, received(thought, cy_side, .@"generation.delta"));
    try testing.expectEqual(0, thought.records.len);

    const speech = try bench.report(generation, delta(1, .open, "Good "));

    try testing.expectEqual(1, received(speech, operator, .@"generation.delta"));
    try testing.expectEqual(1, received(speech, ann_side, .@"generation.delta"));

    // Ann does not see the thought, so the speech is her first part, and
    // no number is missing where the thought went by.
    const for_ann_delta = try first(speech, ann_side, .@"generation.delta");
    const for_operator_delta = try first(speech, operator, .@"generation.delta");
    const before = speech.deliveries[0].event.seq;

    try testing.expectEqual(0, for_ann_delta.part);
    try testing.expectEqual(1, for_operator_delta.part);

    _ = try bench.report(generation, delta(1, .open, "morning."));

    const done = try bench.report(generation, .finished);

    for (done.deliveries) |delivery| {
        if (delivery.connection != ann_side) continue;

        const expected: u64 = switch (delivery.event.body) {
            .@"node.added" => before + 1,
            else => before + 2,
        };

        try testing.expectEqual(expected, delivery.event.seq);
    }

    try testing.expectEqual(before + 1, done.records[0].seq);
    try testing.expectEqual(before + 2, done.records[1].seq);
    const for_operator = (try first(done, operator, .@"node.added")).node;
    const for_ann = (try first(done, ann_side, .@"node.added")).node;
    const finished = try first(done, operator, .@"generation.finished");

    try testing.expectEqual(2, for_operator.parts.len);
    try testing.expectEqualStrings("She is early.", for_operator.parts[0].content.text);
    try testing.expectEqualStrings("Good morning.", for_operator.parts[1].content.text);
    try testing.expect(!for_operator.incomplete);
    try testing.expectEqual(1, for_ann.parts.len);
    try testing.expectEqualStrings("Good morning.", for_ann.parts[0].content.text);
    try testing.expectEqual(for_operator.id, finished.node.?);

    // The storage takes the node whole and none of the deltas.
    try testing.expectEqual(2, done.records.len);
    try testing.expectEqual(2, done.records[0].body.@"node.added".node.parts.len);
    try testing.expectEqual(for_operator.id, try bench.head(scene));
}

test "the number of a part that opens counts the open ones before it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    // Enough of them that the list of the parts moves while it grows.
    for (0..12) |open_before| {
        const part: u32 = @intCast(2 * open_before);

        _ = try bench.report(generation, delta(part, .hidden, "Well."));

        const speech = try bench.report(generation, delta(part + 1, .open, "So,"));

        try testing.expectEqual(open_before, (try first(speech, ann_side, .@"generation.delta")).part);
    }
}

test "a canceled generation keeps the text it received and none when none arrived" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    _ = try bench.report(generation, delta(0, .open, "Good mor"));

    const canceled = try bench.send(operator, .{ .@"generation.cancel" = .{ .generation = generation } });
    const kept = (try first(canceled, operator, .@"node.added")).node;
    const stopped = try first(canceled, operator, .@"generation.canceled");

    try testing.expect(canceled.answer.? == .reply);
    try testing.expectEqual(generation, canceled.effects[0].cancel.generation);
    try testing.expect(kept.incomplete);
    try testing.expectEqualStrings("Good mor", kept.parts[0].content.text);
    try testing.expectEqual(kept.id, stopped.node.?);

    const empty = try scene.generate(&bench, scene.bo);
    const again = try bench.send(operator, .{ .@"generation.cancel" = .{ .generation = empty } });
    const nothing = try first(again, operator, .@"generation.canceled");

    try testing.expectEqual(null, nothing.node);
    try testing.expectEqual(0, received(again, operator, .@"node.added"));
    try testing.expectEqual(kept.id, try bench.head(scene));
}

test "a failed generation keeps its text and names why it failed" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    _ = try bench.report(generation, delta(0, .open, "Good"));

    const failed = try bench.report(generation, .{ .failed = .rate_limited });
    const told = try first(failed, operator, .@"generation.failed");
    const kept = (try first(failed, operator, .@"node.added")).node;

    try testing.expectEqual(.rate_limited, told.category);
    try testing.expectEqual(kept.id, told.node.?);
    try testing.expect(kept.incomplete);

    const late = try bench.report(generation, delta(0, .open, " morning."));

    try testing.expectEqual(0, late.deliveries.len);
    try testing.expectEqual(0, late.records.len);
}

test "what a provider says of a fault goes to an operator alone, cut where a character ends" {
    var bench: Bench = .init();
    defer bench.deinit();

    // The bound falls inside the second letter of the word.
    bench.kernel.limits.fault_len = 13;

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    const failed = try bench.report(generation, .{ .failed = .{
        .category = .invalid_request,
        .message = "Too long: \u{442}\u{43e}\u{43a}\u{435}\u{43d}\u{44b}",
    } });

    const told = try first(failed, operator, .@"generation.failed");
    const withheld = try first(failed, ann_side, .@"generation.failed");

    try testing.expectEqualStrings("Too long: \u{442}", told.message.?);
    try testing.expectEqual(.invalid_request, withheld.category);
    try testing.expectEqual(null, withheld.message);

    // Bytes that are no text are not shown, and a fault that says nothing
    // carries nothing.
    for ([_][]const u8{ "Too \xff long", "" }) |message| {
        const next = try scene.generate(&bench, scene.bo);
        const silent = try bench.report(next, .{ .failed = .{ .category = .unavailable, .message = message } });

        try testing.expectEqual(null, (try first(silent, operator, .@"generation.failed")).message);
    }
}

test "a delta out of its order, without text, or beyond the bound is a fault of the format, and ends the generation" {
    var bench: Bench = .initWith(.{ .generated_len = 12 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    for ([_]effects.Item{ delta(3, .open, "out of order"), delta(0, .open, ""), delta(0, .open, "one too many.") }) |wrong| {
        const generation = try scene.generate(&bench, scene.bo);
        const broken = try bench.report(generation, wrong);
        const told = try first(broken, operator, .@"generation.failed");

        try testing.expectEqual(.invalid_response, told.category);
        try testing.expectEqual(null, told.node);
        try testing.expectEqual(generation, broken.effects[0].cancel.generation);
        try testing.expectEqual(scene.root, try bench.head(scene));
    }
}

test "a generation that produced no text adds no node, and says whether the provider cut it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    for ([_]effects.Item{ .finished, .truncated }, [_]bool{ false, true }) |end, cut| {
        const generation = try scene.generate(&bench, scene.bo);
        const done = try bench.report(generation, end);
        const finished = try first(done, operator, .@"generation.finished");

        try testing.expectEqual(null, finished.node);
        try testing.expectEqual(cut, finished.cut);
        try testing.expectEqual(0, received(done, operator, .@"generation.failed"));
        try testing.expectEqual(0, done.records.len);
        try testing.expectEqual(scene.root, try bench.head(scene));
    }

    // The chat is free again.
    _ = try scene.annSays(&bench, "Hello?");
}

test "a reply that the provider cut finishes with its node marked incomplete" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    _ = try bench.report(generation, delta(0, .open, "Good mor"));

    const done = try bench.report(generation, .truncated);
    const finished = try first(done, operator, .@"generation.finished");
    const node = (try first(done, operator, .@"node.added")).node;

    try testing.expectEqual(node.id, finished.node.?);
    try testing.expect(finished.cut);
    try testing.expect(node.incomplete);
    try testing.expectEqual(0, received(done, operator, .@"generation.failed"));
    try testing.expectEqual(node.id, try bench.head(scene));

    // The request that continues the reply says that it was cut.
    const next = try bench.send(operator, scene.start(node.id, scene.bo));
    const transcript = next.effects[0].generate.transcript;

    try testing.expectEqual(1, transcript.len);
    try testing.expect(transcript[0].incomplete);
    try testing.expectEqual(scene.bo, transcript[0].author);
}

test "a node names the reply that its request ended with, and the next request passes that on" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const whole = (try scene.answer(&bench, scene.bo, roomy, "Hello.")).node;
    const other = try scene.generate(&bench, scene.cy);

    _ = try bench.report(other, delta(0, .open, "Goo"));

    const foreign = (try first(try bench.report(other, .truncated), operator, .@"node.added")).node.id;
    const cut = try scene.generate(&bench, scene.bo);

    _ = try bench.report(cut, delta(0, .open, "Good mor "));

    const reply = (try first(try bench.report(cut, .truncated), operator, .@"node.added")).node.id;
    const resumed = try scene.generate(&bench, scene.bo);
    const before = bench.kernel.fingerprint();

    // A reply of Bo that came to its end, one of Cy that was cut short, the
    // root, a node that is not there, and a generation that is over.
    bench.kernel.resumed(resumed, whole);
    bench.kernel.resumed(resumed, foreign);
    bench.kernel.resumed(resumed, scene.root);
    bench.kernel.resumed(resumed, .{ .bytes = @splat(0xee) });
    bench.kernel.resumed(cut, reply);

    try testing.expectEqual(before, bench.kernel.fingerprint());

    bench.kernel.resumed(resumed, reply);

    _ = try bench.report(resumed, delta(0, .open, "ning."));

    const done = try bench.report(resumed, .finished);
    const node = (try first(done, operator, .@"node.added")).node;

    try testing.expectEqual(reply, node.provenance.?.resumes);
    try testing.expectEqual(reply, (try first(done, ann_side, .@"node.added")).node.provenance.?.resumes);

    // Cy is told as well how the two go together.
    const started = try bench.send(operator, scene.start(node.id, scene.cy));
    const transcript = started.effects[0].generate.transcript;

    try testing.expectEqual(reply, transcript[2].node);
    try testing.expectEqual(null, transcript[2].resumes);
    try testing.expectEqual(node.id, transcript[3].node);
    try testing.expectEqual(reply, transcript[3].resumes);
}

test "a reported input stays with the node its generation leaves" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const kept = try scene.generate(&bench, scene.bo);

    _ = try bench.report(kept, .{ .input = 40 });
    _ = try bench.report(kept, delta(0, .open, "Good mor"));

    const canceled = try bench.send(operator, .{ .@"generation.cancel" = .{ .generation = kept } });
    const node = (try first(canceled, operator, .@"node.added")).node;

    try testing.expect(node.incomplete);
    try testing.expectEqual(40, node.provenance.?.input.?.reported);

    // A generation that leaves no node leaves no record of its request.
    const empty = try scene.generate(&bench, scene.bo);

    _ = try bench.report(empty, .{ .input = 40 });

    const done = try bench.report(empty, .finished);

    try testing.expectEqual(0, done.records.len);
    try testing.expectEqual(node.id, try bench.head(scene));

    // A report after the end is late and changes nothing.
    const before = bench.kernel.fingerprint();

    _ = try bench.report(empty, .{ .input = 7 });

    try testing.expectEqual(before, bench.kernel.fingerprint());
}
