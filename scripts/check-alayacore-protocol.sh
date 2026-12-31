#!/usr/bin/env bash
# Seven facts about AlayaCore's wire protocol are duplicated inside AlayaFace, and
# every one of them goes stale silently when the core moves:
#
#   1. message_version   — the number this adapter pins and the core announces.
#                          Nothing in CI compares them: the probe needs a
#                          binary, and AlayaCore is a separate repo, absent
#                          here. When v12 landed the pin sat at 11 and the only
#                          symptom was a home-screen banner telling users to
#                          DOWNGRADE their core while sessions kept running.
#   2. the tag alphabet  — a tag the adapter does not know is a frame it handles
#                          by accident (CE, v12's input end).
#   3. the broadcast
#       session states   — a state the adapter does not read is a lifecycle
#                          event thrown away (SM session/closed, v12, which is
#                          precisely what a client should wait for instead of
#                          inferring the end from EOF on stdout).
#   4. the command
#                       vocabulary — a command we send that the core renamed
#                       comes back as a REQUEST_UNKNOWN_COMMAND CO at best, and
#                       (4b) a command the CLIENT renders a result for that we no
#                       longer send is an arm that can never run: the status line
#                       it would have written is gone with no error.
#   5. the input modality
#       vocabulary      — the CONTENT KINDS a user message may carry, i.e. the
#                       set `model.conf`'s `input_modalities` is validated
#                       against. The config schema check compares key NAMES and
#                       cannot see a value vocabulary, so a kind the core adds
#                       is a declaration this client refuses as a typo — which
#                       blocks a save the core accepts, the mirror image of the
#                       rule that the client must not outdo `validateModel` —
#                       and a kind the core drops is a declaration it skips the
#                       whole entry over.
#   6. the protocol-type
#       vocabulary      — the values `model.conf`'s `protocol-type` takes, the
#                       same set `validateModel` checks against. Same shape as
#                       5 and the same damage in both directions: the client's
#                       editor offers only what it lists, so a protocol the core
#                       added is unselectable, and a value the client still
#                       writes under the old spelling is one `validateModel`
#                       rejects — which SKIPS the whole model entry, the loss
#                       this repo's checks exist to prevent. v22 moved both:
#                       `openai`→`openai-chat-completions` and two protocols
#                       arrived, with no compatibility layer.
#
# This is the protocol-side twin of check-model-schema.sh, with the same two
# modes:
#
#   ./scripts/check-alayacore-protocol.sh
#
#   * AlayaCore checked out next door (or $ALAYACORE_DIR): read the five facts
#     from the authority, compare, and REFRESH the fixtures under testdata/.
#   * otherwise (CI): compare against those fixtures — what the last such run
#     left behind.
#
#   7. the built-in tool
#       name vocabulary — the names the core REGISTERS (`tools.BuiltinTools`),
#                       which `Session.ToolView` dispatches its per-tool
#                       rendering on. The core has renamed these twice (v24 made
#                       them bare verbs, v25 retired `search` outright), and
#                       nothing compared the two lists: an arm the core no longer
#                       registers is a rendering that can never run, and a tool
#                       the core adds falls through to the JSON fallback, so the
#                       diff view, the terminal block and the path header are
#                       silently lost for it. The same names also reach the user
#                       through `settings.conf`'s `builtin_tools` and a plan
#                       node's `tasks[].tools`, where a stale one is not a
#                       degraded render but a FATAL startup error — the core
#                       refuses to start on `unknown built-in tool(s)`.
#   8. each tool's
#       argument keys  — the names inside the `AF` start frame's `input` object,
#                       which `Session.ToolView`'s decoders read by name. Axis 7
#                       compares the tool NAMES and stops at the door; v27 moved
#                       the keys UNDER them and every axis was still green but
#                       the pin. `edit`'s `old-string`/`new-string` became
#                       `old`/`new` and `read`'s `start-line`/`num-lines` became
#                       `start`/`count`, and a decoder asking for a name the core
#                       no longer sends FAILS — which `editView` answers with the
#                       JSON fallback. Nothing errors, no test goes red: the
#                       edit's line diff just stops being a diff, and the user
#                       sees a wall of JSON where a red/green block used to be.
#                       The authority is the core's own schema source — the json
#                       tags on each tool's `*Input` struct, which is what
#                       `chat.MustGenerateSchema` turns into the schema the model
#                       is given and the keys that come back on the wire.
#
# When it goes red after an AlayaCore change, the fix is the eight things the
# list above names: bump both message_version constants, add the tag to both wire
# modules, decide where the new state is read (or record why not), mirror the
# command name, add the modality to `Session.ModelConfig.modalityVocabulary`,
# add the protocol type to `Session.ModelConfig.protocolVocabulary`, add or drop
# the arm in `Session.ToolView.viewToolInput`, and rename the keys that arm's
# decoder reads.
set -euo pipefail

# Every comparison in this script is a SORTED comparison, and `sort` without a
# pinned locale is not a fixed order: it collates by the ambient locale. Under
# en_US.UTF-8 "Af" sorts before "AF"; under C it is the other way round. So the
# same twelve tags come out in two different orders depending on whose machine
# ran this, and the two halves then disagree with themselves:
#
#   * the fixtures are written by whoever last ran this WITH the core checked
#     out, in that machine's order;
#   * CI has no core, so it sorts the fixtures' side and the wire modules' side
#     with the RUNNER's order — and the runner is C while the fixture is UTF-8.
#
# `diff -q` then reports two lists that contain exactly the same tags as
# different, and `comm` — which requires input sorted in the CURRENT collation —
# rejects both files and prints a diff built from nothing. The result is the
# worst kind of red: it names four tags (AF AX UF UX) as missing in BOTH
# directions and tells you to add them to wire.rs, where they already are. This
# is not hypothetical: that is exactly what CI reported, on a check that passed
# locally on the same commit, because the developer's locale and the runner's
# were not the same.
#
# Pinning C makes every sort, comm and diff below deterministic on every machine
# and every runner, which is what a check that compares two files has to be. It
# also makes the ASCII patterns above mean exactly ASCII.
export LC_ALL=C

# A name AlayaCore invents is lower-case kebab-case (its own rule: a config key,
# a payload field, an SM type, a command name, a status, an error code). Every
# extractor that reads one of those names uses this pattern, because a check
# written against `[a-z_]+` stops matching the moment the core hyphenates and
# then reports AGREEMENT while comparing nothing — the silent pass this whole
# script exists to avoid. Words the core did not rename (the content kinds, the
# session states) still match it; a hyphen is simply never there.
NAME_RE='[a-z][a-z0-9]*(-[a-z0-9]+)*'

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="${ALAYACORE_DIR:-$HOME/playground/alayacore}"
FIXDIR="$REPO/testdata"
FIX_VERSION="$FIXDIR/alayacore-message-version.txt"
FIX_TAGS="$FIXDIR/alayacore-wire-tags.txt"
FIX_STATES="$FIXDIR/alayacore-session-states.txt"
FIX_COMMANDS="$FIXDIR/alayacore-commands.txt"
FIX_MODALITIES="$FIXDIR/alayacore-input-modalities.txt"
FIX_PROTOCOL_TYPES="$FIXDIR/alayacore-protocol-types.txt"
FIX_TOOLS="$FIXDIR/alayacore-builtin-tools.txt"
FIX_TOOL_ARGS="$FIXDIR/alayacore-tool-args.txt"

