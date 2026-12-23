# Arxile SDK

The core of Arxile, a harness for roleplay with language models. It is a library without a user interface: it owns the state of a session, and a client drives it through one protocol, in-process or over a stream.

## Layout

| Path | Holds |
|---|---|
| `share/protocol/` | The types of commands, replies, events, and errors, and their JSON-RPC 2.0 framing |
| `share/effects/` | The types the kernel exchanges with the runtime layer and the extensions |
| `src/kernel/` | A deterministic automaton: it takes commands and the results of effects, and yields replies, events, and requests for effects. It performs no input or output |
| `src/extensions/` | Pure transforms: the wire formats, scripted and those of provider APIs, and what they share |
| `src/runtime/` | The runtime layer: it drives the kernel, stores its changes, writes to the clients, and executes the effects, a call to a provider among them |
| `apps/cli/` | The command-line client |
| `tests/` | The purity check, the check of these documents, and the scenarios of the command-line client |

Dependencies run from `apps/` through `src/` to `share/`, and never back.

## Build

The build needs Zig 0.17.1. The flake in `nix/` provides it, with a `build` command that keeps everything it produces under `build/`:

```
nix develop path:./nix
build            # the command-line client, at build/bin/arxile
build test       # the tests, the scenarios, and the checks of purity, documents, and format
build check      # compile everything without running it
build --release  # an optimized build that keeps its safety checks
```

Without Nix, `zig build -p build --cache-dir build/cache --test-timeout 60s` does what `build` does. A test or a scenario that runs for longer than a minute is ended and fails.

## Command-line client

`arxile` speaks the protocol as lines of JSON: it reads one command to a line from standard input, and writes responses and events to standard output. It serves its user as an operator. Its trees live in memory for the length of the run, or in files with `--data <directory>`.

```
$ echo '{"jsonrpc":"2.0","id":1,"method":"hello","params":{"versions":[0]}}' | arxile
{"jsonrpc":"2.0","id":1,"result":{"version":0,"role":{"operator":{}}}}
```

A generation is answered by a provider over HTTP, or from a script, with which a run repeats byte for byte. `cli.md` lists the flags and describes a session with a provider and the scripts.

## Protocol

A command is a JSON-RPC 2.0 request, its reply or its failure is a response, and an event is a notification whose `params` carry `tree`, `seq`, and `data`. A notice is an event of what belongs to no tree, and carries `data` alone. A union is written as an object with one member, named for the variant. The events of a command arrive before its response.

| Kind | Names |
|---|---|
| Commands | `hello`, `tree.create`, `tree.list`, `tree.open`, `tree.read`, `chat.read`, `chat.move`, `chat.bind`, `node.append`, `generation.start`, `generation.cancel`, `generation.preview`, `definition.put`, `definition.list`, `definition.read`, `definition.delete` |
| Events | `tree.created`, `chat.created`, `chat.moved`, `chat.bound`, `node.added`, `generation.started`, `generation.delta`, `generation.finished`, `generation.canceled`, `generation.failed` |
| Notices | `definition.added`, `definition.deleted` |
| Failures | `parse_error`, `invalid_request`, `unknown_command`, `invalid_params`, `forbidden`, `not_found`, `conflict`, `busy`, `full`, `damaged`, `newer`, `unbound`, `failed` |

A connection opens with `hello`. A command that adds to a chat or moves it carries the head it expects, and is refused with `conflict` and the current head when the head differs.

A tree is open from its creation to the end of the run. `tree.list` returns every tree the storage holds, open or not, with its participants and the names of its chats, and under `unreadable` the trees it cannot read, each with the code that `tree.open` would answer. `tree.open` brings a tree into memory, and any other command answers `not_found` for a tree that is not open. A command is accepted once the storage holds its change; when the storage does not take it, the command is refused with `failed` and the tree is as it was, or is closed when it cannot be read again. A generation whose end the storage does not take fails as `internal` and leaves no node.

A definition is a card, a lorebook, a set of parameters, a persona, or a prompt. It is a series of versions that do not change, and `definition.put` adds one: it names the latest version its author saw, and is refused with `conflict` and the current `version` when there is a later one. Without `definition` it makes a new definition. An element of a list, such as an entry of a lorebook, is given an `id` when it has none and keeps it from version to version. What `definition.read` returns can be put again as it is. `definition.delete` removes one version, or the definition when none is named or none is left. These commands are an operator's, and the operators receive the notices. The kinds and their members are in `share/protocol/definition.zig`; a member that is `null` was left unset.

`chat.bind` says what a participant brings to the generations of a chat. It names versions of definitions, a `persona` and `lorebooks` for a human, and a `card`, `lorebooks`, a `prompt`, and `parameters` for a character, and gives a character its `budget`. It sets the binding whole, in the place of the one before it, so a later version of a definition changes nothing until it is bound as well. `expect` is the number of the change that set the binding the client knows, which `tree.read` shows as its `seq`, and is left out for a participant without one; another is refused with `conflict` and the current `seq`, which is left out where there is no binding. The command is refused with `busy` while the chat generates, with `not_found` for a version that does not exist, and with `full` when the bindings of the chat name more versions than the host allows, which is 256 unless it says otherwise. It is an operator's. A participant receives `chat.bound` with `null` for `participant` and `binding`, so that it misses no number.

A generation takes the binding of its speaker and those of the humans, and is refused with `unbound` when the speaker has none, or when a version that one of them names is gone. `needs` names the version that a command lacks, also where its definition cannot be read and the code is `damaged`, `newer`, or `failed`, or `full` where the definitions of one generation take more memory than the host gives them. `requests.md` says what a request takes from the definitions, and which macros a text may hold.

A budget is in tokens: the context `window` of the model, the `reserve` kept for the reply, which is above zero and below the window, and `keep`, a share in thousandths, which is half when left out. The count of a request holds what stands before its history and after it, the history, and the most the wire format adds to a request, such as a turn that opens or closes one. A request within the window less the reserve enters whole. Where one passes that, the history is cut in one step down to `keep` of what the rest of the request leaves it, so that the requests after it only grow. A request whose last node does not fit, or that does not fit without any node, ends the generation as `context_overflow`. `generation.preview` answers with what a generation would send, in texts, in nodes, and in tokens, without sending it.

A generated node carries its `provenance`: the version of the assembler and, for an operator and for its author alone, the first node its request held, the tokens of the request as the core counted them before the call and as the provider reported them, the `bindings` it was made with, and its `moment`, which is the time of the request and the seed of what its macros drew. An operator alone is told the `carrier`, which is the wire format and the model, and how far the local time was ahead of UTC. The count of the next request of the same speaker starts from the reported number, when the same format, model, and assembler make it, and estimates only what was added since, so it is an estimate in part. `resumes` names the reply cut short that the request ended with, for a provider that goes on in it. That reply was sent without the whitespace at its end, as `whitespace` in `share/protocol/model.zig` counts it, and the text of the node goes on in its place. A participant that is not the author learns of it when that reply is the parent of the node.

The types under `share/protocol/message/` define every parameter and result. The version of the protocol is 0, which promises no compatibility between builds.

## License

The SDK is under the Mozilla Public License 2.0, in `LICENSE`. The files of `share/protocol/` are under the MIT License, in `share/protocol/LICENSE`.
