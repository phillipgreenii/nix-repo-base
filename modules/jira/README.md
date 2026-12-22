# pjira — generic Atlassian Jira access tool

A tenant-agnostic Jira library (`pkg/pjira`) + CLI (`cmd/pjira`). It hard-codes no
tenant, credential location, or OS-specific behavior; ZR (and any other tenant)
specifics are injected as configuration at the edge.

> **TAG — future extraction:** this lives in `repo-base` only to satisfy the
> "no new flake input / no dependency cycle" constraint (see
> `docs/superpowers/specs/2026-06-26-generic-jira-access-tool-design.md` §5.2).
> It is intended to move to a dedicated repo. Keep it free of repo-base-specific
> coupling so the lift-and-shift stays cheap. Tracking bead: pg2-2x2d.

## Operations

- `pjira issue <KEY>` — one issue as JSON.
- `pjira search --jql "<JQL>" [--limit N] [--expand changelog[,comments]]` — `{items,truncated,next_page_token?}`.
- `pjira auth-status` — credential check.
- `pjira create --project <KEY> --type <NAME> --summary <TEXT> [--description <TEXT>]` — creates
  an issue; writes `{key,url}`. `--description` is plain text, encoded to Atlassian Document
  Format (`pjira.EncodeADFText`) before being sent. `--link TYPE:DIRECTION:OTHER-KEY`
  (repeatable) links the new issue at create time; see "Issue links".
- `pjira link-create <KEY> <TYPE> <inward|outward> <OTHER-KEY>` — link two issues; writes
  `{key,type,direction,other}`.
- `pjira link-delete <LINK-ID>` — delete a link by its id (`links[].id`); writes `{id,deleted}`.
- `pjira link-types` — list the instance's issue link types; writes
  `{items:[{id,name,inward,outward}]}` sorted by name. See "Issue links".
- `pjira transition <KEY> <TO>` — move an issue to the workflow state named `TO`; writes `{key,to}`.
- `pjira comment <KEY> <BODY>` — add a plain-text comment (ADF-encoded); writes `{key,id}`.

### Issue JSON

`pjira issue` returns one issue object; `pjira search` returns the same object for
each entry of `items`. Always present: `key`, `summary`, `status`, `issuetype`,
`labels`, `url`. Optional fields are omitted when empty, including:

- `status_category` — Jira's status category key for the issue's status, one of
  `new` (To Do), `indeterminate` (In Progress) or `done`. Lets a consumer ask
  "is it finished" without listing workflow-specific status names. The legacy
  "No Category" (`undefined`) and an absent category are both omitted.
- `parent` — the key of the parent issue (the Epic of a child issue, or the
  parent of a sub-task), e.g. `ENG-100`. Omitted when the issue has no parent.

Epic membership is read from `parent` only; the legacy Epic Link custom field is
not read (no tenant-specific custom field ids live in `pkg/pjira`).

### Issue links

`pjira issue` and `pjira search` request Jira's `issuelinks` field and expose each link
as one typed edge in a `links` array (omitted when the issue has none):

```json
"links": [
  {"id": "10001", "type": "Blocks", "direction": "outward", "key": "ENG-2",
   "inward": "is blocked by", "outward": "blocks"}
]
```