R_CORE="$REPO/src-tauri/src/alayacore.rs"
G_CORE="$REPO/src-go/internal/core/core.go"
R_WIRE="$REPO/src-tauri/src/wire.rs"
G_WIRE="$REPO/src-go/internal/wire/wire.go"
C_WIRE="$CORE/internal/wire/wire.go"
# The session package was internal/agent until AlayaCore 9e84b034 renamed it
# ("the package that exported no Agent exports Session"). Resolve the directory
# rather than pinning one name, so a core at either generation is readable and a
# future rename degrades to require_min's "fix the extractor" instead of a
# silent empty result — which is what an extractor over a missing directory
# returns, and the failure mode this whole script exists to avoid.
C_SESSION_DIR="$CORE/internal/session"
[[ -d "$C_SESSION_DIR" ]] || C_SESSION_DIR="$CORE/internal/agent"
C_STATE="$C_SESSION_DIR/session_types.go"
C_PROTO="$CORE/internal/protocol/protocol.go"
C_SESSION="$C_SESSION_DIR/session.go"
C_COMMANDS="$CORE/internal/commands/commands.go"
C_KINDS="$CORE/internal/protocol/kinds.go"
# The content kinds' VALUES live in the wire package; protocol.go aliases them
# (TypeImage = wire.KindImage), so resolving one takes two files, not one.
C_MEDIA="$CORE/internal/wire/media.go"
# The built-in tool REGISTRY — the authority for the names a session can run, and
# therefore for the names this client renders per tool (section 7).
C_TOOLS="$CORE/internal/tools/tools.go"
MC="$REPO/src-elm/src/Session/ModelConfig.elm"
# The one client module that reads a CO's `name` and decides what to write for it
# (section 4b). Named rather than globbed over the client: a second module that
# grows a `case name of` would have to be added here, which is the point — the
# check covers the sites a reader can enumerate, not every file that contains
# the word "name".
C_HANDLERS="$REPO/src-elm/src/Session/Handlers.elm"
# The one module that renders a tool call differently per tool NAME (section 7).
# Named for the same reason as C_HANDLERS: the check covers the dispatch a reader
# can enumerate, not every file that happens to mention a tool.
C_TOOLVIEW="$REPO/src-elm/src/Session/ToolView.elm"

fail=0

# An extractor that silently returns nothing makes every comparison below pass
# while proving nothing — the lesson scripts/check-backend-parity.sh already
# applies to its own greps. The minimum is the smallest credible count for that
# fact, so a rename that breaks the grep is reported as a broken check rather
# than as agreement.
require_min() {
  local label=$1 n=$2 min=$3
  if (( n < min )); then
    echo "✗ protocol check broken: $label extractor found $n, expected at least $min — fix the extractor, do not delete the check"
    fail=1
    return 1
  fi
}

# ─── The core's side (the authority) ────────────────────────────────

core_version() {
  # The constant moved from internal/agent/session_types.go to
  # internal/protocol/sm.go when the protocol took ownership of the number
  # (AlayaCore 3892f2f0). Accept either home: an old core must still be
  # readable, and a moved constant must not make the check silently fall back
  # to the fixtures.
  local f v
  for f in "$C_STATE" "$CORE/internal/protocol/sm.go"; do
    [[ -f "$f" ]] || continue
    v=$(grep -vE '^[[:space:]]*//' "$f" |
      sed -nE 's/^const (messageVersion|MessageVersion)[[:space:]]*=[[:space:]]*([0-9]+).*/\2/p' |
      head -1)
    if [[ -n "$v" ]]; then
      printf '%s\n' "$v"
      return 0
    fi
  done
  return 1
}

# Every two-letter tag the core declares, in either direction.
core_tags() {
  [[ -f "$C_WIRE" ]] || return 1
  grep -oE 'Tag[A-Za-z]+ += +"[A-Za-z]{2}"' "$C_WIRE" |
    sed -E 's/.*"([A-Za-z]{2})"/\1/' | sort -u
}

# Map one agent-side lifecycle constant to the wire string it broadcasts.
#
# SessionState.String() returns a literal ("ready") in older cores and a
# protocol constant (protocol.SessionStateReady) since v17, so the reader
# follows one hop when it has to: the constant's definition is the only place
# the wire value lives. An unresolved name prints nothing, which the
# require_min above reports as a broken extractor rather than as agreement.
resolve_state() {
  local name=$1 const file value
  case "$name" in
    protocol.*)
      const=${name#protocol.}
      for file in "$C_PROTO" "$C_STATE"; do
        [[ -f "$file" ]] || continue
        value=$(sed -nE "s/^[[:space:]]*$const[[:space:]]*=[[:space:]]*\"($NAME_RE)\".*/\1/p" "$file" | head -1)
        if [[ -n "$value" ]]; then
          printf '%s\n' "$value"
          return 0
        fi
      done
      return 0
      ;;
    *)
      printf '%s\n' "$name"
      ;;
  esac
}

# Map one protocol-type constant to the wire string it names.
#
# `ProtocolOpenAIChatCompletions = "openai-chat-completions"` is a literal in
# protocol.go, the same shape as a content kind one level down.
resolve_protocol_type() {
  local name=$1 value
  for file in "$C_PROTO" "$C_KINDS"; do
    [[ -f "$file" ]] || continue
    value=$(sed -nE "s/^[[:space:]]*$name[[:space:]]*=[[:space:]]*\"($NAME_RE)\".*/\1/p" "$file" | head -1)
    if [[ -n "$value" ]]; then
      printf '%s\n' "$value"
      return 0
    fi
  done
  return 0
}

# The values `model.conf`'s `protocol-type` takes — `protocol.ProtocolTypes`,
# which is also what `validateModel` checks against, so this is the authority for
# the client's vocabulary. Declaration order is preserved and NOT sorted: the
# editor lists the choices in the core's order, so the comparison is against
# the same order the user sees.
core_protocol_types() {
  [[ -f "$C_PROTO" ]] || return 1
  local names const
  # One name per line, in declaration order. `|| true` for the same reason as
  # core_modalities: an empty result must reach require_min, not abort under
  # `set -e -o pipefail`.
  names=$(sed -n '/^var ProtocolTypes = \[\]string{/,/^}/p' "$C_PROTO" |
    sed -nE 's/^[[:space:]]*(Protocol[A-Za-z0-9]+),?[[:space:]]*$/\1/p' || true)
  [[ -n "$names" ]] || return 1
  while read -r const; do
    [[ -n "$const" ]] && resolve_protocol_type "$const"
  done <<< "$names" | grep -v '^$' || true
}

