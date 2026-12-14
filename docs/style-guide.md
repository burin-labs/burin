# House style guide

Rules for every page we publish, across Burin Code and Harn.

This is a reference. Look up the rule you need and go. If a rule and a page
disagree, the rule wins and the page is a bug.

Harn authors should also read the `harn-docs` skill (`harn skill get harn-docs
--full`). It covers Harn-specific authoring. This page covers house rules that
apply in all three repositories.

## Who you are writing for

Write for a busy reader who has a task and no context. They are smart and they
are in a hurry. They have not read the rest of the site.

Two readers matter most:

- A developer who wants to finish one task.
- An executive who wants to know what a thing does and what it costs them.

Neither reader wants your reasoning. Both want the answer first.

## Reading level

Target grade 9 or below on the Flesch-Kincaid scale. Measure it per page:

```sh
pnpm run check:reading-level docs/your-page.md
```

The script strips frontmatter, code, tables, tags, and link targets, then scores
what is left. It counts each heading and each list item as its own unit, because
a reader parses them that way. Run it before you ship the page.

A score is a floor, not a proof. Flesch-Kincaid measures word and sentence
length. It cannot see jargon. A page can score grade 8 and still be unreadable
because every noun in it is a product term the reader has never met. If you
score well and the page still feels hard, the problem is undefined vocabulary.

Three habits carry most of the score:

- One idea per sentence.
- Cut a clause before you shorten a word.
- Prefer the short word when it means the same thing.

## One page, one mode