- `type` is the RAW Jira link type name (`Blocks`, `Relates`, a tenant's custom names).
  pjira never maps it to any other vocabulary; a consumer owns that mapping.
- `key` is the OTHER issue. `direction` says which side of the link it is on:
  `outward` means it is the link's outward issue, so this issue reads
  "`outward` wording + `key`" (`blocks ENG-2`); `inward` means it is the inward issue
  ("`inward` wording + `key`", `is blocked by ENG-1`). `inward` and `outward` are the
  link type's own wording for the two sides.
- `id` is what `link-delete` takes. `link-create` and create-time links return no id
  (Jira's `POST /rest/api/3/issueLink` answers 201 with no body); read the issue to get it.
- `link-create A Blocks outward B` makes A block B; `link-create B Blocks inward A` is the
  same edge. An unknown link type is Jira's own error, surfaced in the message.
- `pjira link-types` lists the link types the instance declares (`GET /rest/api/3/issueLinkType`):
  each `name` is a valid `TYPE` for `link-create` and `--link`, and is what `links[].type` reports.
  Jira's defaults (`Blocks`, `Cloners`, `Duplicate`, `Relates`) can be renamed or removed and an
  admin can add more, so a consumer that writes links by type name reads this list rather than
  assuming one. A 401 reads `unauthenticated`; an instance with linking disabled answers Jira's own
  error (with its message).

Design: create-time links are a repeatable `--link TYPE:DIRECTION:OTHER-KEY` on
`pjira create`, executed as follow-up `issueLink` POSTs after the issue exists (parsed
from the right, so a type name may contain a colon). This reuses the one write path of
`link-create` rather than Jira's `update.issuelinks` create payload, whose per-link
shape differs and cannot be tested against anything but the same endpoint. The cost is
that create and link are not atomic: if a link fails, the issue stays, `create` exits
non-zero with `issue KEY was created but a link failed`, and the `{key,url,links}` of
what succeeded is still written to stdout so the caller can finish with `link-create`.

### Configuration

The default config path is `$XDG_CONFIG_HOME/pjira/config.toml` (or
`~/.config/pjira/config.toml`). **BREAKING:** this moved from the old
`~/.config/jira/` directory when the tool was renamed `jira` → `pjira`; migrate
any existing config with `mv ~/.config/jira ~/.config/pjira`.

### Pagination

`pjira search` returns one page by default (`{items, truncated, next_page_token?}`).
`next_page_token` is present when more pages remain.

- `--cursor <token>` — fetch the single page at `<token>` (the `next_page_token`
  from a previous call). Lets a caller drive the loop itself.
- `--all` — loop every page internally and return the complete, concatenated
  result (`truncated:false`). Bounded by an internal safety cap; on a cap-hit the
  envelope is partial with `truncated:true` and a warning is written to stderr
  (exit 0). `--all` and `--cursor` are mutually exclusive.

### Rate-limit headers

Atlassian reports how much of the tenant's rate limit is left in response headers. pjira
conveys them for EVERY invocation on **stderr** (stdout is untouched, so a caller that
ignores the data sees exactly the output it saw before). For each HTTP response that
carries at least one of the headers below, pjira writes one line, as the response arrives
(so on a failure it comes before the error message):

```
pjira-ratelimit: {"status":200,"limit":100,"remaining":97,"near_limit":false}
pjira-ratelimit: {"status":429,"limit":100,"remaining":0,"near_limit":true,"retry_after_seconds":11,"reset":"2026-10-27T12:00:11Z","reason":"jira-burst-based"}
```

- **Format.** The literal prefix `pjira-ratelimit: ` (colon, one space), then ONE compact JSON
  object, then a newline. Select the lines by that prefix and ignore every other stderr line
  (errors, the `--all` truncation warning).
- **Fields.** Every field except `status` is omitted when its header is absent or
  unparsable, so "absent" is never confused with `0`:

  | JSON key              | Header                  | Type    | On                          |
  | --------------------- | ----------------------- | ------- | --------------------------- |
  | `status`              | (HTTP status code)      | integer | always                      |
  | `limit`               | `X-RateLimit-Limit`     | integer | every response              |
  | `remaining`           | `X-RateLimit-Remaining` | integer | every response              |
  | `near_limit`          | `X-RateLimit-NearLimit` | boolean | every response              |
  | `retry_after_seconds` | `Retry-After`           | integer | a 429 (some transient 5xx)  |
  | `reset`               | `X-RateLimit-Reset`     | string  | a 429 (the header verbatim) |
  | `reason`              | `RateLimit-Reason`      | string  | a 429 (the header verbatim) |

  `near_limit` is true below 20% capacity. `retry_after_seconds` is a MINIMUM delay per
  Atlassian; a fractional value is rounded up and an HTTP-date value is converted to seconds
  from now (never negative). `reason` is one of `jira-burst-based`,
  `jira-quota-tenant-based`, `jira-quota-global-based`, `jira-per-issue-on-write`.

- **One line per response, not per invocation.** `transition` makes two requests and
  `search --all` makes one per page, so they print several lines; the LAST line is the
  freshest reading. All error statuses (including 429) are covered, not only 2xx.
- **No headers, no line.** A tenant that sends none of them produces no `pjira-ratelimit:`
  line at all.
- **No secrets.** Only the headers above are copied; the line never carries the token,
  email, URL or any other header.

Library callers set `Client.OnRateLimit` (a `func(pjira.RateLimit)`) to receive the same
reading per response; `pjira.ParseRateLimit` parses one from a status and headers.
