# Command-line client

`arxile` speaks the protocol as lines of JSON: it reads one command to a line from standard input, and writes responses and events to standard output. It serves its user as an operator. It runs until its input ends and every call to a provider has ended.

| Flag | Does |
|---|---|
| `--data <directory>` | Keeps the trees and the definitions in files in `<directory>`, which is created when it is missing |
| `--endpoint <address>` | Calls the provider at `<address>` for each generation |
| `--format <name>` | Writes the calls in this wire format: `scripted`, which is the default, `anthropic`, `chat_completions`, `generate_content`, or `responses` |
| `--model <name>` | Asks for this model; a format other than `scripted` needs it |
| `--key-env <variable>` | Sends the key held in this variable of the environment |
| `--key-header <name>` | Sends the key in this header, and not in the one of the format; in `authorization` it is a bearer token |
| `--quirk <name>` | Says what the endpoint does, once for each quirk |
| `--script <file>` | Answers each generation from the script in `<file>` |
| `--time <milliseconds>` | Starts the clock at this time since the Unix epoch and moves it one millisecond at every step |
| `--seed <number>` | Derives every id from this number |

Without `--endpoint` the client calls nobody, and a generation is answered from the script. Without `--data` the trees and the definitions end with the run.

## The files

```
<directory>/lock
<directory>/definitions/<id of the definition>.jsonl
<directory>/trees/<id of the tree>.jsonl
```

- A later run finds the trees with `tree.list` and opens one with `tree.open`. It finds the definitions with `definition.list`.
- One process holds a directory at a time, and a second one ends with an error.
- The files and the directories the client creates are open to their owner alone. They are not encrypted: whoever can read the disk can read every chat.
- A file is lines of JSON. The first names the format and its version. Each of the others holds one version of a definition, or the changes that one step made to a tree, in the form of the events that told of them. A line is on the disk before any client hears of its changes.
- A version that is removed leaves its file, which is written anew without it.
- A file of an earlier version of its format is read as it is. The next change that goes into it gives it the current version, which an earlier build refuses as `newer`.
- A last line that was not written to its end is cut off when the file is next read. A file that is damaged in another place is refused as `damaged`, one of a later version as `newer`, and neither is changed. What is damaged inside the body of a version is found when that version is read, and the definition takes changes until then.

## A provider

```
$ export PROVIDER_KEY=...
$ arxile --endpoint https://api.anthropic.com --format anthropic --model <model> --key-env PROVIDER_KEY
$ arxile --endpoint http://127.0.0.1:8080/v1 --format chat_completions --model <model>
$ arxile --endpoint https://<resource>.openai.azure.com/openai/v1 --format chat_completions --model <model> \
    --key-env PROVIDER_KEY --key-header api-key
```

| Format | Speaks | Appends to the address | Sends the key as |
|---|---|---|---|
| `anthropic` | The Anthropic Messages API | `/v1/messages` | `x-api-key` |
| `chat_completions` | The OpenAI Chat Completions API, as the servers of many providers and the local ones speak it | `/chat/completions` | `authorization: Bearer` |
| `generate_content` | The Gemini API of Google, `streamGenerateContent` | `/models/<model>:streamGenerateContent?alt=sse` | `x-goog-api-key` |
| `responses` | The OpenAI Responses API, with nothing stored at the provider | `/responses` | `authorization: Bearer` |

The address of an endpoint ends where the path of its format begins: `https://api.anthropic.com`, `https://api.openai.com/v1`, `https://generativelanguage.googleapis.com/v1beta`.

| Quirk | The endpoint |
|---|---|
| `prefill` | Continues a reply that ends its request, which a reply that was cut short then does |
| `max_tokens` | Knows the limit of a reply only by that name, and not as `max_completion_tokens`; `chat_completions` alone reads it |
| `repeat_penalty` | Knows the penalty of a repetition only by that name, and not as `repetition_penalty`; `chat_completions` alone reads it |
| `sampling` | Speaks the Messages API and takes `temperature`, `top_p`, and `top_k`, which the API of Anthropic refuses; `anthropic` alone reads it |
| `system_inside` | Takes a system text among the messages; without it such a text goes as a turn of the user. `generate_content` does not read it |

