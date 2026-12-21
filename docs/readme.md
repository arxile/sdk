# Arxile SDK

The core of Arxile, a harness for roleplay with language models. It is a library without a user interface: it owns the state of a session, and a client drives it through one protocol, in-process or over a stream.

## Layout

| Path | Holds |
|---|---|
| `share/protocol/` | The types of commands, replies, events, and errors, and their JSON-RPC 2.0 framing |
| `share/effects/` | The types the kernel exchanges with the runtime layer and the extensions |
| `src/kernel/` | A deterministic automaton: it takes commands and the results of effects, and yields replies, events, and requests for effects. It performs no input or output |
| `src/extensions/` | Pure transforms: the wire formats, scripted and those of four provider APIs, and what they share |
| `src/runtime/` | The runtime layer: it drives the kernel, stores its changes, writes to the clients, and executes the effects, a call to a provider among them |
| `apps/cli/` | The command-line client |
| `tests/` | The purity check and the scenarios of the command-line client |

Dependencies run from `apps/` through `src/` to `share/`, and never back.

## Build

The build needs Zig 0.17.1. The flake in `nix/` provides it, with a `build` command that keeps everything it produces under `build/`:

```
nix develop path:./nix
build            # the command-line client, at build/bin/arxile
build test       # the tests, the scenarios, the purity check, and the format check
build check      # compile everything without running it
build --release  # an optimized build that keeps its safety checks
```

Without Nix, `zig build -p build --cache-dir build/cache` does what `build` does.

## Command-line client

`arxile` speaks the protocol as lines of JSON: it reads one command to a line from standard input, and writes responses and events to standard output. It serves its user as an operator, and its state lives in memory for the length of the run.

```
$ echo '{"jsonrpc":"2.0","id":1,"method":"hello","params":{"versions":[0]}}' | arxile
{"jsonrpc":"2.0","id":1,"result":{"version":0,"role":{"operator":{}}}}
```

A generation is answered by a provider over HTTP, or from a script, with which a run repeats byte for byte. `cli.md` lists the flags and describes a session with a provider and the scripts.

## Protocol

A command is a JSON-RPC 2.0 request, its reply or its failure is a response, and an event is a notification whose `params` carry `tree`, `seq`, and `data`. A union is written as an object with one member, named for the variant. The events of a command arrive before its response.

| Kind | Names |
|---|---|
| Commands | `hello`, `tree.create`, `tree.read`, `chat.read`, `chat.move`, `node.append`, `generation.start`, `generation.cancel`, `generation.preview` |
| Events | `tree.created`, `chat.created`, `chat.moved`, `node.added`, `generation.started`, `generation.delta`, `generation.finished`, `generation.canceled`, `generation.failed` |
| Failures | `parse_error`, `invalid_request`, `unknown_command`, `invalid_params`, `forbidden`, `not_found`, `conflict`, `busy`, `full`, `failed` |

A connection opens with `hello`. A command that changes a chat carries the head it expects, and is refused with `conflict` and the current head when the head differs.

`generation.start` carries a budget in tokens: the context `window` of the model, the `reserve` kept for the reply, which is above zero and below the window, and `keep`, the share of the rest in thousandths that a cut leaves, which is half when left out. The count of a request holds its history and the most the wire format adds to a request, such as a turn that opens or closes one. A request within the rest enters whole. One that passes it is cut down to the kept share in one step, so that the requests after it only grow, and a request whose last node does not fit, or that does not fit without any node, ends the generation as `context_overflow`. A generated node carries its `provenance`: the version of the assembler and, for an operator and for its author alone, the first node its request held and the tokens of the request as the core counted them before the call and as the provider reported them. The count of the next request of the same speaker starts from the reported number and estimates only what was added since, so it is an estimate in part. `generation.preview` takes the same budget and answers with the window a generation would send, in nodes and in tokens, without sending it. The types under `share/protocol/message/` define every parameter and result. The version of the protocol is 0, which promises no compatibility between builds.

## License

The SDK is under the Mozilla Public License 2.0, in `LICENSE`. The files of `share/protocol/` are under the MIT License, in `share/protocol/LICENSE`.
