# What a request holds

A generation sends one request to a provider. It holds the messages of the chat as the speaker sees them, from the first that the budget lets in. `cli.md` says how each wire format carries them.

## Macros

A macro is a name in double braces, in capital or small letters, such as `{{char}}`. What it takes follows a colon, two colons, or a space. A macro inside another is replaced first. What a macro gives is not looked at again. A name that is unknown, or that is given what it cannot take, stays as it is written. `\{\{` and `\}\}` write the braces themselves.

| Macro | Gives |
|---|---|
| `{{char}}` | The character, by the `nickname` of its card or else by its name. In a message of a human, every character |
| `{{user}}` | The human. In a message of a character, every human, or everyone else where there is none |
| `{{group}}`, `{{groupNotMuted}}`, `{{charIfNotGroup}}` | Every character |
| `{{notChar}}` | Everyone but the author |
| `{{random::a::b}}`, `{{random:a,b}}` | One of the options. `\,` writes a comma that parts nothing |
| `{{pick::a::b}}`, `{{pick:a,b}}` | One of the options |
| `{{roll:20}}`, `{{roll:d20}}`, `{{roll:2d6+1}}` | The sum of a throw of up to 1,000 dice |
| `{{time}}`, `{{isotime}}` | `7:05 PM`, `19:05` |
| `{{date}}`, `{{isodate}}`, `{{weekday}}` | `December 23, 2026`, `2026-12-23`, `Wednesday` |
| `{{datetimeformat DD.MM.YYYY HH:mm}}` | The time by the letters `YYYY`, `YY`, `MMMM`, `MMM`, `MM`, `M`, `DD`, `D`, `dddd`, `ddd`, `HH`, `H`, `hh`, `h`, `mm`, `m`, `ss`, `s`, `A`, and `a`; text in brackets is kept |
| `{{reverse:text}}` | The text from its end |
| `{{newline}}`, `{{noop}}` | A line break, nothing |
| `{{trim}}` | Nothing, and takes away the line breaks around it |
| `{{// text}}`, `{{comment:text}}`, `{{hidden_key:text}}` | Nothing |

- A message has its macros replaced once, by `node.append`, and is kept as it then reads. A message that comes to nothing is refused with `invalid_params`.
- A `nickname` that is longer than the name of a participant may be, which is 256 bytes unless the host says otherwise, is passed over.
- Times are local to the host. In a message that a participant sends they are in UTC, and a character has its name and not its nickname.