Every page serves exactly one of the four [Diátaxis](https://diataxis.fr/)
modes. A page that serves two serves neither. If you cannot pick one, you have
two pages.

| Mode | The test it must pass | Reader is |
| --- | --- | --- |
| Tutorial | A beginner follows it start to finish and reaches one success. | Learning |
| How-to | A reader with a goal gets the shortest reliable path to it. | Working |
| Reference | A reader looks up one fact and leaves. | Checking |
| Explanation | A reader understands why it is built this way. | Deciding |

Fast check: a tutorial promises an outcome, a how-to assumes one, a reference
promises nothing, and an explanation argues.

Where each mode lives:

| Repository | Tutorial and how-to | Reference | Explanation |
| --- | --- | --- | --- |
| burin-code | `site/src/content/help/en/` with a `category` in frontmatter | Same corpus, `category: "reference"`; internal contracts in `docs/` | `docs/design/` for records, help corpus for reader-facing |
| harn | `docs/src/tutorials/`, `docs/src/cookbooks/` | `docs/src/` root, `docs/src/spec/`, `docs/src/stdlib/` | `docs/src/concepts/`, `docs/src/adr/` |

In burin-code the `category` frontmatter is the declaration and it is checked.
Set it honestly. A how-to labeled reference is a lie a checker cannot catch.

Evidence records are not documentation. Dated eval reports, audits, and design
records describe what was true on a day. Say so near the title, so a reader
cannot mistake a proposal for shipped behavior.

## Voice

- Write in second person. "You set the key", not "the user sets the key".
- Use plain product words in anything a customer reads. Say "the agent asks
  before it edits a file", not "the approval gate intercepts a mutation".
- Keep protocol and model jargon in reference and diagnostics pages, where a
  reader has come looking for exactly that term.
- Define a moving part the first time you use it, in the same sentence or the
  next one. If you cannot define it in one line, it does not belong on this page.
- Say what breaks for a person before you explain the mechanism.
- Use they and them for a person whose pronouns you do not know.
- Use American spelling. Write color, behavior, center, canceled, labeled,
  organize, analyze, catalog, and defense. Write license for both the noun and
  the verb; there is no licence. Every page on burincode.com is American, so a
  British spelling reads as a page from somewhere else.

  This applies to prose. Leave an identifier alone: if the code spells a field
  `colour`, the reference page spells it `colour` too, because the reader has to
  type it.

  The reader-facing help corpus is already clean. Internal `docs/` is not, and
  carries about a hundred British spellings, mostly `cancelled` and `behaviour`.
  Fix them as you touch a page rather than in one sweep.

## Headings and formatting

- Sentence case for every heading. "Connect a model provider", not "Connect a
  Model Provider". Capitalize only the first word and proper nouns.
- One `#` per page, and it names the page.
- No em dashes in prose you write. Use a comma, a colon, or two sentences.
  Leave an em dash alone if a person wrote it.
- Tables for anything enumerable. Prose for anything with a because in it.
- Wide content scrolls in its own container. A page must never scroll sideways.

## Prose to cut

Cut these on sight. They are the patterns that make writing read as filler.

- **Filler.** "It is worth noting that", "in order to", "simply", "just".
  Delete the phrase and check whether the sentence lost anything. It did not.
- **Hedging.** "May potentially", "could possibly", "generally tends to". Either
  you know, or you say what you do not know and why.
- **Restating.** A closing paragraph that repeats the section above it. Stop
  when the point is made.
- **Vague over concrete.** "Improves performance" is not a claim. "Cuts cold
  start from 2.1s to 0.4s" is.
- **Forced contrast.** "This is not just X, it is Y." Say Y.
- **Unfalsifiable praise.** "Powerful", "seamless", "robust". If no measurement
  could contradict it, it carries no information.
- **The rule of three.** Three comma-separated items in a row is a rhetorical
  tic, not a fact. It is the single most common finding on our own pages. Keep a
  list of three when there are exactly three things. Cut it when the third item
  is there for rhythm.

## Code and commands

- Fence every block and tag it with a language: `sh`, `json`, `rust`, `swift`,
  `harn`, `text`.
- Show the command a reader can paste. No shell prompt characters in the block.
- **Never document a flag that does not exist.** Verify every flag against the
  binary before you write it down:

  ```sh
  burin headless agent --help
  harn run --help
  ```

  Check against the argument definitions on `origin/main`, not against an
  installed binary. An installed binary cannot tell you whether a flag was never
  implemented or landed after your build. That mistake produced real doc bugs
  in both directions.

- Prefer a generated page over a written one wherever a typed source already
  owns the facts. A generated page cannot describe a flag the parser does not
  have. Current generators:

  | Page | Source of truth |
  | --- | --- |
  | `docs/headless-cli-reference.md` | the clap command tree, via `make headless-reference` |
  | `site/src/content/help/en/keyboard-shortcuts.mdx` | `spec/keybinding-catalog.json` |
  | harn `docs/src/cli-reference.md` | harn's own argument definitions |
  | harn `docs/src/spec/language/` | `spec/chapters/`, via `make sync-language-spec` |

- Never hand-edit a generated page. Edit its source and regenerate. A generated
  page says so in its first line.
- Enforcement is a drift check, not review. Each generated page has a test that
  re-renders it and fails when the committed copy disagrees.

## Claims and gaps

Every product claim points at the thing that proves it.

- A claim about behavior names the code path, the test, or the command that
  demonstrates it.
- A screenshot proves presentation. A spinner proves animation. A test count
  proves inventory. None of the three proves a product claim.
- Where you must hedge because the repository does not yet settle the question,
  mark it so the gap has an owner:

  ```markdown
  Recovery from a provider timeout is not yet verified end to end.
  <!-- gap: #123 -->
  ```

  The marker is a comment, so it does not reach the reader. It does mean a real
  open issue exists. A hedge without a marker is a claim we have quietly
  abandoned.

- Preserve uncertainty. If the evidence supports a weaker statement, make the
  weaker statement.

## Links and file names

- File names are lowercase kebab-case, and they name the topic:
  `permission-policy.md`, not `PermissionPolicy.md` or `perms.md`. Existing
  uppercase names stay until the page is rewritten.
- Link with a relative path inside a repository: `[Engineering
  principles](engineering-principles.md)`. Link text says what the reader gets,
  never "here" or "this page".
- A reference page names the artifact that owns each fact, and links to it.
- Cross-repository links use the full URL, because the reader may not have the
  other repository.

## Page shapes worth copying

Structure only. Do not copy anyone's words or examples.

- **Split a config surface into three pages.** A short how-to on where the file
  lives and how precedence works, an exhaustive generated table of every key,
  and a paste-ready sample. Keeping the table out of the how-to is what lets the
  how-to stay readable.
- **Generate the exhaustive table, write the flags page by hand.** Key tables
  come straight from a schema. Flags need cross-links, version notes, and worked
  examples that help output cannot carry.
- **Open every page with one line saying what it lets you do.** Then go straight
  to the task.
- **Index troubleshooting by the error string, not by symptom.** Quote the
  literal text next to the fix, so the page is searchable by what is already in
  the reader's terminal.
- **Give precedence its own section, with a diagram or a table.** Precedence is
  where every configuration system's documentation fails.
- **Ship a machine-readable page index.** One file listing every page and its
  section. Cheap to generate, and it makes every later audit a single fetch.

## How this guide is enforced

| Rule | Enforced by |
| --- | --- |
| Reading level | `pnpm run check:reading-level <page>` |
| American spelling | `git grep -nIiE 'behaviour\|centre\|colour\|licence\|organis\|recognis\|labell\|cancell\|analyse\|catalogu\|defence\|artefact\|whilst' -- '*.md' '*.mdx'` |
| Markdown style, headings, links | `pnpm run lint:md` |
| Frontmatter, categories, anchors | `pnpm run check:docs` |
| Generated pages match their source | the drift test that owns each page |
| Flags exist | the same drift tests, plus `--help` before you write |

The rest is review. If you find a rule here that no check enforces and that
keeps getting broken, the fix is a check, not a louder rule.
