// SPDX-License-Identifier: MPL-2.0

//! The transport: what carries a call to a provider and its answer back.
//! A host chooses one at its start.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const inbox_zig = @import("inbox.zig");

pub const http = @import("transport/http.zig");
pub const scripted = @import("transport/scripted.zig");

const GenerationId = protocol.id.GenerationId;

pub const Transport = union(enum) {
    /// Answers each call from a script, and moves only when the host says.
    scripted: scripted.Scripted,
    /// Calls a provider, and reports through the inbox as an answer arrives.
    http: http.Http,

    pub const StartError = std.mem.Allocator.Error || std.Io.ConcurrentError;

    pub fn deinit(transport: *Transport) void {
        switch (transport.*) {
            inline else => |*chosen| chosen.deinit(),
        }
    }

    /// Begins a call. `generation` names it in what the transport reports,
    /// and `call` need not outlive the start.
    pub fn start(
        transport: *Transport,
        inbox: *inbox_zig.Inbox,
        generation: GenerationId,
        call: effects.format.Call,
    ) StartError!void {
        switch (transport.*) {
            .scripted => |*chosen| try chosen.start(generation, call.body),
            .http => |*chosen| try chosen.start(inbox, generation, call),
        }
    }

    /// Ends a call without a report. A call that has ended is passed over.
    pub fn cancel(transport: *Transport, generation: GenerationId) void {
        switch (transport.*) {
            inline else => |*chosen| chosen.cancel(generation),
        }
    }

    /// Lets the calls that wait for the host move on.
    pub fn release(transport: *Transport) void {
        switch (transport.*) {
            .scripted => |*chosen| chosen.release(),
            .http => {},
        }
    }

    /// The next report of a call that moves when the host says, or null
    /// when every such call waits.
    pub fn next(transport: *Transport) ?inbox_zig.Call {
        return switch (transport.*) {
            .scripted => |*chosen| chosen.next(),
            .http => null,
        };
    }

    /// Whether a call is in progress that reports through the inbox, so
    /// that a host with nothing else to wait for waits for it.
    pub fn reporting(transport: *const Transport) bool {
        return switch (transport.*) {
            .scripted => false,
            .http => |*chosen| chosen.tasks.count() != 0,
        };
    }
};

test {
    std.testing.refAllDecls(@This());
}