- The address is `https`, or `http` to the machine itself.
- The key is read from the environment and is never an argument. An endpoint that asks for none is given none.
- A call carries the texts of the definitions that the chat is bound to, the history of the chat as its speaker sees it, the model, and the `reserve` of the budget that the speaker is bound to as the limit of the reply. The thoughts of the speaker stay out of it.
- The system texts before the history are the system text of the API. Where more than two take part in a chat, each message of another begins with its name.
- A history that ends with a reply of the speaker is closed with a turn that asks for the next message, or to continue when that reply was cut short. With `--quirk prefill` a reply that was cut short ends the request instead, without the whitespace at its end, and the `provenance` of the node that comes of it names that reply in `resumes`.
- A text of whitespace alone is not sent, since a provider may refuse it.
- A history of which the call carries nothing, an empty chat among them, is opened with a turn that asks to begin.
- The `phrases` of a prompt stand in the place of the words of these turns.
- A reply that continues one cut short is sent as one text with it.
- A redirect is not followed, and a call whose provider stays silent for two minutes ends as `unavailable`.

A format sends the parameters that its API has, and leaves out the others:

| Parameter | `anthropic` | `chat_completions` | `generate_content` | `responses` |
|---|---|---|---|---|
| `temperature`, `top_p` | with `--quirk sampling` | yes | yes | yes |
| `top_k` | with `--quirk sampling` | yes | yes | no |
| `stop` | yes, but for one of whitespace alone | yes | yes | no |
| `seed`, `frequency_penalty`, `presence_penalty` | no | yes | yes | no |
| `min_p`, `repetition_penalty` | no | yes | no | no |

A provider may refuse a parameter that its API has, for a model or for a number of stop texts; the generation then fails as `invalid_request` with the words of the provider.

| The provider | The generation |
|---|---|
| Thinks | Adds a hidden part, which its speaker and the operators see |
| Replies | Adds an open part |
| Says what the request took | Records it in the `provenance` of the node |
| Ends its reply | Finishes |
| Cuts the reply at its limit | Finishes with `cut` set in `generation.finished`, and the node is marked `incomplete`; a reply cut before any text arrived leaves no node |
| Declines to reply | Fails as `refused` |
| Fills its context window | Fails as `context_overflow` |
| Rejects the key or the account | Fails as `auth` |
| Limits the rate | Fails as `rate_limited` |
| Rejects the request | Fails as `invalid_request` |
| Is overloaded, fails, cannot be reached, or goes silent | Fails as `unavailable` |
| Answers with what the format cannot read | Fails as `invalid_response` |

A generation that fails after text arrived keeps the text in a node marked `incomplete`. Beside its category, `generation.failed` carries in `message` what the provider said of the fault, as the provider wrote it and cut at 1,024 bytes. It is text to show: an operator receives it, and a participant receives `null`.

## A script

A script is a JSON array of answers, one to a generation in the order they start, and an answer is an array of steps. A run with `--script`, `--time`, and `--seed` repeats byte for byte.

| Step | Does |
|---|---|
| `{"send": {"delta": {"part": 0, "hidden": false, "text": "Hello."}}}` | Adds text to a part of the node; a hidden part is seen by its speaker and the operators |
| `{"send": {"input": 12}}` | Reports the tokens the provider took for the request; the first report counts |
| `{"send": {"finished": {}}}` | Ends the generation |
| `{"send": {"truncated": {}}}` | Ends the generation as a provider that cut the reply at its limit; the node is marked `incomplete` |
| `{"send": {"failed": {"category": "refused", "message": "No."}}}` | Fails the generation, as a provider that reports an error; the message may be left out |
| `{"text": "data: {}\n\n"}` | Sends the text as it is, for a format other than `scripted` |
| `{"refuse": {"status": 429, "body": "Slow down."}}` | Answers with no success, which the format reads into the kind of the failure |
| `{"hold": {}}` | Stalls the answer until the next command has been handled |
| `{"fail": "unavailable"}` | Fails the call, as a provider that cannot be reached |

The `send` steps are the answer of the `scripted` format. With another format a script answers as its provider would, through `text` and `refuse`. A generation past the last answer fails as `unavailable`. The directories under `tests/scenarios/` each hold a script, the lines of a session, and the lines it must produce.
