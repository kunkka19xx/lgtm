# Using `lgtm`

A terminal diff reviewer that runs beside your coding agent. This is everything
you need to use it; [CONFIG.md](CONFIG.md) is the full settings reference.

---

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/kunkka19xx/lgtm/main/scripts/install.sh | sh
```

Any Linux distribution, and macOS; arm64 and x86_64. The Linux build is
statically linked, so there is no libc to match and no distribution to be right
about. This is the path on Debian, Ubuntu, Fedora, Alpine, openSUSE and
anything else without an entry below. The script needs no sudo (one binary
goes in `~/.local/bin`) and it will not install over a copy something else
manages. It verifies every download against the `SHA256SUMS` published in the
same release and stops on a mismatch.

```sh
scripts/install.sh --dry-run       # say what it would do, do nothing
scripts/install.sh --version v0.1.5
scripts/install.sh --dir /opt/bin
scripts/install.sh --uninstall
```

On macOS, from the tap:

```sh
brew install kunkka19xx/tap/lgtm
```

On Arch, from the AUR, with whichever helper you use, or none:

```sh
paru -S lgtm-bin     # or: yay -S lgtm-bin
git clone https://aur.archlinux.org/lgtm-bin.git && cd lgtm-bin && makepkg -si
```

`lgtm-bin` is the release binary and needs no toolchain. `lgtm-git` builds
`main` instead and needs `zig`, which is in `extra` for both architectures.

With Nix, the flake exposes the binary as a package, not just a dev shell:

```sh
nix run --refresh github:kunkka19xx/lgtm          # run it once, install nothing
nix profile add --refresh github:kunkka19xx/lgtm  # keep it on PATH
```

`nix run` builds into the store and runs it: nothing joins your profile or your
PATH, and the next `nix-collect-garbage` reclaims the build, so trying it costs
nothing. `nix profile add` is the one that persists; `nix profile remove lgtm`
undoes it. Both need flakes enabled. (`nix profile install` is the old spelling
of `add`, and warns.)

`--refresh` belongs on both, first install included, and leaving it off is the
one mistake worth warning about. Nix caches what a `github:` ref resolves to for
an hour (`tarball-ttl`), and inside that window it never asks GitHub again, so
without it a `nix run` can rebuild a revision that is already stale, and a later
upgrade can hand you back the build you were trying to replace.

Upgrading is its own command, and running `add` again is not it:

```sh
nix profile upgrade --refresh lgtm
```

A profile entry is locked to the commit it was installed from, and `add` will
not install over itself, so repeating the install line leaves the old entry
exactly where it was. `--refresh` re-checks where the `github:` ref points,
not where your entry is pinned. `upgrade` re-resolves the URL the entry was
added with and re-locks it. If your Nix named the entry something other than
`lgtm`, `nix profile list` shows the name alongside the locked commit and the
store path, which is also the quickest way to confirm that a stale entry, and
not the release, is why `lgtm -v` still prints the old number.
`nix profile remove lgtm` followed by the `add` line above does the same thing
in two steps and always works.

Two things can then make a successful upgrade look like it did nothing. A shell
that has already run `lgtm` remembers the path it resolved, and `~/.nix-profile`
does not change when the store path behind it does: run `rehash` (zsh) or
`hash -r` (bash) in any long-lived pane, which is why a tmux session left open
across the upgrade is usually the one still reporting the old version. And an
`lgtm` already running keeps the binary it started with until you quit it.
`readlink -f "$(which lgtm)"` settles it: the store hash changes on a real
upgrade, whether or not `lgtm -v` does.

No Windows build: `io/input.zig` and `io/tty.zig` are POSIX throughout, so that
needs a port rather than a manifest.

### From source

Needs [Zig](https://ziglang.org), the version pinned in `.zigversion`:

```sh
make local          # build and install to ~/.local/bin
make clean-local    # remove it, restoring whatever it displaced
make dev            # install as lgtm-dev, beside a packaged lgtm
make clean-dev      # remove that one
```

`make local` will not install over a symlink and will not delete a binary it did
not write, so a copy from a package manager is safe from it. `make dev` goes
further and gives the build its own name, which is what you want while working
on lgtm with a released one installed: neither can shadow the other, and no
shell can hand you the wrong one.

### What else you need

`git`. `tmux` is optional but is what lets `lgtm` type into your agent's input
box; without it, references go to the clipboard over OSC 52, which works over
SSH.

### Checking it works

```
lgtm -v          # version, author, repository
lgtm             # in any git repository
```

In a directory that is not a repository, `lgtm` starts, says so, and lets you
quit or talk to the agent. It never fails to start.

### Configuring it

There is nothing to configure to start: `lgtm` writes no config file and runs
on compiled-in defaults. When you want to change one:

```sh
lgtm --init                              # ~/.config/lgtm/config.toml
lgtm --init --config .lgtm/config.toml   # this repository's, meant to be committed
```

Every line in the file it writes is commented out and shows the default, so it
changes nothing until you uncomment something, and a default improved in a
later release still reaches you. `--init` never overwrites a file that is
already there. [CONFIG.md](CONFIG.md) is the full reference.

---

## The loop

Run `lgtm` in a pane next to your agent. It polls every 500 ms; there is nothing
to re-run and nothing to refresh.

### 1. Read

The diff against `HEAD`, staged and unstaged, with untracked files included. The
motions are vim's: `j k h l`, `w b e`, `W B E`, `0 ^ $`, `f t F T` with `;` and
`,`, `gg` and `G`, `<C-d>` and `<C-u>`, `zz`.

`]h` and `[h` walk hunks across the whole review; `]f` and `[f` walk files. Both
wrap, and say so when they do.

`/` searches the whole review, not just the file on screen. Matches highlight as
you type. `n` and `N` step; `<Esc>` or `:noh` clears the highlight and keeps the
pattern.

Markdown is highlighted like everything else, and the hunk header names the
section a change is in rather than only a line number - `@@ #4 | Install` beats
`@@ #4` when you are reading somebody's README. Inline code stands out,
`**bold**` is bold and `_italic_` is underlined, and fenced blocks are left
alone because their contents are somebody else's language.

Tables keep their shape: the pipes and the `|---|---|` recede, the header row
goes bold, and a body cell lexes on its own so inline code in one still reads
as inline code. A list marker takes the accent - `-`, `*`, `+`, `1.`, `2)`, a
`- [ ]` or `- [x]` box, and a blockquote's `>` - because one marker per item is
what says the line is an item, where a row of pipes is chrome that should get
out of the way. `~~struck out~~` is struck.

A `===` or `---` rule under a line of prose is that line's heading, so the hunk
header names the section either way you write your headings. The rule is what
is coloured, not the title above it - a title repainted only when the lexer
happens to start above it would be bold at some scroll positions and not
others. A link shows its target - `[text](url)`, `![alt](src)` and
`<https://autolink>` alike - with the brackets receding and what the link says
left as the prose it is.

Underlined rather than italic because tmux's own default `default-terminal` is
`screen-256color`, whose terminfo has no italic at all - its standout
capability *is* the italic escape, so a word of prose comes out as a reverse
video block you cannot read. If your tmux config says
`set -g default-terminal "tmux-256color"`, which does have italics, then
`emphasis = "italic"` under `[theme]` gets you the real thing.

What is *not* coloured there is deliberate. A comma is a comma, and `1400` in
an `<img width>` is a quantity in a sentence, not a literal - colouring them
speckles a paragraph and paints a URL's digits a different colour from its
letters. Emphasis is refused wherever it only looks like emphasis:
`some_flag and other_flag` is two identifiers, `2 * 3 * 4` is arithmetic, and
`* item` is a bullet.

`*` searches for the identifier under the cursor, and `#` does it backwards.
This is the review's most common question, now that a name has changed: where
else does it appear? It costs one key. Matched whole, so `*` on `id`
walks the places `id` is used rather than stopping in every `width`, `valid` and
`ident` between them. `/` is still there when you mean a fragment.

### 2. Point at something

`Enter` opens the compose box holding a reference to the line under the cursor:

```
#3 src/auth.zig:47
```

Type what you want to say and `Enter` sends it, inserted into your agent's
input box, never submitted, so you decide when to press return.

- `V` selects lines and sends `:47-52`; `v` selects inside a line and sends the
  words themselves.
- `<Space>a` opens the box with your `[presets]` list already up.
- `<Space>y` copies the reference to the clipboard instead of sending it.
- `y` yanks the selected *text*, the way `y` does in vim.

**In the box:** `<C-o>` is a line break, mirroring the `o` that opens one in
normal mode. `<C-j>` and `Shift-Enter` do the same where your terminal lets
them through: a vim-tmux-navigator config binds `C-j` to move between panes, so
tmux takes it before lgtm is asked. `<C-i>` inserts a preset at the caret and
`@` inserts a file path, neither deleting what you have typed. `<Esc>` leaves
insert for normal mode, where the same vim motions work and `o` opens a line; a
second `<Esc>` leaves the box. Writing a comment, `<C-s>` saves it and sends it
to your agent, and on a pull request `<C-p>` saves it and posts it, neither
needing a trip through the list.

If you write paragraphs more often than one-liners, swap the two:

```toml
[keys]
compose_newline = ["<CR>", "<C-o>"]
compose_submit  = ["<C-y>"]
```

### 3. Collect comments, submit once

A dozen remarks is a dozen interruptions, or it is one file.

| | |
|---|---|
| `<Space>c` | write a comment on this line, on removed code too. With `v` or `V` selecting more than one, the comment covers all of them |
| `<Space>gc` | suggest a change: a comment already holding the selected lines in a suggestion block |
| | the box's title says what the comment covers: `a.txt:5` for one line, `a.txt:5-6` for a range |
| `]c` `[c` | walk them |
| `<Space>vc` | open the nearest one to read or edit. On a line carrying a conversation it opens the thread instead |
| `<Space>rc` | reply to the one here, on the request |
| `<Space>lc` | list every comment |
| `<Space>sc` | send just this one, now |
| `<C-p>` | post the one here to the pull request |
| `<Space>dc` | delete the one here |
| `<C-s>` | write `.lgtm/review-3.md` and tell the agent about it |

Comments follow the code when the agent rewrites it, survive a restart, and say
so when they can no longer be placed. A comment is never silently dropped.

**A `suggestion` block is drawn as the edit it is.** Wherever a remark carries
one - under the line, in the thread overlay, yours or somebody else's - the
fence is not shown. What is shown is the lines it replaces and the lines it
proposes, signed and coloured the way the diff signs and colours them, because
that is the comparison you were going to make in your head anyway. Prose around
the block stays prose. A suggestion whose line has gone from the diff still
reads: there is nothing to show it against, so it shows what it proposes.

A comment over a selection covers every line it touches, `v` or `V` alike: a
remark anchors to whole lines, so where in them the selection starts makes no
difference. It can only cover lines the new file still has, so selecting a
removed line along with the one that replaced it gives a remark on the
replacement alone. The box's title is where you see what you actually got.

In the comment list, `<C-s>` sends the highlighted one, `<C-x>` sends every open
one as the review file, `<C-d>` deletes one. `J K` move and `H L` page, as in
every list; the footer names only the keys you could not guess. The rows are
addresses, `path:line`, and the panel beside them carries the remark itself
followed by the hunk it sits in: a remark squeezed into a column is a remark you
cannot read, so it is not in the column. Typing part of one still finds it.
A conversation is one row there too, marked `+2` for the messages it stands for,
and typing a word from any of them finds it - folding a conversation must not
hide what was said in it. Enter goes to the remark and opens it where it sits:
the box on one alone, the thread overlay on a conversation. A row was picked to
read what it says, so reading it is not a second key. Where the file it was
written on has gone, the jump says so instead and nothing opens.

#### On a pull request

**`<Space>lp` lists the open pull requests, and Enter reviews one.** Each row
is a number, a title and how big the read is; the state and the author appear
only when the rows differ, because a word repeated down a list says nothing.
Typing digits means the request's number rather than a digit in a title.
`:pr list all` takes in the merged and closed ones, `:prs` is the short
spelling, and `:pr 16` still goes straight to one you already know.

**`<Space>li` lists the open issues, and Enter hands one to the agent.** The
panel beside the list reads the issue: its state, author, labels and the head
of its description. Enter types `issue #59: the title` into the agent's input
and stops there, so you say what to do about it; the line is the `ref_issue`
template. Typing filters by title, label or author, and digits mean the
issue's number. `<C-o>` opens the selected issue in the browser, for the
images and the comments the panel does not show; the same key works in the
pull request list. `:issues all` takes in the closed ones. This one is not tied
to a pull request: it works in any review.

**`<Space>lt` lists its commits, and `]t` `[t` walk them.** A pull request has
no agent turns; it has the commits its author built it from, newest first with
the whole request pinned on top as the way back. The badge reads `COMMIT 3`, and
a commit is read only: comments go on the whole request, where their line
numbers mean something to GitHub.

**Opening one reads the review that is already there.** Every inline remark
anybody left comes down with the diff and sits in the gutter beside your own,
in the comment list, and on `]c`. Replies come down with the remarks they
answer, so a thread arrives as a thread: the messages are in the order they
were written, and `]c` walks every one of them rather than stopping at the
first on a line. They carry the author's name, and one whose line has gone from
the diff arrives stale rather than silently placed somewhere plausible. Where a
line carries several remarks the gutter dot shows the worst state on it, so a
stale remark under an open one is still visible.

**A conversation is one row under the line, not one per message.** With
`comments = "inline"` the message that starts it is shown with
`2 more in this thread - <Space>vc to read` under it, and the row wears the
worst state in the conversation for the same reason the gutter dot does. Five
messages stacked would be most of an eighty-column pane spent saying there are
five. Two remarks you wrote yourself on one line are two conversations and stay
two rows. A reply that re-anchored to a different line is drawn on the line it
actually sits on, not folded away under the message it answers.

**`<Space>vc` opens the thread on anything that lives on the request.** A
conversation opens there, and so does a single remark on a pull request: on a
request a remark is a conversation of one, and answering it is what the
overlay's keys are for. Every message stacked, author and how long ago on each,
the code the first one was written against above them, and your own marked
`(you)` and selected when there is one. `j` and `k` move between messages,
`<C-d>` and `<C-u>` scroll a taller thread half a box at a time, `gg` and `G`
reach the ends, `<CR>` opens the selected message to edit, `r` answers the
conversation, `d` deletes the selected message, and `<Esc>` closes. `d` rather
than `<C-d>`, which is the half page here as it is in the diff.

The thread is also how you say *which* remark you mean. A line on an open
request commonly carries somebody else's and your own; the selection is a
comment rather than a line, and it stays behind when the overlay closes, so
`<Space>dc` afterwards deletes the one you had highlighted. Your own remark on
the request opens there too, which is what makes `r` reachable on it: `<CR>` is
the edit, one key rather than none.

<!-- hidden until the lgte app is public
A remark that is on no request - one a phone left - still opens in the box
directly, titled `@author path:line - VIEW`. Somebody else's you cannot edit or
delete, because a changed copy here would say something its author never wrote.
Nothing there is typed, so the letters are keys: the vim motions read it, and
`<Esc>` or `q` closes.
-->

**`r` replies.** A review is a conversation, so the overlay is not only a
reading view: `r` on any message opens an empty box aimed at the thread, titled
`reply to @author on #16 path:line`, and `<CR>` says `reply on the request`. It
goes to GitHub as a reply to the remark that started the conversation, however
deep in the thread you pressed it, which is the same thing the web does. The
message appears on the thread as soon as the forge answers with an id for it,
so there is no reopening the request to see what you just wrote. `<C-p>` does
the same thing as `<CR>` here, because on a box that only ever goes to the
forge the key that means "post this" has nowhere else to mean.

`<Space>rc` is the same key outside the overlay, for the ordinary case of one
remark alone on a line: that never opens a thread, and it is the remark most
worth answering. A reply lives on the request and nowhere else, so `save + send`
and `save + post` are not offered, `.lgtm/` never writes it, and a call that
fails leaves the thread exactly as GitHub still has it. A remark you wrote here
and have not posted yet has no thread to answer, and says so.

**Your own remarks on the request you can edit.** `lgtm` asks `gh` who you are
when it opens a request, so one you left on GitHub opens in the box the ordinary
way, titled `your remark on #16 path:line`, and `<CR>` says `save on the
request`. The text goes to the forge and the copy in the pane waits to hear that
it landed, so a call that fails leaves a remark here saying exactly what GitHub
still says. `save + send` and `save + post` are not offered: it is already
posted, and `<Space>sc` is how it reaches your agent.

**Deleting one takes it off the request.** `d` in the thread, `<C-d>` in the
comment list and `<Space>dc` in the diff all reach the same place: your own
remark on a request is deleted where it lives, with `DELETE` to the forge,
because removing only the copy here would leave it on GitHub and bring it back
on the next read. It asks first - `y` deletes, any other key cancels - since
nothing here can undo it and everybody watching the request sees it go. Asked
from a box - the thread or the comment list - the question takes its top border
rather than the status row under it, which is the row the box is covering. The
copy in the pane waits for the forge either way, so a call that fails leaves
the remark exactly where it still is. Somebody else's is refused: it lives on
the request, and it is not yours to take down. If `gh` cannot say who you are, every remark on the request
opens to be read, which errs the safe way. They are never posted
back, and they are not written to `.lgtm/`, so opening the request again reads
them fresh rather than showing you yesterday's. If `gh` cannot reach the forge
the diff still opens and the tool says only that it could not read them.

**The review file says who asked for what.** `<C-s>` on a request writes the
remarks already on it alongside your own, so the agent gets the whole review -
and each one carries its author, with your own left unattributed. A thread is
written as one conversation rather than as unrelated bullets that happen to
share a line, and the sentence handed to the agent gives the split rather than
one total: `3 of mine, 4 from the request`.

**Your own remarks get a second home.** `:post` hands the collected ones to the
request as one review; `:approve` and `:request-changes` are the same batch with
a different verdict, and anything you type after the command becomes the
review's opening sentence. `<C-p>` posts just one, which is GitHub's "add
single comment" beside its "submit review": the highlighted row in the list,
the remark under the cursor in the diff, and what is in the box when the box is
open. Posting is also what gives a remark of yours a thread, so `r` can answer
it later - until then it lives only in `.lgtm/` and there is nothing to reply
to.

Posting and sending are separate facts, so a remark can go to your agent *and*
to the author, and neither hides it from the other. Posting a second time sends
only what is new. A remark GitHub cannot attach to a line, one that went stale
or that sits outside the diff, travels in the review's body with its file and
line rather than being dropped.

`<Space>gc` is worth more here than anywhere: posted to a request, a suggestion
block becomes a real suggestion the author applies with one click. GitHub needs
the range for that, which is why a three-line replacement has to be anchored to
three lines. Nothing can be suggested for a line that is gone.

Comments are kept per review: those written on `--pr 16` live in
`.lgtm/pr-16.jsonl` and appear only while you are reviewing #16. Your working
tree keeps one file per branch, `.lgtm/branch-main.jsonl` and so on, because a
remark written on one branch is about code the next branch does not have.

What the agent is told changes too. A pull request is somebody else's tree, so
`src/config.zig:8` means nothing in your checkout. The review file opens by
naming the request, the repository and the `gh pr checkout` that fetches it,
and every reference sent on its own is prefixed `PR #16`.

### 4. Come back to what's new

`<C-s>` marks the working tree as read, and `m` does it by hand. When the agent
revises, the lines that arrived since carry a bar in the gutter:

```
   1  fn login(u: []const u8) bool {
−  2      return check(u);
+  2      const t = trace(u);            ← was there when you marked
+┃ 3      if (!t) return false;          ← arrived since
+┃ 4      return check(u) and audit(u);
```

`]m` and `[m` walk those changes, `M` or `:nomark` drops the mark. The mark
survives quitting `lgtm`: come back tomorrow and it still means the same thing.

The mark never hides anything. You are always looking at the whole diff against
`HEAD`; the bars are an annotation on top of it.

**A checkout in another pane is followed, not asked about.** Your agent runs
`git checkout -b fix/thing` and `lgtm` re-diffs against the branch it is now
on, says `now on fix/thing` and moves the badge. Nothing is lost: the remarks
you had written are saved under the branch you were on and come back the moment
you check it out again. There is no dialog, because an agent making a branch is
ordinary traffic and a box that stole the keyboard mid-sentence would be worse
than the problem.

A pull request review is not affected at all: `--pr 16` reads both sides out of
git by ref, so nothing in your checkout can disturb it.

### 5. Watch for a weakened test

The failure with the worst consequences, and the one hardest to catch by
reading: a test deleted because it failed, a `skip` added, a body that stopped
asserting. It turns a red build green while looking like ordinary cleanup.

`lgtm` counts what a change did to its tests on every re-diff and says so on the
status line:

```
1 test removed, 1 skip added, 1 fewer assertion
```

`]w` and `[w` walk to them: to the removed declaration or the added skip, so
you land on the thing rather than near it.

Detected by content, not by path, so it works for languages that keep tests in
the source file. Two of the three signals are near-certain and lead; "fewer
assertions" follows behind, because a refactor that merges two checks into one
looks the same. Zig, Go, Rust, C, C++, C#, Java, Lua, Python, Swift,
JavaScript and TypeScript are described; anything else stays silent rather than
guessing.

Every list draws a panel beside what you are on - the file list shows the head
of that file's diff, the comment list the remark as you wrote it, the pane
picker the pane's own screen. It moves to the side in a wide pane and under the
list in a narrow one, and `[ui] preview = false` turns it off. The box keeps
one size as you move through a list, rather than growing and shrinking under
your eye; `[ui] fixed_list = false` fits it to the row you are on instead.

### 6. Get your work back

`lgtm` snapshots the working tree whenever the agent stops writing, into git's
own object store under `refs/lgtm/**`. The first snapshot is taken before the
agent has written anything, which is the one nothing else could recover:
uncommitted work is invisible to git until you lose it.

| | |
|---|---|
| `]t` `[t` | walk the turns, ending at the working tree |
| `<Space>lt` | list them: what each touched, when, how big, and what you said in between |

The list stays short however long the session runs. The newest few turns are
always drawn with what you said among them, and so are the mark, `0 original`
and the turn you are looking at; everything between them collapses into
`⋮ 13 turns`. `<CR>` opens a fold, and typing anything opens all of them. A
filter that skipped folded rows would be a filter that lies.

Four turns in a row on one file collapse too, as `⣿ 1-4 app.zig ×4`: that is
one piece of work that took four tries, not four things to read. A run never
folds across a row that has something of its own to say.

Your own half sits between the turns it happened between: a comment, a message
that reached the agent, a restore. `<CR>` on a comment goes to the code it is
about, wherever that has moved to, and the filter reaches the words as well as
the file. Remarks on a pull request stay out of it, because their lines are not
these. [`lgtm recap`](#what-happened-this-session) prints the same history.

Two markers earn their place:

| | |
|---|---|
| `↺ 4` | **the agent undid its own work.** This turn put a file back to exactly what turn 4 left. Round-tripping is what agents do when they are stuck, and it is nearly invisible in a diff, because a diff only shows the endpoints |
| `↩` | **this turn touched a file you commented on**, the agent answering you, as against doing something else |
| `R` | restore this file from the turn on screen |
| `u` | undo the last restore |

A turn is read-only: comments, `m` and `<C-s>` refuse there and say why. The
badge reads `TURN 2` or `BASELINE` so you always know you are in the past, and
grows a `•` when the working tree changes while you are back there, and nothing
updates under you, but you are told the world moved.

`R` takes a snapshot **before** it writes, asks before it writes, restores one
file and no more, and then names the turn that undoes it. It is the only thing
in `lgtm` that writes to your files.

`u` undoes that restore: one step, this session only. It refuses if anything
has changed the file since, because then putting the old bytes back would not be
undoing your action, it would be discarding whatever came after it. Going the
other way is the move the notice names: `[t` to the turn it made, then `R`. That
is the real mechanism; `u` is its shortcut.

The snapshots are ordinary git objects. Without `lgtm` installed:

```
git show refs/lgtm/<session>/0:src/auth.zig    # the pre-agent version
git log --graph refs/lgtm/<session>/7          # the session
```

They are invisible to `git branch` and `git status`. `git log --all` walks every
ref, so they do appear there. Deleting the refs is all it takes to be rid of
them.

### 7. Read anything

`<Space>f` lists the changed files; `<Space>F` lists every file git knows about.
An unchanged file opens whole, outside the review, still readable, still
commentable. A file too large to render inline opens with `zo` and folds again
with `zc`.

Git shows three lines either side of a change; `lgtm` holds the whole file, so
`K` and `J` pull more of it in above and below the hunk the cursor is on, ten
lines a press (`[diff] expand_lines`). The rule between two hunks says lines are
hidden there, so it goes when they meet. `zc` folds the context of the hunk
under the cursor back again, the way it closes a fold in vim; the other hunks
keep theirs, and `zf` folds the lot.

A file that moved says so above its diff, in git's own spelling:
`moved  src/{old => new}/thing.zig`. A move with no edit in it has nothing else
to draw, and a path in the header is only ever where the file ended up, so
without that row an empty body is all you would see.

A file that is not text - an image, a binary, an archive - never renders its
bytes. It gets one row saying what it is, how big it is, and for an image how
large: `PNG image | 1200x630 | 8.5 KB`.

---

<!-- hidden until the lgte app is public
## From your phone

Leave the desk and keep talking to the agent: read what it says, reply, and
review what it changed, from an iPhone. The app is
[lgte](https://github.com/kunkka19xx/lgte); until it is on the App
Store, build it with Xcode from that repository.

Nothing goes through a cloud service. The phone talks to `lgtm` on your own
machine, over [Tailscale](https://tailscale.com): install it on both, sign in
to the same account, and they can reach each other from anywhere, encrypted.

### Start it

Once, from any directory; a repository is where the phone's review starts:

```sh
lgtm serve --listen $(tailscale ip -4)
```

It serves the whole machine: every agent running in tmux, herdr, WezTerm or
kitty shows up on the phone, whichever repository it works in. kitty needs
`allow_remote_control yes` and, for `lgtm serve` started outside kitty,
`listen_on` in its config.

For an agent in any other terminal, Ghostty and a plain SSH session included,
start it through `lgtm`, and it joins the list:

```sh
lgtm agent claude
```

`lgtm agent` hands the agent your terminal untouched: it looks and behaves
exactly as it does on its own, and exits with the agent's exit code. The phone
reads a copy. Given `--listen`, it serves the machine itself, with no
`lgtm serve` running.

### Pair

`lgtm serve` prints a QR code. In the app, tap **Scan code**; the iPhone's
Camera app works too. The pairing belongs to the machine, kept in
`~/.local/state/lgtm/serve-token` and readable only by you, so the phone
reconnects on its own after a restart.

`--new-token` replaces it, and every paired phone has to scan again.

### What the phone does

- **Agents**: every agent on the machine, the one waiting for you first, with
  what it last said. Tap one for its screen, live, and swipe sideways for the
  next. Scroll up for what it did earlier: up to 2000 lines above the screen
  (not under `lgtm agent`, which keeps no history). The wrap button reflows
  long lines to the phone's width, and draws a terminal-wide rule as one line
  rather than several. Type and tap Send, and it lands in that agent's input and is submitted;
  hold Send to insert without pressing Enter. Above the box are the keys a
  phone keyboard lacks, the likeliest first: the numbers and Esc when the agent
  asks you something, Esc and ^C while it works, arrows and Tab otherwise, and
  the rest behind the keyboard button. Esc and ^C wait a moment, so a second
  tap takes them back.
- **Review**: the changed files of any repository an agent works in, starting
  with the one `lgtm serve` runs in; pick another from the title, or tap the
  review button on an agent's screen. Their diffs with syntax, and your
  comments. Tap a line to comment on it, and either keep the comment for the
  review or send it to the agent now, as `path:line - comment`, the way `<C-s>`
  in the compose box does here. **Send** writes the review to that
  repository's `.lgtm/phone-review-N.md` and tells the agent working there
  where it is. Comments follow the code as the agent edits it, as they
  do here.
- **State**: under herdr, what each agent is doing and when it waits for you;
  elsewhere, working while its screen moves and idle once it stops.

The phone's comments are its own: `lgtm` shows them in the gutter, as
someone else's, and never sends them in your review. While a phone is attached
the mode row says so, `phone: iPhone`; under `lgtm agent`, where the agent owns
the screen, your terminal raises a notification when the phone opens it.

One device at a time: a newly paired one takes over, and the one it replaced
says so rather than fighting back.

To open agents from the phone, list what it may open. **+** then asks which and
where, and swiping a card closes that agent, after asking:

```toml
[serve]
agents = ["claude", "codex"]
dirs = ["~/code/api"]
```

Only agents are listed. To see every pane, shells too:

```toml
[serve]
panes = "all"
```

### Get a push when it needs you

```toml
[notify]
url = "https://ntfy.sh/pick-a-long-random-topic"
```

With [ntfy](https://ntfy.sh) or Bark on the phone, `lgtm` pushes "claude is
waiting for you" under herdr, or "went quiet" when an agent's screen has been
still for 20 seconds, for every agent on the machine, while no phone is
attached. See
[CONFIG.md](CONFIG.md#notify).

### What to keep in mind

A paired phone can type into any agent's terminal and press Enter, so treat the
token like a key. `lgtm serve` only listens on this machine or its Tailscale
address, never on your local network, and refuses to start on anything else.
The phone sees whole screens, including anything else that was run there.
Everything a phone types is recorded in `~/.local/state/lgtm/serve.log`, with
the time, the device and the pane.

| | reads the screen | presses Enter | says what the agent is doing |
|---|---|---|---|
| tmux, WezTerm, kitty | yes | yes | from its screen |
| herdr | yes | yes | yes |
| Ghostty | no, use `lgtm agent` | no | no |
| `lgtm agent` | yes | yes | from its screen |

---
-->

## Every key

`?` shows this list generated from *your* bindings, so a remapped keymap
documents itself. What follows is the defaults.

### Moving

| Key | |
|---|---|
| `j` `k` | down and up a line, and so do the arrows |
| `h` `l` | left and right a character, and so do the arrows |
| `w` `b` `e` | next, previous, end of word |
| `W` `B` `E` | the same over WORDs, where only blanks separate |
| `0` `^` `$` | first, first non-blank, last column |
| `f` `t` `F` `T` | to or before a character on this line |
| `;` `,` | repeat the last jump, either way (see below) |
| `<C-d>` `<C-u>` | half a page |
| wheel | three lines, the same as the arrows |
| `gg` `G` | first and last line |
| `}` `{` | next and previous break: a blank line, or a hunk edge |
| `zz` | centre the cursor line |

### Jumping

| Key | |
|---|---|
| `]h` `[h` | next and previous hunk (wraps) |
| `]f` `[f` | next and previous file (wraps) |
| `]c` `[c` | next and previous comment |
| `]m` `[m` | next and previous change since the mark |
| `]t` `[t` | next and previous turn |
| `]w` `[w` | next and previous weakened test |
| `/` `n` `N` | search the review, then step |
| `*` `#` | search for the word under the cursor, forwards or back |
| `<Space>f` | the changed files |
| `<Space>F` | every file in the project |
| `<Space>lp` | the open pull requests, to pick one to review |
| `<Space>li` | the open issues, to hand one to the agent |

Every `]x` has a `<Space>nx` spelling and every `[x` a `<Space>px`, for anyone
whose terminal makes brackets awkward.

**`;` repeats whichever of these you used last, and `,` goes back.** After `]h`
they walk hunks, after `]w` weakened tests, after `n` search matches. After `f(`
they are vim's, exactly. That is the whole rule: `;` is "that again", so the
keystroke you spend most costs one key instead of two, and you never have to
remember which family you are in.

A second `,` keeps going back rather than turning round, the way vim's does.

### Talking to the agent

| Key | |
|---|---|
| `<CR>` | compose a message about this line |
| `<Space>a` | compose, with the question list open |
| `<Space>y` `<Space>Y` | copy the reference, or the reference and the lines |
| `y` `Y` | yank the selection, or whole lines |
| `v` `V` | visual select, characters or lines |

### Comments

| Key | |
|---|---|
| `<Space>c` | write one here |
| `<Space>gc` | suggest a change: a comment holding the selected lines |
| `<Space>vc` | open the nearest to read or edit, or its thread |
| `<Space>rc` | reply to the one here, on the request |
| `<Space>lc` | list every comment |
| `<Space>sc` | send this one on its own |
| `<C-p>` | post the one here to the pull request |
| `<Space>dc` | delete the one here |
| `<C-s>` | submit the review, and mark what you read |

### Turns and the mark

| Key | |
|---|---|
| `m` | mark: everything after this is new |
| `M` | drop the mark |
| `<Space>lt` | list the turns. Typing a number finds that turn; typing a word searches the row |
| `R` | restore this file from the turn on screen |
| `u` | undo the last restore |
| `]w` `[w` | walk the weakened tests |

### View

| Key | |
|---|---|
| `<Tab>` | zen: hide the chrome |
| `zw` | soft wrap long lines |
| `\|` or `-` | side by side, or back to the flow view |
| `H` `L` | side by side: focus the old or the new column |
| `zi` | show the files `[review] ignore` hides |
| `<Space>t` | pick the pane sends go to |
| `zo` | open a file too large to render inline |
| `zc` | fold this hunk's context back, or a file opened with `zo` |
| `zf` | fold every hunk's context in this file |
| `K` `J` | show more of the file above or below this hunk |
| `<C-r>` | re-diff now |
| `<Space>e` | open this line in `$EDITOR` |
| `?` | every key, from your bindings |
| `:` | run any command by name, `<Tab>` completes (see below) |
| `:pr [n]` | review a pull request without restarting; bare, the current branch's. `:pr off` comes back to the working tree |
| `:pr list` | pick one from the open requests. `:pr list all` includes merged and closed; `:prs` is the same as `:pr list` |
| `:issues` | list the open issues and hand one to the agent. `:issues all` includes closed |
| `:post` `:approve` `:request-changes` | hand the collected comments to the pull request, as one review |
| `:q` | quit |

### The command line

`:` runs any command by the name `[keys]` binds it by, so everything in
[CONFIG.md](CONFIG.md)'s command list is typeable whether or not it has a key:

```
:next_file        :turn_list        :toggle_wrap
:q  :qa           :noh              :nomark
```

`<Tab>` completes. The first press extends to whatever every candidate shares,
so `:n` becomes `:next_` without choosing between them; the next presses cycle,
and `<S-Tab>` goes back. The candidates appear on the line above, which is the
rule the prompt was covering anyway, so nothing on screen moves to make room:

```
next_hunk  next_file  next_comment  next_turn  next_fresh  next_risk
:next_
```

If nothing starts with what you typed it falls back to a loose match, so `:nf`
still reaches `next_file`.

One line takes a value rather than being one: `:theme <name>` changes the
palette on the spot, and `<Tab>` walks the seven bundled ones the same way it
walks command names.

```
terminal  catppuccin  tokyo-night  gruvbox  dracula  rose-pine  kanagawa
:theme kanagawa
```

`:theme` on its own says which one is on. `:colorscheme` and `:colo` are the
same line under vim's names. It lasts for the session - the status line shows
you the `[theme] name` to write if you want to keep it.

`:config edit` opens your config file in `$EDITOR`, and re-reads it when you
come back - so a setting you changed is live without restarting. `:config edit
repo` opens `.lgtm/config.toml` instead of the global one, and `:config reload`
re-reads without opening anything, for when you edited the file elsewhere. If
the file is not there yet, you get the same starter `--init` writes rather than
an empty buffer.

A reload is a re-run of what startup does, not an undo: a `[keys]` entry that
now conflicts falls back to that command's default, and any complaint about the
file lands on the status line exactly as it would have at startup. One setting
cannot be reloaded - `scroll_lines` is negotiated with the terminal once - and
`:config reload` tells you so rather than pretending it took.

The short spellings are vim's and mean the same as the long ones. A name that
does not exist suggests the nearest one that does, and a command that only lives
inside the compose box or a list says so rather than running somewhere it has no
meaning. Neither the suggestion nor `<Tab>` will ever offer a command `:` would
then refuse.

`?` shows the keys and `:` runs the names. Both read the same table, so neither
can drift from what the tool actually does.

One name is not about the review at all. `:tired` drops the screen on the
floor, where it stays, with a clock counting how long you have been away in a
box over the heap.
Whatever you press next sends every character back up the way it came down,
onto the cell it started from, and then does whatever that key normally does.
Try it at the end of a long session. It has no binding, because a key that does
this by accident stops being funny the first time.

### In a list

`J` and `K` move, `H` and `L` page, `<CR>` opens, `<Esc>` closes, and typing
filters. `<Tab>` and `<S-Tab>`, the arrow keys, and `<C-n>`/`<C-p>` all move too.
In the comment list only: `<C-s>` sends the highlighted remark, `<C-x>` sends
every open one as the review file, `<C-d>` deletes one, and on a pull request
`<C-p>` posts one.

### In the compose box

`<Esc>` leaves insert then leaves the box, `<CR>` sends, `<C-i>` inserts a
preset, `@` inserts a file path, `<C-o>` (or `<C-j>`, or `<S-CR>` where your
terminal sends it) is a line break, `<C-s>` saves a
comment and sends it at once, and on a pull request `<C-p>` saves and posts it.
The arrows move a line at a time; `<C-a>` `<C-e>` `<C-b>` `<C-f>` `<C-u>`
`<C-w>` `<C-d>` are readline's. In normal mode: the review's motions plus
`gg G i a I A o O x D C dd cc d{motion} c{motion} u`. The box follows the caret
through a message taller than it is, rather than drawing from the top and
cutting the rest off.

---

## Where things live

Everything durable is a plain file in `.lgtm/`, which `lgtm` keeps out of your
review with its own `.gitignore`:

| | |
|---|---|
| `.lgtm/branch-NAME.jsonl` | your comments on that branch's working tree |
| `.lgtm/pr-N.jsonl` | your comments on pull request N |
| `.lgtm/review-N.md` | what `<C-s>` wrote |
| `.lgtm/journal.jsonl` | what you wrote, sent and restored, for `lgtm recap` |
| `.lgtm/state.json` | the session, the turn count, where you read to |
| `.lgtm/config.toml` | this repository's settings, if you commit one |

<!-- hidden until the lgte app is public
| `.lgtm/phone.jsonl` | the phone's comments |
| `.lgtm/phone-review-N.md` | what the phone's Send wrote |
| `.lgtm/phone` | the phone attached right now, if one is |

The phone's pairing token and its audit log are the only things kept outside a
repository, in `~/.local/state/lgtm/` as `serve-token` and `serve.log`,
because they belong to the machine.
-->

Kill `lgtm` and restart it; you lose scroll position and nothing else.

---

## When something is wrong

**"not a git repository".** `lgtm` reads `git diff` for a living. The screen
shows which directory it means, so you can tell a wrong `cd` from a directory
that needs `git init`.

**The wheel scrolls the terminal instead of the review.** `lgtm` asks the
terminal to report the wheel, which is what makes it work inside `tmux`: recent
`tmux` hands the wheel to a pane only when the pane has asked for it, and puts
it into copy mode otherwise. The cost is that a drag selects nothing, because
the terminal is now sending those events here. Hold `Shift` to select the way
you always did, or set `scroll_lines = 0` under `[ui]` to hand the mouse back
to the terminal entirely.

**A setting was ignored.** A bad key is reported on the status line with the
file and the line. It never stops `lgtm` starting, and it only costs that one
key its value.

**`y` says copied but the clipboard is empty.** Under `tmux`, application OSC
52 is discarded unless `set-clipboard` allows it. `lgtm` uses `tmux
load-buffer` instead, so this should not happen; if it does, check that `tmux`
is on your `PATH`.

**Nothing is sent to the agent.** `lgtm` needs to know which pane your agent is
in. It infers the only other one; with more than two it will not guess. Instead
it copies your text to the clipboard, so nothing is lost, and opens a list of
every pane it can see. Type to narrow it, `<CR>` to connect. Picking one also
sends whatever was waiting, so the keystroke that opened the list is the one
that finishes.

The list is grouped by session, your own session first, with the panes running
something other than a shell at the top of each group and a `*` beside them.
Type `*` to see only those. An arrow in the column before it marks the pane
sends go to now, and the cursor starts there.

Beside the list, or under it in a narrow pane, is **the selected pane's own
screen**. That is the part worth knowing about: `%604` identifies a pane to
tmux and to nobody else, so the picker shows you what the pane is showing, and
you recognise your agent by what it is saying rather than by its number. The
whole list is captured in one call when the picker opens, so moving through it
costs nothing. tmux only; the other multiplexers list ids and get no panel.

`<Space>t` opens the same list on purpose, which is how you point `lgtm` at a
different agent without restarting it. `--pane` still works and is what you
want in a script: `%3` in tmux, `w1:p1` in herdr, `3` in WezTerm and kitty.
kitty calls its splits *windows* rather than panes, and `lgtm` says so too:
the flag is still `--pane`, because it is one flag.

Only tmux fills in the columns and the panel today; the others list ids, which
is all they report. Ghostty has no per-pane id at all, so there is nothing to
pick between: it sends to the focused split.

**kitty says `set allow_remote_control yes`.** kitty refuses to let any process
type into your terminal until you allow it. Put `allow_remote_control yes` in
`kitty.conf` and restart it. Until then `<CR>` degrades to the clipboard, which
still works; it is a paste away rather than a keystroke away.

### Which terminals it can type into

| | how | |
|---|---|---|
| **tmux** | `send-keys` | also carries the clipboard, because tmux's default `set-clipboard external` swallows an application's OSC 52 |
| **herdr** | `herdr pane send-text` | pane ids are `w1:p1`. Built for agents, so `send-text` inserts and never submits |
| **WezTerm** | `wezterm cli send-text` | detected by `$WEZTERM_PANE` |
| **kitty** | `kitten @ send-text` | needs `allow_remote_control yes` in `kitty.conf`, off by default and on purpose |
| **Ghostty** | AppleScript | **macOS, Ghostty 1.3+.** Needs Automation access the first time, and macOS will ask |
| **anything else** | OSC 52 | `<CR>` copies instead of sending. Still a paste away |

**Alacritty, iTerm2, Terminal.app** and the rest have no way for one program to
type into another's split, so `lgtm` falls back to the clipboard there. **Run
tmux or herdr inside them** and you get the full loop, which is what most
people already do, and why both are detected ahead of the terminal they are
running in.

**Ghostty is a special case.** It gained an AppleScript dictionary in 1.3, so
`lgtm` can type into another split, on macOS and after you allow it in
System Settings → Privacy & Security → Automation. Ghostty is also the one
terminal that does not tell a pane which pane it is: there is no
`$GHOSTTY_PANE`. `lgtm` takes the *focused* split as its own the first time it
needs to know, which is right because that is the split you just typed `lgtm`
into, but if you have moved focus first, pass `--pane N`. `osascript -e 'tell
application "Ghostty" to get id of every terminal'` lists them.

### Reviewing something other than the working tree

| | |
|---|---|
| `lgtm` | HEAD against the working tree: the default, and what the tool is about |
| `lgtm diff main`<br>`lgtm --base main` | your whole branch, **including what you have not committed**. Live: the tree is still the right-hand side, so it still updates as the agent writes |
| `lgtm diff main HEAD`<br>`lgtm diff main..HEAD`<br>`lgtm --base main --target HEAD` | committed work only, as two trees. **Static:** nothing can move, so the watcher, the snapshots and the mark are all off |
| `lgtm --pr 123` | a pull request, the way GitHub shows one: the head against the commit it branched from, not against the tip of the base branch. Bare `--pr` takes the current branch's. **Static**, and it needs `gh` installed and logged in |

The badge says which: `main` or `main..HEAD` in the accent instead of `NORMAL`,
because a diff against a branch looks exactly like a diff against HEAD and
reading one as the other is the mistake worth preventing.

**Snapshots are not happening.** They need a git repository, and a turn is
taken ten seconds after the agent *stops* writing. Changes made in the first
half-second of a session are part of the starting state rather than a turn.

### Reading the numbers without opening the screen

```
lgtm status
```

One table, printed and gone: what changed, by how much, and when each file was
last written.

```
 ○ B  logo.png                                  1d ago
 ● R  src/core/{old => new}/app.zig    +3   −3  2h ago
      src/ui/
 ◐ M    ├─ app.zig                    +12   −4  27m ago
 ● D    ├─ app_old.zig                  0  −99
 ○ A    └─ status.zig                +210    0  just now
   ?  notes.txt                        +4    0  1m ago

      6 files  +229  −106  against HEAD
      ● staged +11 −106   ◐ both   ○ unstaged +214 −0   ? untracked +4
```

`M A D R B` is modified, added, deleted, renamed, binary - a letter as well as
a colour, because this output is usually a pipe and a pipe has no colours. A
deleted file has no age: there is nothing left on disk to ask. A binary one has
no counts: it has no lines.

The mark in front of the letter is how much of that file is in the index:
**●** all of it, **◐** some of it, **○** none of it. An untracked file has no
mark and takes a **?** instead of a letter - it is on neither side of the
index, and showing it as `A` made it identical to a file deliberately staged
for addition. The key only prints when the index has something to say: a tree
where nothing is staged is every row marked ○, which needs no explaining.

The key is also where the lines are divided: how many are in the index, and how
many are still outside it. A row's own counts stay the whole change against
the base (HEAD unless `--base` says otherwise), the same numbers the review
shows, and a partly staged file's lines go into both sums by the share git
reports. The two sides need not add up to the
total: a line staged and then deleted again counts once on each side and not
at all in the whole.

A partly staged row also shows its own two shares after its counts, each
behind the mark of its side. A dim line over the table names the columns; a
pipe does not get one. In a narrow pane the age goes first, then the shares,
and a name wider than its column is cut to it.

The marks are glyphs as well as colours, for the same reason the letters are,
and `[ui] icons = "ascii"` spells them `* o .`. With `--target` or `--pr` the
column goes entirely: two refs have no index between them.

A directory holding more than one changed file becomes a header with its files
under it - which is what makes the shape of a turn visible: six files under
`src/ui/` is one piece of work, six files in six directories is another. A lone
file keeps its whole path, because one file is not a tree, and so does a rename
that left its directory: `src/{ui => core}/app.zig` belongs to neither end.

**Piped, the table stays flat** - every row carries its whole path again, so
`lgtm status | grep src/ui` and copying a path out of a row both keep working.
Same rule as the colours. On a pane too narrow for everything, the ages go
before the paths do.

It takes the same flags the review does, and means the same things by them:
`lgtm status --base main`, `lgtm status --pr 123`, and `[review] ignore` - what
the patterns kept out is counted in the last line rather than left silent. With
`--target` or `--pr` the ages go: the file on disk is not the file being
reported, and its mtime would be answering a question nobody asked.

### Using it instead of git

```sh
lgtm diff          # lgtm's own, and the reason this tool exists
lgtm status        # lgtm's own
lgtm log -p        # git's, unchanged
lgtm commit -m x   # git's
lgtm git diff      # git's diff, when that is the one you want
```

Any word `lgtm` has no command of its own for is handed to git with the
arguments exactly as typed, and `lgtm` exits with git's exit code. The terminal
is git's while it runs, so a pager still pages, a prompt still prompts, commit
still opens your editor, and the colours are git's own.

The words `lgtm` answers itself are `diff`, `status`, `risk`, `recap`,
`themes`, `serve`, `agent`, `help` and `version`. The list grows only where the
answer here is better than the answer there - or, as with `risk` and `recap`,
where there is no answer there at all. `lgtm git <command>` reaches past them.

`lgtm diff` is the review this tool opens with no word at all, and it takes
refs the way git writes them: `lgtm diff main`, `lgtm diff main HEAD`,
`lgtm diff main..HEAD`.

**What it cannot express, it hands to git.** `lgtm diff --stat`,
`lgtm diff -- src/auth.zig`, `lgtm status --porcelain`, `lgtm diff a...b` - none
of those are things this tool has an answer for, and all of them are questions
git was going to be asked anyway. They run, with git's output and git's exit
code. The rule is one sentence: **lgtm answers what it can, and everything else
is git's, verbatim.**

`git init` is not among them, on purpose: writing an `lgtm` config is
`lgtm --init`, so `lgtm init` makes a repository, the way a hand that typed it
expected.

**The first word decides.** `lgtm log --once` sends `--once` to git, not to
`lgtm` - once a word is git's, everything after it is too. A leading *flag* is
never git's: `lgtm --once` is `lgtm`, and `lgtm git -c core.pager=cat log` is
how an exotic git invocation gets through.

### What the change did to the tests

```
lgtm risk
```

The one question here that git cannot answer. `git diff` shows a deleted test
and an added skip exactly the way it shows a renamed variable - as lines - and
that is the part of a diff people skim. Weakening a test is the cheapest way
to turn a red build green, and it is the change a reviewer is least likely to
catch.

```
 src/auth.zig  2 tests removed, 3 fewer assertions
    5  − test "rejects an expired token" {
   10  − test "rejects a token from another issuer" {

 src/parse.go  1 skip added
    4  + t.Skip("flaky in CI")

 2 files check less than they did: 2 tests removed, 1 skip added, 3 fewer assertions
```

**It exits 1 when something was weakened**, so a build can ask too:

```yaml
- run: lgtm risk --base origin/main
```

A removed test and an added skip fail it. A fallen assertion count does not,
because a refactor that merges two checks into one looks the same from here,
and a check that cries wolf is a check somebody switches off. `--strict` makes
it fail on that too.

It reads content, never paths: Zig keeps its tests inside the source file, so a
rule that only looked in `tests/` would miss almost all of them. A rename nets
to zero - one declaration left, one arrived - and a language nobody has
described is silent rather than guessed at. It misses things rather than
inventing them, which is the side to err on.

Inside the pane this is the same scan `]w` walks, so a finding printed here is
a place you can go and read.

### What happened this session

```
lgtm recap
```

The agent's turns and what you said about them, on one timeline, newest last:

```
 33m ago  turn 1    src/auth.zig  +31 −8  in 3 files
 25m ago  comment   src/auth.zig:47  why drop the null check?
 23m ago  sent      Please address the review in .lgtm/review-1.md
  5m ago  turn 2    src/auth.zig  +4 −1  ↺ 1
  2m ago  restored  src/auth_test.zig  from turn 1

 turns: 2, from you: 3
```

For coming back after lunch, or for starting a fresh agent that knows nothing
about the last one: piped, it is plain text with nothing cut, so
`lgtm recap > notes.txt` is something you can hand it.

It shows the last session. `lgtm` starts a new one when it opens and the last
turn is over four hours old. A pull request read within four hours after a
session counts as part of it. `↺ 1` is the agent putting a file back to how
turn 1 left it.

It knows what you did in `lgtm` and nothing else. A prompt typed straight into
the agent's own pane is not here, nor is one from the phone, nor a reply on a
pull request. A turn is whatever changed the working tree, so your own edits
count as one too. Your half is kept in `.lgtm/journal.jsonl`, on this machine
and out of git. When `lgtm` starts and finds it past 256 KB, it keeps the
newest 128 KB.

### Aliasing git to lgtm

```sh
alias git=lgtm
```

This works, and it is what the fall-through above is for. Everything git does,
`lgtm` does - `add -p`, `commit`, `rebase -i`, `push`, `log -p`, `stash list` -
with the terminal handed over, so pagers page and prompts prompt. What changes
is the handful of questions `lgtm` answers better:

| you type | you get |
|---|---|
| `git diff` | the review, in the pane |
| `git diff --stat`, `git diff -- path` | git's, unchanged |
| `git status` | the table, with counts and ages |
| `git status -s`, `git status --porcelain` | git's, unchanged |
| `git risk` | what the change did to the tests |
| `git recap` | what happened this session |
| `git help rebase` | git's man page |
| `git add -p`, everything else | git's, unchanged |

Two differences worth knowing before you put it in your shell rc:

- `git --version` and `git -v` print **lgtm's** banner, not git's. `lgtm git
  --version` gets git's. Scripts are unaffected - a shell alias is not seen by
  scripts, by other programs, or by non-interactive shells.
- `git diff` opens a full-screen pane instead of printing. If you wanted the
  text, `git diff --stat` and friends still print, and `lgtm git diff` prints
  the whole thing.

`lgtm git <command>` always reaches the real one, whatever the alias says.