# Only the lifecycle states the core BROADCASTS, which is not the whole lifecycle
# vocabulary: `setState` is the single writer of a `session` SM frame and its
# guard names the phases that reach an adapter. `starting` and `initializing`
# exist but never do, so requiring this repo to read them would be requiring it
# to handle nothing. If that guard grows a phase, so does this list — and the
# comparison says so.
#
# Two spellings are accepted for the constant and the receiver, because the core
# de-stuttered them in 9e84b034 along with the package rename: the type was
# `SessionState` with `SessionStateReady`/`SessionStateClosed`, it is `State`
# with `StateReady`/`StateClosed` now. `Session[A-Za-z]+` alone matches nothing
# against a current core, and the empty result used to reach require_min as
# "the extractor is broken" — true, but it names the script rather than the
# rename, so accepting both keeps an older core readable too (the same tolerance
# core_version already applies to the constant's two homes).
core_states() {
  [[ -f "$C_SESSION" && -f "$C_STATE" ]] || return 1
  local phases
  # grep -o, not one sed substitution per line: `if phase == A || phase == B`
  # names TWO phases and a greedy `s/.*phase == /\1/` keeps only the last.
  phases=$(grep -oE 'phase == (SessionState[A-Za-z]+|State[A-Za-z]+)' "$C_SESSION" |
    sed -E 's/.*phase == //' | sort -u)
  [[ -n "$phases" ]] || return 1
  # Map each constant through the type's String() switch to the wire string,
  # under either receiver spelling.
  local body const name
  body=$(sed -n '/^func (s \(Session\)\?State) String/,/^}/p' "$C_STATE")
  [[ -n "$body" ]] || return 1
  while read -r const; do
    [[ -n "$const" ]] || continue
    name=$(printf '%s\n' "$body" |
      awk -v want="$const" '
        $1 == "case" { sub(/:$/, "", $2); hit = ($2 == want) }
        hit && $1 == "return" { gsub(/"/, "", $2); print $2; exit }
      ')
    [[ -n "$name" ]] && resolve_state "$name"
  done <<< "$phases" | sort -u
}

# The names the registry answers: the canonical constants plus the short
# forms, since the core resolves those before dispatch (a client may send
# either word; the built-in adapters resolve them at the input boundary, but
# the dispatcher applies commands.Canonical too).
core_commands() {
  [[ -f "$C_COMMANDS" ]] || return 1
  {
    grep -oE "CommandName[A-Za-z]+ += +\"($NAME_RE)\"" "$C_COMMANDS" |
      sed -E "s/.*\"($NAME_RE)\"/\1/"
    # The short-form table's KEYS are the words a client may send ("q"), so
    # they belong in the accepted set: the core resolves them before dispatch.
    sed -n '/^var shortForms/,/^}/p' "$C_COMMANDS" |
      sed -nE "s/^[[:space:]]*\"($NAME_RE)\":.*/\1/p"
  } | grep -v '^$' | sort -u
}

# Map one content-kind constant to the wire string it names.
#
# `TypeText = "text"` is literal; `TypeImage = wire.KindImage` aliases the wire
# package, whose `KindImage = "image"` is the value that actually travels. One
# hop is followed and no more: an unresolved name prints nothing, which
# require_min reports as a broken extractor rather than as agreement.
resolve_kind() {
  local name=$1 file value alias
  for file in "$C_PROTO" "$C_KINDS"; do
    [[ -f "$file" ]] || continue
    value=$(sed -nE "s/^[[:space:]]*$name[[:space:]]*=[[:space:]]*\"($NAME_RE)\".*/\1/p" "$file" | head -1)
    if [[ -n "$value" ]]; then
      printf '%s\n' "$value"
      return 0
    fi
    alias=$(sed -nE "s/^[[:space:]]*$name[[:space:]]*=[[:space:]]*wire\.([A-Za-z]+).*/\1/p" "$file" | head -1)
    if [[ -n "$alias" && -f "$C_MEDIA" ]]; then
      value=$(sed -nE "s/^[[:space:]]*$alias[[:space:]]*=[[:space:]]*\"($NAME_RE)\".*/\1/p" "$C_MEDIA" | head -1)
      if [[ -n "$value" ]]; then
        printf '%s\n' "$value"
        return 0
      fi
    fi
  done
  return 0
}

# The kinds a USER message may carry — `planeKinds[PlaneUser]`, which is also
# what `model.conf`'s `input_modalities` draws from, so this is the authority for
# the client's vocabulary. Sorted, because order is cosmetic here: the core's
# error message lists them in declaration order and the client's hint lists its
# own, and neither is a fact worth going red over.
core_modalities() {
  [[ -f "$C_KINDS" ]] || return 1
  local line
  # `|| true` on both pipelines: under `set -e -o pipefail` an extractor that
  # finds nothing would ABORT the script before require_min can report it as a
  # broken check — the silent-exit twin of the silent-pass this file exists to
  # avoid.
  line=$(grep -E '^[[:space:]]*PlaneUser:' "$C_KINDS" | head -1 || true)
  [[ -n "$line" ]] || return 1
  printf '%s\n' "$line" |
    sed -nE 's/[^{]*\{([^}]*)\}.*/\1/p' |
    tr ',' '\n' | tr -d ' ' |
    while read -r const; do [[ -n "$const" ]] && resolve_kind "$const"; done |
    grep -v '^$' | sort -u || true
}

# ─── Our side ───────────────────────────────────────────────────────

face_version() { grep -vE '^[[:space:]]*//' "$1" | sed -nE "s/.*$2[^=]*=[[:space:]]*([0-9]+).*/\1/p" | head -1; }
face_tags() { grep -oE 'TAG_[A-Z_]+: &str = "[A-Za-z]{2}"' "$R_WIRE" | sed -E 's/.*"([A-Za-z]{2})"/\1/' | sort -u; }

go_tags() { grep -oE 'Tag[A-Za-z]+ += +"[A-Za-z]{2}"' "$G_WIRE" | sed -E 's/.*"([A-Za-z]{2})"/\1/' | sort -u; }

# The Elm-side modality vocabulary. Anchored on the DEFINITION line and stopping
# at the closing bracket, so the type annotation above it (`: List String`) and
# any later list of strings cannot join in — a grep for quotes over the whole
# file would collect half of `fields`.
face_modalities() {
  # `|| true` for the same reason as core_modalities above: with no match this
  # pipeline fails, and `set -e` would kill the script before require_min says
  # "fix the extractor" — the failure that reads as a check that ran.
  sed -n '/^modalityVocabulary[[:space:]]*=/,/\]/p' "$MC" |
    grep -oE "\"($NAME_RE)\"" | tr -d '"' | sort -u || true
}

# The Elm-side protocol-type vocabulary, the same shape and the same reason:
# anchored on the definition, closed at the bracket, and NOT sorted — the editor
# lists the choices in the order the list is written, and the core lists them in
# its own declaration order, so the two are compared as ordered lists.
face_protocol_types() {
  sed -n '/^protocolVocabulary[[:space:]]*=/,/\]/p' "$MC" |
    grep -oE "\"($NAME_RE)\"" | tr -d '"' || true
}

# The names the core REGISTERS as built-in tools — `tools.BuiltinTools`, in the
# registry's own order. Sorted here because dispatch is a set lookup, not a
# sequence: the client matches a call's name against its arms, so reordering the
# registry changes nothing a reader can see. (`--builtin-tools` takes the same
# words, and the core rejects one it does not register, which is why this list is
# worth comparing at all.)
core_builtin_tools() {
  [[ -f "$C_TOOLS" ]] || return 1
  local names
  names=$(sed -n '/^var BuiltinTools = \[\]ToolRegistration{/,/^}/p' "$C_TOOLS" |
    grep -oE "Name: +\"($NAME_RE)\"" | sed -E "s/.*\"($NAME_RE)\"/\1/" || true)
  [[ -n "$names" ]] || return 1
  printf '%s\n' "$names" | sort -u
}

# The tool names this client renders differently, i.e. the case arms of
# viewToolInput — the same anchoring section 4b uses for renderCommandResult:
# from the definition to the next top-level declaration, then only a quoted name
# followed by `->`. That leaves out the `_ ->` fallback arm, which is not a tool
# name, and the keys the views read out of the arguments.
#
# Deliberately LOOSER than $NAME_RE, for the same reason as 4b's: a stale arm is
# the finding, not a broken extractor, so an underscore in it must still be
# collected and named rather than dropped by the pattern.
face_builtin_tools() {
  awk '/^viewToolInput/{f=1;next} f&&/^[^ \t]/{exit} f' "$C_TOOLVIEW" |
    sed -nE 's/^[[:space:]]*"([a-z][a-z0-9_-]*)"[[:space:]]*->.*/\1/p' |
    sort -u || true
}

# ─── Axis 8: the argument KEYS, per tool ────────────────────────────
#
# Axis 7 stops at the tool's name. This goes through the door: the keys inside
# the `AF` start frame's `input` object that a decoder asks for by name.
#
# Both sides are resolved through the registry rather than read off a list, so a
# tool the core adds or renames is followed without an edit here — the same
# property face_states has over the core's phase list.
#
# The comparison is a SUBSET, one direction only, and the asymmetry is the point:
#
#   a key this client READS that the core does not declare → the decoder fails,
#       and editView answers a failure with the JSON fallback. v27 is exactly
#       this: `old-string` stopped being a field, so `edit` silently stopped
#       being a diff. Red.
#   a key the core declares that this client does not read → not drift. `read`'s
#       `start`/`count` and `shell`'s `workdir` are arguments this client has no
#       business rendering, and requiring an arm per key would be requiring
#       noise. Requiring a reader of every key is how a check turns into a tax.
#
# So this axis answers one question: is anything here reading a name the core
# has stopped sending?

# The keys the core declares for one tool, from its schema source: the json tags
# on the `*Input` struct named by that tool's factory. Three hops, each one a
# resolution rather than a name copied down:
#
#   BuiltinTools{Name, New} → func New<Tool>() → MustGenerateSchema(XInput{})
#                           → type XInput struct → `json:"…"` tags
#
# The struct's tags are the authority because they are what `MustGenerateSchema`
# feeds the provider AND what the reply's `input` object is decoded back through,
# so the key that travels is the key written here.
core_tool_args() {
  [[ -f "$C_TOOLS" ]] || return 1
  local reg pairs tool factory file struct
  reg=$(sed -n '/^var BuiltinTools = \[\]ToolRegistration{/,/^}/p' "$C_TOOLS" || true)
  [[ -n "$reg" ]] || return 1
  # Registry block → `tool|factory` pairs. The FIRST line of the block is the
  # `var` header and matches nothing, so it drops out here rather than needing a
  # skip below.
  pairs=$(printf '%s\n' "$reg" |
    sed -nE 's/^[[:space:]]*\{New: ([A-Za-z0-9]+), Name: "([a-z][a-z0-9-]*)"\},?$/\2|\1/p' || true)
  [[ -n "$pairs" ]] || return 1
  while IFS='|' read -r tool factory; do
    [[ -n "$tool" && -n "$factory" ]] || continue
    file=$(grep -rl "^func $factory(" "$CORE/internal/tools"/*.go 2>/dev/null | head -1 || true)
    [[ -n "$file" ]] || continue
    struct=$(awk -v fn="$factory" '
        index($0, "func " fn "(") == 1 { inside = 1 }
        inside { print }
        inside && /^}/ { exit }
      ' "$file" |
      sed -nE 's/.*MustGenerateSchema\(([A-Za-z0-9]+)\{\}\).*/\1/p' | head -1)
    [[ -n "$struct" ]] || continue
    awk -v ty="$struct" '
        index($0, "type " ty " struct {") == 1 { inside = 1; next }
        inside && /^}/ { exit }
        inside { print }
      ' "$file" |
      sed -nE "s/.*json:\"($NAME_RE)[\",].*/\1/p" |
      while read -r key; do
        [[ -n "$key" ]] && printf '%s|%s\n' "$tool" "$key"
      done
  done <<< "$pairs" | sort -u
}

# The keys this client reads, per tool: `tool|key`.
#
# The arm's view function, plus every `…Decoder` definition that function names —
# one hop, which is the whole shape of this module (`editView` names
# `editFileDecoder`, and that is where the field names live). A second hop would
# mean a decoder calling a decoder, which nothing here does; if that ever
# happens the extractor comes up empty for the tool and require_min below says
# so, rather than the check passing on a tool it stopped looking at.
#
# The body anchor requires column 0 deliberately: awk's field splitting ignores
# leading whitespace, so an unanchored `$1 == fn` matches the ARM LINE inside
# viewToolInput (`            editView raw`) and returns the dispatch instead of
# the definition. `$2 != ":"` skips the type annotation directly above.
elm_def_body() {
  awk -v fn="$1" '
    inside { if (/^[^ \t]/) exit; print; next }
    /^[A-Za-z]/ && $1 == fn && $2 != ":" { inside = 1; print }
  ' "$C_TOOLVIEW"
}

face_tool_args() {
  local arms tool fn body decoders d
  # arm → view function, from viewToolInput's case. `_ ->` is not a tool and its
  # body holds no field, so the quoted-name pattern skips it by construction.
  arms=$(awk '
      /^viewToolInput[[:space:]]/ { inside = 1; next }
      inside && /^[^ \t]/ { exit }
      inside && /"[a-z][a-z0-9_-]*"[[:space:]]*->/ {
        match($0, /"[a-z][a-z0-9_-]*"/)
        tool = substr($0, RSTART + 1, RLENGTH - 2)
        pending = 1
        next
      }
      inside && pending && /^[[:space:]]*[A-Za-z][A-Za-z0-9]*[[:space:]]+raw/ {
        line = $0
        sub(/^[[:space:]]*/, "", line)
        split(line, fields, /[[:space:]]/)
        printf "%s|%s\n", tool, fields[1]
        pending = 0
      }
    ' "$C_TOOLVIEW" || true)
  # Empty output and status 0, NOT `return 1`: the call site is
  # `face_tool_args > "$tmp/tool_args_face"`, so a non-zero status under
  # `set -e` aborts the script before require_min can say anything — an exit 1
  # with no message, which is worse than the silent pass this check exists to
  # avoid because it looks like a failure someone should have read. Zero keys is
  # what turns a renamed anchor into "fix the extractor".
  [[ -n "$arms" ]] || return 0
  while IFS='|' read -r tool fn; do
    [[ -n "$tool" && -n "$fn" ]] || continue
    body=$(elm_def_body "$fn")
    decoders=$(printf '%s\n' "$body" |
      grep -oE '[A-Za-z][A-Za-z0-9]*[Dd]ecoder' | sort -u || true)
    {
      printf '%s\n' "$body"
      for d in $decoders; do
        [[ -n "$d" ]] && elm_def_body "$d"
      done
    } | grep -oE 'D\.field +"[^"]+"' | sed -E 's/.*"([^"]+)"/\1/' |
      sort -u |
      while read -r key; do
        [[ -n "$key" ]] && printf '%s|%s\n' "$tool" "$key"
      done
  done <<< "$arms" | sort -u || true
}

# Production source, with the test code removed. Rust's tests live in the same
# file (below `#[cfg(test)]`), and they quote things production never does — a
# test session id of "s1" would otherwise read as a command name here. Go's
# tests are separate files, and fakecore is excluded because it IMPLEMENTS the
# vocabulary rather than choosing it.
face_source() {
  local f
  for f in $(find "$REPO/src-tauri/src" -name '*.rs' | sort); do
    awk '/^#\[cfg\(test\)\]/{ exit } { print }' "$f"
  done
  for f in $(find "$REPO/src-go/internal" -name '*.go' ! -name '*_test.go' ! -path '*/fakecore/*' | sort); do
    cat "$f"
  done
}

# The command names this repo SENDS.
#
# Extraction is anchored on the send sites, so prose and comments cannot add a
# command to the list:
#
#   1. any line that calls the Rust `send_cmd`/`send_cmd!` or Go's
#      SendCmd/sendCmdLocked — every snake_case word it quotes;
#   2. a CmdMsg built by hand rather than through those helpers (close_session's
#      cancel and save, the model probe's sync), anchored at the start of the
#      line so a `rename` struct tag cannot join in.
#
# A site that picks the name with a runtime conditional is invisible to a
# line-shaped check: `send_cmd(..., name, ...)` quotes nothing. Those two are
# named below, and they are still validated against the core's registry every
# run — this list says WHICH names to look for, not that they are allowed. Add a
# conditional command name to the code and forgetting it here means the check
# stops covering that one name; the comment cites the sites so a reader can see
# the coupling.
face_commands() {
  local src; src=$(face_source)
  {
    printf '%s\n' "$src" |
      grep -E 'send_cmd|SendCmd\(|sendCmdLocked\(' |
      grep -oE "\"($NAME_RE)\"" | tr -d '"'
    printf '%s\n' "$src" |
      sed -nE "s/^[[:space:]]*[Nn]ame: *\"($NAME_RE)\".*/\1/p"
    # commands/cmd.rs::alayacore_confirm and handlers/cmd.go::ConfirmTool.
    printf '%s\n' tool-confirm tool-decline
  } | sort -u
}

# Where a session lifecycle state is ACTUALLY read: the two readers (they end a
# session on the terminal frame) and the two client predicates (readiness).
# Comments are stripped, because a state named in prose is a state nobody acts
# on — which is precisely the difference between "we handled v12" and "we read
# about v12", and what made an earlier version of this check green while the
# terminal frame was still being dropped.
LIFECYCLE_FILES=(
  "$REPO/src-tauri/src/reader.rs"
  "$REPO/src-go/internal/session/reader.go"
  "$REPO/src-elm/src/Session/Handlers.elm"
  "$REPO/src-elm/src/Plan/Update.elm"
)

face_states() {
  local f re
  # The states to look for come in as arguments — the core's list, not a copy
  # of it kept here. A state AlayaCore adds is then found, or missed, without
  # an edit to this script: that is the difference between a check and a
  # snapshot of what we knew when it was written.
  re='"('"$(printf '%s|' "$@" | sed 's/|$//')"')"'
  # An extractor that finds nothing must reach the per-state loop as an empty
  # list (which reports each missing state), not abort the whole script under
  # `set -e -o pipefail` — that failure mode reads as "the check passed
  # quietly" when it did not run at all.
  {
    for f in "${LIFECYCLE_FILES[@]}"; do
      case "$f" in
        # Rust's tests live in the same file; a state named only in a test
        # table is not a state the reader acts on.
        *.rs) awk '/^#\[cfg\(test\)\]/{ exit } { print }' "$f" ;;
        *)    cat "$f" ;;
      esac
    done
  } | grep -v -E '^[[:space:]]*(//|\*|--|/\*)' |
      grep -oE "$re" |
      tr -d '"' | sort -u || true
}

# ─── Resolve what is expected: the core if present, else the fixtures ──

if EXPECT_VERSION=$(core_version 2>/dev/null) && [[ -n "${EXPECT_VERSION:-}" ]]; then
  echo "AlayaCore: $CORE"
  REGEN=1
  mapfile -t EXPECT_TAGS < <(core_tags)
  mapfile -t EXPECT_STATES < <(core_states)
  mapfile -t EXPECT_COMMANDS < <(core_commands)
  mapfile -t EXPECT_MODALITIES < <(core_modalities)
  mapfile -t EXPECT_PROTOCOL_TYPES < <(core_protocol_types)
  mapfile -t EXPECT_TOOLS < <(core_builtin_tools)
  mapfile -t EXPECT_TOOL_ARGS < <(core_tool_args)
else
  echo "AlayaCore not found ($C_WIRE) — checking against the fixtures in $FIXDIR" >&2
  for f in "$FIX_VERSION" "$FIX_TAGS" "$FIX_STATES" "$FIX_COMMANDS" "$FIX_MODALITIES" "$FIX_PROTOCOL_TYPES" "$FIX_TOOLS" "$FIX_TOOL_ARGS"; do
    [[ -f "$f" ]] || { echo "✗ no fixture at $f — run this script with AlayaCore checked out" >&2; exit 1; }
  done
  REGEN=0
  EXPECT_VERSION=$(grep -v '^[[:space:]]*#' "$FIX_VERSION" | grep -v '^[[:space:]]*$' | head -1)
  # The four SET axes are re-sorted on read; the protocol-type axis is not.
  #
  # Reading a fixture without sorting it makes the check depend on the ORDER the
  # fixture happens to be stored in — and that order was chosen by whatever
  # locale the machine that last refreshed it had. That is how CI came to report
  # AF/AX/UF/UX as missing from both wire modules at once: same twelve tags, two
  # collations, `diff` calling them different and `comm` turning the disagreement
  # into four phantom tags. Sorting here makes the axis compare what it means to
  # compare — the SET — so a fixture written in any order, by hand or on any
  # machine, gives the same answer. The sibling schema checks have always done
  # this (`check-mcp-schema.sh`, `check-model-schema.sh` both end their fixture
  # read in `sort -u`); this script was the one that did not.
  #
  # `protocol-types` is deliberately LEFT UNSORTED: axis 6 compares declaration
  # ORDER, because the model editor renders its choices in the order the list is
  # written, and `comm` would hide a reordering that is a real (if cosmetic)
  # difference. Its diagnostics sort their own copies, so collation never reaches
  # `comm` there.
  mapfile -t EXPECT_TAGS < <(grep -v '^[[:space:]]*#' "$FIX_TAGS" | grep -v '^[[:space:]]*$' | sort -u)
  mapfile -t EXPECT_STATES < <(grep -v '^[[:space:]]*#' "$FIX_STATES" | grep -v '^[[:space:]]*$' | sort -u)
  mapfile -t EXPECT_COMMANDS < <(grep -v '^[[:space:]]*#' "$FIX_COMMANDS" | grep -v '^[[:space:]]*$' | sort -u)
  mapfile -t EXPECT_MODALITIES < <(grep -v '^[[:space:]]*#' "$FIX_MODALITIES" | grep -v '^[[:space:]]*$' | sort -u)
  mapfile -t EXPECT_PROTOCOL_TYPES < <(grep -v '^[[:space:]]*#' "$FIX_PROTOCOL_TYPES" | grep -v '^[[:space:]]*$')
  # Axis 7 is a SET like the other four: sorted on read, for the same reason.
  mapfile -t EXPECT_TOOLS < <(grep -v '^[[:space:]]*#' "$FIX_TOOLS" | grep -v '^[[:space:]]*$' | sort -u)
  # Axis 8 is a SET of `tool|key` pairs, sorted on read for the same reason.
  mapfile -t EXPECT_TOOL_ARGS < <(grep -v '^[[:space:]]*#' "$FIX_TOOL_ARGS" | grep -v '^[[:space:]]*$' | sort -u)
fi

[[ -n "$EXPECT_VERSION" ]] || { echo "✗ no message_version found in $C_STATE" >&2; exit 1; }
require_min "wire tag" "${#EXPECT_TAGS[@]}" 10 || exit 1
require_min "broadcast session state" "${#EXPECT_STATES[@]}" 2 || exit 1
require_min "registered command" "${#EXPECT_COMMANDS[@]}" 10 || exit 1
require_min "input modality" "${#EXPECT_MODALITIES[@]}" 3 || exit 1
# Two was the credible minimum before v22 added the Responses and Gemini
# protocols; the floor stays at two so an extractor that finds nothing is
# reported as broken, and the comparison against the fixture catches a
# partial extraction.
require_min "protocol type" "${#EXPECT_PROTOCOL_TYPES[@]}" 2 || exit 1
# Four was the registry's size through v24 and v25 (search retired in v25 took it
# from five to four). The floor stays at three so an extractor that finds nothing
# is reported as broken rather than as agreement, and the fixture comparison
# catches a partial extraction.
require_min "built-in tool" "${#EXPECT_TOOLS[@]}" 3 || exit 1
# Nine is what the four tools declare between them today (read 3, edit 3, write
# 2, shell 2 — minus nothing, since no two share a key across tools and the pairs
# are per-tool). The floor is six so that a hop of core_tool_args going stale —
# the registry's `{New:…, Name:…}` shape, the factory's `MustGenerateSchema(X{})`
# call, or a struct's json tags — is reported as a broken extractor. Four would
# let a resolver that found only one tool's keys pass, which is the silent-pass
# this check exists to avoid.
require_min "declared tool argument" "${#EXPECT_TOOL_ARGS[@]}" 6 || exit 1

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# `comm`'s contract is "both inputs sorted in the current collation", and it does
# not check it: hand it anything else and it prints a diff built from nothing.
# That is not a hypothetical — it is how this script came to report AF, AX, UF and
# UX as missing from BOTH wire modules at once, on a commit where all four were
# present, and it sent whoever read it to add tags that were already there.
#
# Sortedness is now guaranteed twice over (every extractor ends in `sort -u`, and
# the fixture reads sort too), but a guarantee nothing asserts is one edit away
# from being gone — the next axis added without a `sort -u` would fail the same
# quiet way. So assert it: an unsorted input is reported as the broken extractor
# it is, instead of being laundered into a vocabulary difference.
require_sorted() {
  local label=$1 file=$2
  if ! sort -c "$file" 2>/dev/null; then
    echo "✗ $label is not sorted — an extractor or a fixture read lost its \`sort -u\`"
    echo "  Every \`comm\` below assumes sorted input and will report a difference that"
    echo "  does not exist. Fix the extractor; do not read its output as a drift."
    fail=1
  fi
}

# 1. message_version, against both backends. check-backend-parity.sh already
#    asserts Rust == Go; this is the half it cannot see.
for side in "Rust|$R_CORE|SUPPORTED_MESSAGE_VERSION" "Go|$G_CORE|SupportedMessageVersion"; do
  IFS='|' read -r label file const <<< "$side"
  got=$(face_version "$file" "$const")
  if [[ "$got" != "$EXPECT_VERSION" ]]; then
    echo "✗ $label pins $const = ${got:-<missing>}; AlayaCore announces message_version $EXPECT_VERSION"
    echo "  Update $file — and read what the bump describes before doing it:"
    echo "  a new tag (checked in section 2), a new broadcast state (section 3),"
    echo "  a new command (section 4). All three are this repo's job too."
    fail=1
  fi
done

# 2. the tag alphabet, both backends.
face_tags > "$tmp/tags_rust"
go_tags > "$tmp/tags_go"
printf '%s\n' "${EXPECT_TAGS[@]}" > "$tmp/tags_core"
require_sorted "the core's tag list" "$tmp/tags_core"
require_min "wire tag (Rust)" "$(wc -l < "$tmp/tags_rust")" 10 || fail=1
require_min "wire tag (Go)" "$(wc -l < "$tmp/tags_go")" 10 || fail=1
require_sorted "Rust's tag list" "$tmp/tags_rust"
require_sorted "Go's tag list" "$tmp/tags_go"
for pair in "Rust|$tmp/tags_rust" "Go|$tmp/tags_go"; do
  IFS='|' read -r label file <<< "$pair"
  if ! diff -q "$tmp/tags_core" "$file" >/dev/null; then
    echo "✗ $label wire tag alphabet differs from AlayaCore's"
    echo "  the core defines, $label does not: $(comm -23 "$tmp/tags_core" "$file" | tr '\n' ' ')"
    echo "  $label defines, the core does not: $(comm -13 "$tmp/tags_core" "$file" | tr '\n' ' ')"
    echo "  A tag nobody knows is a frame that gets forwarded to a client which"
    echo "  parses it as nothing. Add it to $R_WIRE and $G_WIRE (or say why not)."
    fail=1
  fi
done

# 3. every broadcast state must be read somewhere.
face_states "${EXPECT_STATES[@]}" > "$tmp/states_face"
for state in "${EXPECT_STATES[@]}"; do
  if ! grep -qx "$state" "$tmp/states_face"; then
    echo "✗ AlayaCore broadcasts SM {\"type\":\"session\",\"data\":{\"state\":\"$state\"}} and nothing in AlayaFace reads it"
    echo "  Decide it where the two readers live: src-tauri/src/reader.rs and"
    echo "  src-go/internal/session/reader.go act on the lifecycle to end a"
    echo "  session; src-elm/src/Session/Handlers.elm owns readiness. A state"
    echo "  nobody reads is a lifecycle event thrown away — which is exactly how"
    echo "  v12's \`closed\` sat unhandled here until it was wired up."
    fail=1
  fi
done

# 4. every command we send must be one the registry answers. The reverse is NOT
#    required: AlayaFace implements a subset of the vocabulary on purpose.
face_commands > "$tmp/commands_face"
require_min "sent command (this repo)" "$(wc -l < "$tmp/commands_face")" 8 || fail=1
printf '%s\n' "${EXPECT_COMMANDS[@]}" > "$tmp/commands_core"
require_sorted "the core's command list" "$tmp/commands_core"
require_sorted "this repo's sent-command list" "$tmp/commands_face"
unknown=$(comm -23 "$tmp/commands_face" "$tmp/commands_core")
if [[ -n "$unknown" ]]; then
  echo "✗ AlayaFace sends command(s) AlayaCore does not register: $(echo "$unknown" | tr '\n' ' ')"
  echo "  That is a REQUEST_UNKNOWN_COMMAND CO for a user action, or silence. Either the"
  echo "  core renamed or dropped it, or this repo invented it."
  fail=1
fi

# 4b. every command name the CLIENT renders a result for must be one this repo
#     SENDS. This is the half of the command vocabulary that no cross-repo check
#     can see, because both sides are ours: the backend injects the CO's `name`
#     from the pending-commands registry — the name it put on the CI — so the set
#     the client can ever be handed is exactly the set we send, and an arm matching
#     a name nobody sends is unreachable.
#
#     It failed silently in practice. v22 hyphenated the commands, so the backends
#     sent `mcp-authorize`/`mcp-decline` while `Session.Handlers`'s renderCommandResult
#     still matched `mcp_authorize`/`mcp_decline`: the authorize and decline status
#     lines stopped reaching the transcript, with no error and no fallback. Its tests
#     stayed green because they fed the renderer the OLD name too — both sides moved
#     together and remained consistent, which is what a check has to be aimed at
#     differently to catch.
#
#     Both directions are checked: an arm for a name we no longer send is dead code
#     hiding a lost message, and a name we send that no arm covers is only a missing
#     line — but the same rename produces either, so the diff reports both.
face_rendered_commands() {
  # The case arms of renderCommandResult and nothing else: from its definition to
  # the next top-level declaration (the same anchor check-model-schema.sh uses for
  # ModelConfig's `fields`), then only lines that are a quoted name followed by `->`.
  # Anchoring on the ARM is what keeps the keys the results are read by ("path",
  # "history-id", "server") out of the list.
  #
  # Deliberately LOOSER than $NAME_RE — underscores included. The strict pattern
  # would reject a stale arm outright, and then the failure reads "fix the
  # extractor, do not delete the check" when nothing is wrong with the extractor:
  # the code has a render arm for a command name that no longer exists. Collecting
  # the loose set lets the subset check below name the stale arm, which is the
  # message a reader can act on. Anti-vacuity still holds: a rename that empties
  # this list trips require_min, and this pattern matches any lower-case word, so
  # it cannot quietly match nothing.
  awk '/^renderCommandResult/{f=1;next} f&&/^[^ \t]/{exit} f' "$C_HANDLERS" |
    sed -nE 's/^[[:space:]]*"([a-z][a-z0-9_-]*)"[[:space:]]*->.*/\1/p' |
    sort -u || true
}

face_rendered_commands > "$tmp/commands_rendered"
require_min "rendered command (this repo)" "$(wc -l < "$tmp/commands_rendered")" 3 || fail=1
comm -23 "$tmp/commands_rendered" "$tmp/commands_face" > "$tmp/commands_unrenderable"
if [[ -s "$tmp/commands_unrenderable" ]]; then
  echo "✗ AlayaFace renders a command result for a name it never sends: $(tr '\n' ' ' < "$tmp/commands_unrenderable")"
  echo "  The backend injects the CO's name from the name it put on the CI, so that arm can"
  echo "  never run — the status line it would have written is simply gone. The usual cause is"
  echo "  a rename applied to the send sites and not to the renderer (or the reverse)."
  fail=1
fi

# 5. every input modality the core admits must be one the client declares, and
#    the reverse. Both directions are errors, and they fail differently: a
#    missing one is the client refusing a legal declaration at Save (blocking a
#    save the core accepts — the mirror image of the `validateModel` rule), an
#    extra one is a declaration the core skips the WHOLE entry over.
face_modalities > "$tmp/modalities_face"
require_min "input modality (this repo)" "$(wc -l < "$tmp/modalities_face")" 3 || fail=1
printf '%s\n' "${EXPECT_MODALITIES[@]}" > "$tmp/modalities_core"
require_sorted "the core's modality list" "$tmp/modalities_core"
require_sorted "this repo's modality list" "$tmp/modalities_face"
if ! diff -q "$tmp/modalities_core" "$tmp/modalities_face" >/dev/null; then
  echo "✗ the input-modality vocabulary differs from AlayaCore's planeKinds[PlaneUser]"
  echo "  the core admits, AlayaFace does not declare: $(comm -23 "$tmp/modalities_core" "$tmp/modalities_face" | tr '\n' ' ')"
  echo "  AlayaFace declares, the core does not admit: $(comm -13 "$tmp/modalities_core" "$tmp/modalities_face" | tr '\n' ' ')"
  echo "  Both are model.conf bugs: the client refuses a value the core accepts at"
  echo "  Save, or writes one the core SKIPs the whole model entry over."
  echo "  Fix modalityVocabulary in $MC — do not widen it past the core."
  fail=1
fi

# 6. every protocol type the core speaks must be one the client's editor offers,
#    and the reverse. Unlike 5 this compares ORDER: the editor renders the
#    choices in the order the list is written, so a reordered list is a real
#    (if cosmetic) difference the diff reports, and `comm` would hide it.
face_protocol_types > "$tmp/protocol_types_face"
require_min "protocol type (this repo)" "$(wc -l < "$tmp/protocol_types_face")" 2 || fail=1
printf '%s\n' "${EXPECT_PROTOCOL_TYPES[@]}" > "$tmp/protocol_types_core"
if ! diff -q "$tmp/protocol_types_core" "$tmp/protocol_types_face" >/dev/null; then
  # comm needs sorted input; the comparison above is deliberately order-sensitive,
  # so the diagnostics sort their own copies rather than changing what is compared.
  sort "$tmp/protocol_types_core" > "$tmp/protocol_types_core.sorted"
  sort "$tmp/protocol_types_face" > "$tmp/protocol_types_face.sorted"
  echo "✗ the protocol-type vocabulary differs from AlayaCore's protocol.ProtocolTypes"
  echo "  the core speaks, AlayaFace does not offer: $(comm -23 "$tmp/protocol_types_core.sorted" "$tmp/protocol_types_face.sorted" | tr '\n' ' ')"
  echo "  AlayaFace offers, the core does not speak: $(comm -13 "$tmp/protocol_types_core.sorted" "$tmp/protocol_types_face.sorted" | tr '\n' ' ')"
  echo "  Both are model.conf bugs, and the second is the destructive one: a value the"
  echo "  client writes under a spelling the core renamed is rejected by validateModel,"
  echo "  which SKIPS the whole model entry — the model is deleted on save and the only"
  echo "  explanation is a CONFIG_MODEL_INVALID reply that arrives afterwards."
  echo "  Fix protocolVocabulary in $MC — do not widen it past the core."
  fail=1
fi

# 7. every built-in tool the core registers must have a rendering arm, and every
#    arm must be a tool the core registers. Both directions are drift, and they
#    cost different things:
#
#      a tool with no arm  → the call still RUNS, but viewToolInput falls through
#                            to the JSON fallback, so the diff view, the terminal
#                            block and the path header are silently lost for it.
#                            Nothing errors; the transcript just gets worse.
#      an arm for a tool the core does not register → dead code: a rendering that
#                            can never run, left behind by a rename that touched
#                            one side. This is 4b's shape exactly.
#
#    The names are also what a user types into settings.conf's `builtin_tools`
#    and a plan node's `tasks[].tools`, where the core is not forgiving at all:
#    DefaultTools returns `unknown built-in tool(s): …` and Setup turns that into
#    a refusal to start. So a stale name here is worth a red check even though a
#    missing ARM alone would only degrade the render.
face_builtin_tools > "$tmp/tools_face"
require_min "rendering arm (this repo)" "$(wc -l < "$tmp/tools_face")" 3 || fail=1
printf '%s\n' "${EXPECT_TOOLS[@]}" > "$tmp/tools_core"
require_sorted "the core's built-in tool list" "$tmp/tools_core"
require_sorted "this repo's rendering-arm list" "$tmp/tools_face"
if ! diff -q "$tmp/tools_core" "$tmp/tools_face" >/dev/null; then
  echo "✗ the built-in tool vocabulary differs from AlayaCore's tools.BuiltinTools"
  echo "  the core registers, Session.ToolView has no arm for: $(comm -23 "$tmp/tools_core" "$tmp/tools_face" | tr '\n' ' ')"
  echo "  Session.ToolView renders, the core does not register: $(comm -13 "$tmp/tools_core" "$tmp/tools_face" | tr '\n' ' ')"
  echo "  The first loses that tool's dedicated rendering to the JSON fallback; the second"
  echo "  is an arm that can never run. Both also mean a user copying the name into"
  echo "  settings.conf builtin_tools (or a plan node's tools) gets a core that REFUSES"
  echo "  TO START: unknown built-in tool(s). The core renamed these twice — v24 made"
  echo "  them bare verbs, v25 retired search — and neither rename was visible here."
  echo "  Fix viewToolInput in $C_TOOLVIEW to match the registry."
  fail=1
fi

# 8. every argument key this client READS must be one the core DECLARES for that
#    tool. One direction only, and the asymmetry is the finding: see
#    face_tool_args' comment for why a key the core declares and we do not read
#    is not drift (`read`'s start/count and shell's workdir are arguments this
#    client has no business rendering).
#
#    This axis was written after v27, and the reason is worth stating: v27 moved
#    `old-string`/`new-string` to `old`/`new` and `start-line`/`num-lines` to
#    `start`/`count`, and every axis above stayed green. Axis 7 compares the tool
#    NAME and `edit` was still `edit`; the pin went red, and a pin is a number
#    that says a format moved without saying where. The symptom in the running
#    app was not an error — editFileDecoder failed, editView caught the failure
#    and drew the JSON fallback, so an edit rendered as a wall of JSON instead of
#    a red/green diff, and nothing in the suite noticed because the fixtures fed
#    the renderer the old spelling too.
face_tool_args > "$tmp/tool_args_face"
require_min "decoded tool argument (this repo)" "$(wc -l < "$tmp/tool_args_face")" 5 || fail=1
printf '%s\n' "${EXPECT_TOOL_ARGS[@]}" > "$tmp/tool_args_core"
require_sorted "the core's declared tool-argument list" "$tmp/tool_args_core"
require_sorted "this repo's decoded tool-argument list" "$tmp/tool_args_face"
# `comm` on `tool|key` pairs: a key that appears under one tool and not another
# is a different pair, which is what per-tool attribution is for — reading
# `content` under `edit` would pass a union comparison and fail on the wire.
unreadable=$(comm -23 "$tmp/tool_args_face" "$tmp/tool_args_core")
if [[ -n "$unreadable" ]]; then
  echo "✗ Session.ToolView reads a tool-argument key AlayaCore does not declare"
  while IFS='|' read -r tool key; do
    [[ -n "$tool" ]] || continue
    declared=$(awk -F'|' -v t="$tool" '$1 == t { printf "%s ", $2 }' "$tmp/tool_args_core")
    echo "    $tool reads \"$key\" — the core declares: ${declared:-<none>}"
  done <<< "$unreadable"
  echo "  A D.field for a name the core does not send FAILS to decode, and the view"
  echo "  answers a failure with the JSON fallback: no error, no red test, just the"
  echo "  diff/terminal block/path header replaced by raw JSON. This is what v27 did"
  echo "  to \`edit\` (old-string/new-string → old/new) and nothing here saw it."
  echo "  Fix the D.field names in $C_TOOLVIEW to match the core's schema."
  fail=1
fi

# ─── Refresh the fixtures when the core was the authority ───────────
#
# Written unconditionally on a live-core run (not only on drift), so the
# fixtures always describe the core that was checked out — that is what makes
# the CI run meaningful.

fixture_header() {
  # $1 what the fact is, $2 where in AlayaCore it comes from.
  printf '# %s\n' "$1"
  printf '# Source: internal/%s.\n' "$2"
  printf '# Refreshed by scripts/check-alayacore-protocol.sh whenever it runs with\n'
  printf '# AlayaCore checked out. AlayaCore is a separate repo and absent from CI,\n'
  printf '# so this file is what the check compares against there.\n'
}

if (( REGEN )); then
  {
    fixture_header "message_version AlayaCore announces as its first boot frame" \
      "protocol/sm.go (const MessageVersion; it lived in agent/session_types.go before the protocol took ownership)"
    printf '%s\n' "$EXPECT_VERSION"
  } > "$FIX_VERSION"
  {
    fixture_header "wire tags AlayaCore defines, in either direction" "wire/wire.go"
    printf '%s\n' "${EXPECT_TAGS[@]}"
  } > "$FIX_TAGS"
  {
    fixture_header "the session lifecycle states AlayaCore BROADCASTS, i.e. the phases named in setState's guard — NOT the whole lifecycle vocabulary (starting and initializing exist but never reach an adapter). The type was SessionState with SessionStateReady/Closed until AlayaCore 9e84b034 de-stuttered it to State" \
      "${C_SESSION_DIR##*/}/session.go (setState), via the State type's String()"
    printf '%s\n' "${EXPECT_STATES[@]}"
  } > "$FIX_STATES"
  {
    fixture_header "command names AlayaCore's registry answers — canonical names and short forms. AlayaFace sends a subset; anything it sends that is NOT listed here comes back as REQUEST_UNKNOWN_COMMAND" \
      "commands/commands.go (CommandName* constants, shortForms)"
    printf '%s\n' "${EXPECT_COMMANDS[@]}"
  } > "$FIX_COMMANDS"
  {
    fixture_header "the content kinds a USER message may carry — planeKinds[PlaneUser], resolved through protocol.go's Type* aliases and wire/media.go's Kind* values. This is the vocabulary model.conf's input_modalities draws from, so Session.ModelConfig.modalityVocabulary must match it exactly" \
      "protocol/kinds.go (planeKinds), protocol/protocol.go (Type*), wire/media.go (Kind*)"
    printf '%s\n' "${EXPECT_MODALITIES[@]}"
  } > "$FIX_MODALITIES"
  {
    fixture_header "the protocol types the core speaks — protocol.ProtocolTypes, resolved through protocol.go's Protocol* constants. This is the vocabulary model.conf's protocol-type takes and what validateModel checks it against, so Session.ModelConfig.protocolVocabulary must match it exactly, IN ORDER: the editor lists the choices in that order" \
      "protocol/protocol.go (ProtocolTypes), resolved through its Protocol* constants"
    printf '%s\n' "${EXPECT_PROTOCOL_TYPES[@]}"
  } > "$FIX_PROTOCOL_TYPES"
  {
    fixture_header "the built-in tools the core registers — tools.BuiltinTools. These are the names a session can run, what Session.ToolView.viewToolInput dispatches its per-tool rendering on, and what settings.conf builtin_tools and a plan node's tasks[].tools accept: the core refuses to start on a name not listed here" \
      "tools/tools.go (BuiltinTools)"
    printf '%s\n' "${EXPECT_TOOLS[@]}"
  } > "$FIX_TOOLS"
  {
    fixture_header "the argument keys each built-in tool declares, as \`tool|key\` pairs — the json tags on the *Input struct its factory feeds to chat.MustGenerateSchema, which is what travels in the AF start frame's input object. Session.ToolView's decoders must read only these; a key they read that is not here fails to decode and the view falls back to raw JSON" \
      "tools/*.go (BuiltinTools → New<Tool> → MustGenerateSchema(XInput{}) → type XInput json tags)"
    printf '%s\n' "${EXPECT_TOOL_ARGS[@]}"
  } > "$FIX_TOOL_ARGS"
fi

if (( fail )); then
  echo "✗ protocol drift — see the lines above"
  exit 1
fi
echo "✓ protocol OK — message_version $EXPECT_VERSION; ${#EXPECT_TAGS[@]} tags; states [${EXPECT_STATES[*]}]; $(wc -l < "$tmp/commands_face") sent commands all registered (of ${#EXPECT_COMMANDS[@]}); input modalities [$(tr '\n' ' ' < "$tmp/modalities_face" | sed 's/ *$//')]; protocol types [$(tr '\n' ' ' < "$tmp/protocol_types_face" | sed 's/ *$//')]; built-in tools [$(tr '\n' ' ' < "$tmp/tools_face" | sed 's/ *$//')]; $(wc -l < "$tmp/tool_args_face") tool-argument keys all declared (of ${#EXPECT_TOOL_ARGS[@]})"
