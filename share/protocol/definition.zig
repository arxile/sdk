// SPDX-License-Identifier: MIT

//! Definitions: the cards, lorebooks, parameters, personas, and prompts
//! that a chat is generated with. A definition is a series of versions,
//! and a version does not change.
//!
//! A member that is null was left unset by its author, which a client
//! shows and an export writes as such. The protocol has no form for a
//! fraction, so a value that has one is written in thousandths.

const std = @import("std");

const id = @import("id.zig");

pub const Kind = enum { card, lorebook, parameters, persona, prompt };

/// One version of a definition.
pub const Version = struct {
    id: id.VersionId,
    /// The version it was made from. Null for the first; it may have been
    /// removed since.
    parent: ?id.VersionId,
    /// Milliseconds since the Unix epoch.
    created: i64,
    name: []const u8,
    about: About = .{},
    body: Body,
};

/// What a list says of a version.
pub const Label = struct {
    id: id.VersionId,
    parent: ?id.VersionId,
    created: i64,
    name: []const u8,
};

pub const Body = union(Kind) {
    card: Card,
    lorebook: Lorebook,
    parameters: Parameters,
    persona: Persona,
    prompt: Prompt,
};

/// What is said of a definition and never enters a prompt.
pub const About = struct {
    creator: ?[]const u8 = null,
    notes: []const Notes = &.{},
    /// The version as its author counts it.
    label: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    /// Where it came from: links and names, which nothing follows.
    sources: []const []const u8 = &.{},
    /// Seconds since the Unix epoch, as its author gave them.
    created: ?i64 = null,
    modified: ?i64 = null,
    /// The name its author gave it to tell a later version by.
    id: ?[]const u8 = null,

    pub const Notes = struct {
        /// A code of ISO 639-1; null when the author named none.
        language: ?[]const u8 = null,
        text: []const u8,
    };
};

/// Whose turn a text is sent as.
pub const Role = enum { assistant, system, user };

/// A text that a request holds before its history, with its macros
/// replaced.
pub const Rendered = struct {
    role: Role,
    text: []const u8,
};

/// A text that a request holds among the last messages of its history or
/// after them.
pub const Placed = struct {
    /// How many messages stand after it. A reply and what continues it are
    /// one, and a message of which the request holds nothing is none.
    depth: u32,
    role: Role,
    text: []const u8,
};

/// A character.
pub const Card = struct {
    nickname: ?[]const u8 = null,
    description: ?[]const u8 = null,
    personality: ?[]const u8 = null,
    scenario: ?[]const u8 = null,
    /// What opens a chat; the first is the default.
    greetings: []const Greeting = &.{},
    examples: []const Example = &.{},
    instructions: Instructions = .{},
    note: ?Note = null,
    lorebook: ?Lorebook = null,
    assets: []const Asset = &.{},

    pub const Greeting = struct {
        id: ?id.ElementId = null,
        text: []const u8,
        /// Offered only where several characters speak.
        group: bool = false,
    };

    /// One dialogue that shows how the character speaks.
    pub const Example = struct {
        id: ?id.ElementId = null,
        text: []const u8,
    };

    /// What the card puts in the place of the texts of a prompt.
    pub const Instructions = struct {
        before: ?[]const u8 = null,
        after: ?[]const u8 = null,
    };

    /// A reminder among the newest messages.
    pub const Note = struct {
        text: []const u8,
        /// How many messages stand after it.
        depth: u32,
        role: Role = .system,
    };
};

/// The human side of a chat. Every character may know what it says.
pub const Persona = struct {
    description: ?[]const u8 = null,
    lorebook: ?Lorebook = null,
    assets: []const Asset = &.{},
};

/// A picture or another file that belongs to a definition.
pub const Asset = struct {
    id: ?id.ElementId = null,
    /// What it is for, such as `icon`, `background`, or `emotion`.
    kind: []const u8,
    name: []const u8,
    /// The kind of the file, such as `png`.
    extension: ?[]const u8 = null,
    source: Source,

    pub const Source = union(enum) {
        /// Kept as text and never followed: whoever serves it would learn
        /// who opened the card.
        address: []const u8,
    };
};

