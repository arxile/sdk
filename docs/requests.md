# What a request holds

A generation sends one request to a provider. It is made of the definitions that the chat is bound to, and of the messages of the chat as the speaker sees them.

| Zone | Holds | From one request to the next |
|---|---|---|
| Head | The parts of the prompt before the history | The same, until a version, a binding, or a cut changes it |
| History | The messages that the budget lets in, up to the head of the chat | Grows, and is cut |
| Tail | The parts after the history, and what has a depth | Written anew |

`generation.preview` returns the texts of the head and of the tail as a generation would send them. `cli.md` says how each wire format carries them.

## The prompt

A prompt is a list of `parts` in their order. A part is a `text` with a role, or a `slot`, which is filled by another definition. One whose `enabled` is false is left out, and so is a text that holds nothing but whitespace once its macros are replaced.

| Slot | Gives |
|---|---|
| `description`, `personality`, `scenario` | That member of the card of the speaker |
| `examples` | The `examples` of the card, a text each. They leave the request when the history is first cut, and stay out of those that follow |
| `persona` | The `description` of the persona of each human |
| `history` | The history |
| `lore_before`, `lore_after` | Nothing: no request holds an entry of a lorebook |

- A slot that a prompt has twice counts at its first place. A prompt without the slot `history` has the history after all its parts.
- A character that is bound to no prompt has every slot, in the order `lore_before`, `persona`, `description`, `personality`, `scenario`, `lore_after`, `examples`, `history`, and no other text.
- `instructions.before` and `instructions.after` of a card stand in the place of the first part that is on and names them in `gives_way`. `{{original}}` in an instruction is the text it replaced. Where only parts that are off name an instruction, it is in no request. Where no part names it, `before` opens the head, `after` closes the tail, and `{{original}}` is empty.
- A part with a `depth` stands among the messages, with so many of them after it, and so does the `note` of a card. A reply and what continues it are one message. At one depth the lower `order` stands first, and an unset one is zero. A depth above 32, unless the host says otherwise, counts as 32.
- A request that goes on in a reply cut short has the tail before that reply.
- A text in the role `assistant` that ends the tail begins the reply. It goes only to an endpoint that continues a reply it is given, and it is no part of the node. A request that goes on in a reply cut short leaves it out.
- `phrases` are the words of the turns that a request may need: `begin` opens one without a history, `continue` asks for the rest of a reply cut short, and `next` asks for another message after a reply of the speaker. One that is unset has the words of the wire format.
- In a chat of more than two, each message of another than the speaker begins with its name and a colon.

`parameters` say how the model chooses its words. A text of `stop` that names `{{user}}` is written once for each human.

## Macros

A macro is a name in double braces, in capital or small letters, such as `{{char}}`. What it takes follows a colon, two colons, or a space. A macro inside another is replaced first. What a macro gives is not looked at again. A name that is unknown, or that is given what it cannot take, stays as it is written. `\{\{` and `\}\}` write the braces themselves.

| Macro | Gives |
|---|---|
| `{{char}}` | The `nickname` of the speaker's card, or else its name |
| `{{user}}` | The human, or the names of all; in a persona, the human whose it is. Without a human, everyone else |
| `{{group}}`, `{{groupNotMuted}}`, `{{charIfNotGroup}}` | Every character |
| `{{notChar}}` | Everyone but the speaker |
| `{{description}}`, `{{personality}}`, `{{scenario}}`, `{{charDescription}}`, `{{charPersonality}}`, `{{charScenario}}` | That member of the card |
| `{{persona}}` | The descriptions of the personas |
| `{{original}}` | The text that an instruction replaced |
| `{{random::a::b}}`, `{{random:a,b}}` | One of the options. `\,` writes a comma that parts nothing |
| `{{pick::a::b}}`, `{{pick:a,b}}` | One of the options, the same in every request of a tree |
| `{{roll:20}}`, `{{roll:d20}}`, `{{roll:2d6+1}}` | The sum of a throw of up to 1,000 dice |
| `{{time}}`, `{{isotime}}` | `7:05 PM`, `19:05` |
| `{{date}}`, `{{isodate}}`, `{{weekday}}` | `December 23, 2026`, `2026-12-23`, `Wednesday` |
| `{{datetimeformat DD.MM.YYYY HH:mm}}` | The time by the letters `YYYY`, `YY`, `MMMM`, `MMM`, `MM`, `M`, `DD`, `D`, `dddd`, `ddd`, `HH`, `H`, `hh`, `h`, `mm`, `m`, `ss`, `s`, `A`, and `a`; text in brackets is kept |
| `{{reverse:text}}` | The text from its end |
| `{{newline}}`, `{{noop}}` | A line break, nothing |
| `{{trim}}` | Nothing, and takes away the line breaks around it |
| `{{// text}}`, `{{comment:text}}`, `{{hidden_key:text}}` | Nothing |

- A definition keeps its macros as they were written. A message has them replaced once, by `node.append`, and is kept as it then reads. A message that comes to nothing is refused with `invalid_params`.
- In the head a time is that of the root of the tree, and what is drawn is drawn once for the tree. In the tail both are of the request. Times are local to the host.
- A `nickname` that is longer than the name of a participant may be, which is 256 bytes unless the host says otherwise, is passed over.
- The macros for the members of definitions are known in the texts of a prompt, in `phrases`, and in `stop`. `{{original}}` is known in an instruction.
- In a message `{{char}}` and `{{user}}` are its author and those of the other kind. In one that a participant sends, a character has its name and not its nickname, and a time is in UTC.
