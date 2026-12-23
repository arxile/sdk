// SPDX-License-Identifier: MIT

//! Commands and their replies. A command is the only way a client reads or
//! changes the state of the core; a read is a command that does not mutate.

const definition = @import("../definition.zig");
const failure = @import("failure.zig");
const id = @import("../id.zig");
const model = @import("../model.zig");

pub const Name = enum {
    hello,
    @"tree.create",
    @"tree.list",
    @"tree.open",
    @"tree.read",
    @"chat.read",
    @"chat.move",
    @"chat.bind",
    @"node.append",
    @"generation.start",
    @"generation.cancel",
    @"generation.preview",
    @"definition.put",
    @"definition.list",
    @"definition.read",
    @"definition.delete",
};

pub const Command = union(Name) {
    hello: Hello,
    @"tree.create": TreeCreate,
    @"tree.list": TreeList,
    @"tree.open": TreeOpen,
    @"tree.read": TreeRead,
    @"chat.read": ChatRead,
    @"chat.move": ChatMove,
    @"chat.bind": ChatBind,
    @"node.append": NodeAppend,
    @"generation.start": GenerationStart,
    @"generation.cancel": GenerationCancel,
    @"generation.preview": GenerationPreview,
    @"definition.put": DefinitionPut,
    @"definition.list": DefinitionList,
    @"definition.read": DefinitionRead,
    @"definition.delete": DefinitionDelete,

    /// Opens a connection: settles the version of the protocol. A client
    /// does not choose its role; the reply tells the one it was given.
    pub const Hello = struct {
        /// The versions of the protocol the client speaks.
        versions: []const u32,
    };

    pub const TreeCreate = struct {
        participants: []const NewParticipant,
        /// The name of the first chat, whose head is the root.
        chat: []const u8,

        pub const NewParticipant = struct {
            kind: model.Participant.Kind,
            name: []const u8,
        };
    };

    /// Asks for the trees the storage holds, open or not.
    pub const TreeList = struct {};

    /// Brings a tree from the storage into memory. Every other command
    /// finds only the trees that are open, as one is once it is created.
    /// Opening changes nothing in the tree, and a tree may be opened again.
    pub const TreeOpen = struct {
        tree: id.TreeId,
    };

    pub const TreeRead = struct {
        tree: id.TreeId,
    };

    /// Reads the path from the head toward the root.
    pub const ChatRead = struct {
        chat: id.ChatId,
        /// The most nodes to return.
        limit: u32,
    };

    pub const ChatMove = struct {
        chat: id.ChatId,
        /// The head the client believes the chat has.
        expect: id.NodeId,
        to: id.NodeId,
    };

    /// Gives a participant a binding, in the place of the one it has, for
    /// every generation that starts after. The binding is set whole.
    pub const ChatBind = struct {
        chat: id.ChatId,
        participant: id.ParticipantId,
        /// The number of the change that set the binding the client knows;
        /// null for a participant that has none. The head of the chat says
        /// nothing here, because a binding does not move it.
        expect: ?u64 = null,
        /// Of the kind of the participant.
        binding: model.Binding,
    };

    pub const NodeAppend = struct {
        chat: id.ChatId,
        /// The head the client believes the chat has.
        expect: id.NodeId,
        author: id.ParticipantId,
        parts: []const model.Part,
    };

    /// Generates with the binding of the participant that speaks and those
    /// of the humans.
    pub const GenerationStart = struct {
        chat: id.ChatId,
        /// The head the client believes the chat has.
        expect: id.NodeId,
        /// The participant that speaks.
        as: id.ParticipantId,
    };

    pub const GenerationCancel = struct {
        generation: id.GenerationId,
    };

    /// Assembles the history a generation at the head would send, and
    /// sends nothing.
    pub const GenerationPreview = struct {
        chat: id.ChatId,
        /// The participant that would speak.
        as: id.ParticipantId,
    };

    /// Stores a version. An element of a list without an id is new and is
    /// given one; an element that was in the version before keeps its own.
    pub const DefinitionPut = struct {
        /// The definition that gets the version. Null makes a new one.
        definition: ?id.DefinitionId = null,
        /// The latest version the client knows of the definition; null for
        /// a new one.
        expect: ?id.VersionId = null,
        name: []const u8,
        about: definition.About = .{},
        /// Of the same kind as every version before.
        body: definition.Body,
    };

    pub const DefinitionList = struct {};

    pub const DefinitionRead = struct {
        definition: id.DefinitionId,
        /// Null for the latest.
        version: ?id.VersionId = null,
    };

    /// What names a removed version is not looked for.
    pub const DefinitionDelete = struct {
        definition: id.DefinitionId,
        /// Null for every version, and the definition with them.
        version: ?id.VersionId = null,
    };
};