pub const Lorebook = struct {
    description: ?[]const u8 = null,
    /// How many of the newest messages are searched for keys.
    messages: ?u32 = null,
    /// What an entry says may bring in others.
    recursive: ?bool = null,
    /// The tokens its entries may take in one request.
    budget: ?u32 = null,
    entries: []const Entry = &.{},

    pub const Entry = struct {
        id: ?id.ElementId = null,
        name: ?[]const u8 = null,
        comment: ?[]const u8 = null,
        enabled: bool = true,
        content: []const u8,

        /// In without a key; the keys stay for when it is switched off.
        always: bool = false,
        /// One of them is said.
        keys: []const Key = &.{},
        /// All that are on hold.
        filters: []const Filter = &.{},
        /// Not before so many.
        since: ?Count = null,
        /// Only when their number is a multiple.
        every: ?Count = null,
        /// The greeting of the same card that opened the chat.
        greeting: ?id.ElementId = null,

        cased: ?bool = null,
        /// A key is a whole word.
        words: ?bool = null,
        /// In the place of the number that the book gives.
        messages: ?u32 = null,

        /// In a hundred.
        chance: ?u32 = null,
        group: ?Group = null,
        /// For how many messages it stays once it entered.
        stays: ?u32 = null,
        /// For how many messages it does not enter again after that.
        rests: ?u32 = null,

        brought: Brought = .also,
        /// Its content is searched for the keys of others.
        brings: bool = true,

        place: ?Place = null,
        /// The lower stands earlier.
        order: ?i64 = null,
        /// The lower leaves first when the budget is spent.
        priority: ?i64 = null,
    };

    pub const Key = union(enum) {
        plain: []const u8,
        pattern: Pattern,

        /// A regular expression as JavaScript writes it.
        pub const Pattern = struct {
            text: []const u8,
            flags: []const u8 = "",
        };
    };

    pub const Filter = struct {
        id: ?id.ElementId = null,
        enabled: bool = true,
        said: Said,
        keys: []const Key,

        /// How many of the keys are said when the filter holds.
        pub const Said = enum { all, any, none, not_all };
    };

    pub const Count = struct {
        of: Unit,
        number: u32,

        pub const Unit = enum {
            messages,
            /// The messages of the character.
            replies,
        };
    };

    /// Of the entries of one group that would enter, one does.
    pub const Group = struct {
        name: []const u8,
        /// Its share when one is drawn.
        weight: ?u32 = null,
        /// The one with the highest order enters, and none is drawn.
        ordered: bool = false,
    };

    /// Whether the content of other entries brings an entry in.
    pub const Brought = enum { also, never, only };

    pub const Place = union(enum) {
        /// Before what is said of the character.
        before,
        after,
        depth: Depth,

        pub const Depth = struct {
            /// How many messages stand after it.
            messages: u32,
            role: Role = .system,
        };
    };
};

/// What a request is made of, and in what order. The parts before the
/// history stay the same from one request to the next, and the others are
/// written anew by each. Without a prompt a request has every slot, and no
/// text beside them.
pub const Prompt = struct {
    parts: []const Part = &.{},
    phrases: Phrases = .{},

    pub const Part = struct {
        id: ?id.ElementId = null,
        name: ?[]const u8 = null,
        enabled: bool = true,
        what: What,
        /// Among the messages, with so many after it, and not where the
        /// list has it.
        depth: ?u32 = null,
        /// The lower stands earlier at one depth. Unset it is zero.
        order: ?i64 = null,
    };

    pub const What = union(enum) {
        text: Text,
        slot: Slot,
    };

    pub const Text = struct {
        text: []const u8,
        /// One of the assistant behind the history begins the reply, for a
        /// provider that goes on in it.
        role: Role = .system,
        /// Which instruction of a card stands in its place. An instruction
        /// stands once, in the first part that is on and gives way to it.
        /// Where every part that does is off, it is in no request, and
        /// where no part does, it stands before all parts or after them.
        gives_way: ?Way = null,

        pub const Way = std.meta.FieldEnum(Card.Instructions);
    };

    /// What another definition or the chat puts here. One that stands twice
    /// counts at its first place, and a prompt without the history has it
    /// after all parts.
    pub const Slot = enum {
        description,
        examples,
        history,
        lore_after,
        lore_before,
        persona,
        personality,
        scenario,
    };

    /// The words of the turns that a request needs and nobody said.
    pub const Phrases = struct {
        begin: ?[]const u8 = null,
        @"continue": ?[]const u8 = null,
        next: ?[]const u8 = null,
    };
};

/// How a model is asked to choose its words.
pub const Parameters = struct {
    /// In thousandths, as the others below it.
    temperature: ?u32 = null,
    top_p: ?u32 = null,
    min_p: ?u32 = null,
    frequency_penalty: ?i32 = null,
    presence_penalty: ?i32 = null,
    repetition_penalty: ?u32 = null,

    top_k: ?u32 = null,
    seed: ?u64 = null,
    /// What ends a reply when it is written.
    stop: []const []const u8 = &.{},
};