/// What an accepted command returns. It names what the command created; a
/// client builds its view from events.
pub const Reply = union(Name) {
    hello: Hello,
    @"tree.create": TreeCreate,
    @"tree.list": TreeList,
    @"tree.open": Empty,
    @"tree.read": TreeRead,
    @"chat.read": ChatRead,
    @"chat.move": Empty,
    @"chat.bind": Empty,
    @"node.append": NodeAppend,
    @"generation.start": GenerationStart,
    @"generation.cancel": Empty,
    @"generation.preview": GenerationPreview,
    @"definition.put": DefinitionPut,
    @"definition.list": DefinitionList,
    @"definition.read": DefinitionRead,
    @"definition.delete": Empty,

    pub const Empty = struct {};

    pub const Hello = struct {
        version: u32,
        role: model.Role,
    };

    pub const TreeCreate = struct {
        tree: id.TreeId,
        root: id.NodeId,
        chat: id.ChatId,
        /// In the order the command listed them.
        participants: []const id.ParticipantId,
    };

    /// Both lists are in the order in which the trees were created.
    pub const TreeList = struct {
        trees: []const Listed,
        unreadable: []const Unreadable,

        /// What a client shows of a tree without opening it.
        pub const Listed = struct {
            tree: id.TreeId,
            participants: []const model.Participant,
            chats: []const Chat,

            pub const Chat = struct {
                id: id.ChatId,
                name: []const u8,
            };
        };

        /// A tree that `tree.open` would refuse, with the code of the
        /// refusal.
        pub const Unreadable = struct {
            tree: id.TreeId,
            code: failure.Code,
        };
    };

    pub const TreeRead = struct {
        participants: []const model.Participant,
        chats: []const model.Chat,
    };

    pub const ChatRead = struct {
        /// From the head toward the root, projected for the caller.
        nodes: []const model.Node,
    };

    pub const NodeAppend = struct {
        node: id.NodeId,
    };

    pub const GenerationStart = struct {
        generation: id.GenerationId,
    };

    /// The window of a history, in the nodes the speaker sees and in
    /// tokens, and what the request holds beside it. A generation has a
    /// moment of its own, so what the tail says of the time and of chance
    /// is a sample.
    pub const GenerationPreview = struct {
        /// The first node that enters; null when none does.
        first: ?id.NodeId,
        /// The nodes that enter.
        entered: u64,
        /// The nodes this assembly cuts from where the last request of the
        /// speaker began.
        cut: u64,
        /// The tokens of the head, of the nodes that enter, of the tail,
        /// and the most the wire format adds to a request.
        total: u64,
        /// The total holds an estimate, and the limit is lower for it.
        estimated: bool,
        /// The most the total may be.
        limit: u64,
        /// The last node, with all that the request holds beside the
        /// history, is more than the limit, so a generation would end as
        /// `context_overflow`. The window then holds that node alone, or
        /// none where no node enters and the rest is too much.
        overflows: bool,
        /// The texts before the history, in their order.
        head: []const definition.Rendered,
        /// The texts among the last messages and after them, from the
        /// deepest. One in the role of the assistant that nothing follows
        /// goes only to an endpoint that continues a reply it is given.
        tail: []const definition.Placed,
    };

    pub const DefinitionPut = struct {
        definition: id.DefinitionId,
        version: id.VersionId,
    };

    /// Both lists are in the order in which the definitions were made.
    pub const DefinitionList = struct {
        definitions: []const Listed,
        unreadable: []const Unreadable,

        pub const Listed = struct {
            definition: id.DefinitionId,
            kind: definition.Kind,
            latest: definition.Label,
            /// How many there are.
            versions: u64,
        };

        /// A definition whose versions cannot be told, with the code that a
        /// command on it answers. A body that is damaged is found when its
        /// version is read.
        pub const Unreadable = struct {
            definition: id.DefinitionId,
            code: failure.Code,
        };
    };

    pub const DefinitionRead = struct {
        version: definition.Version,
        /// Every version there is, in the order in which they were made.
        versions: []const definition.Label,
    };
};
