module Plan.Types exposing
    ( TaskNode
    , Plan
    , planTypeMarker
    , defaultConcurrency
    , defaultMaxAttempts
    , schemaVersion
    , decodePlan
    , parsePlan
    , encodePlan
    , slugify
      -- Runner types (state machine logic lives in Plan.Runner)
    , NodeStatus(..)
    , RunStatus(..)
    , FailureRecord
    , NodeRunState
    , RunState
    , Effect(..)
    , emptyNodeRunState
    , emptyRunState
      -- Run state JSON (run.json persistence)
    , nodeStatusToString
    , nodeStatusFromString
    , runStatusToString
    , runStatusFromString
    , encodeRunState
    , decodeRunStateOverlay
    , applyRunStateOverlay
    , nodeRunStateDecoderPublic
    )

{-| Plan Mode data model: DAG plan schema, JSON codecs, normalization
and validation. Pure module — no ports, no side effects.

The on-disk schema (see docs/plan-mode.md §5):

    {
      "schema_version": 1,
      "name": "...",
      "goal": "...",
      "concurrency": 8,
      "default_max_attempts": 3,
      "tasks": [
        { "id": "t1", "title": "...", "prompt": "...",
          "depends_on": [], "preset": "Complex", "tools": "...",
          "max_attempts": 2 }
      ]
    }

Decoding is lenient (missing optionals get defaults); validation then
reports all readable errors (dup ids, unknown deps, cycles, ...). The
saved file is always the NORMALIZED plan (schema_version=1, defaults
filled) via `encodePlan`.
-}

import Dict exposing (Dict)
import Json.Decode as D
import Json.Encode as E


-- Constants


schemaVersion : Int
schemaVersion =
    1


defaultConcurrency : Int
defaultConcurrency =
    8


defaultMaxAttempts : Int
defaultMaxAttempts =
    3


maxConcurrency : Int
maxConcurrency =
    8


minConcurrency : Int
minConcurrency =
    1


{-| Top-level type marker for AlayaFace plan documents. The Create Plan
offer detector (Plan.Detect.hasPlanTypeMarker) only offers to create a
plan when an assistant message's ```json block EXPLICITLY carries this
marker — an ordinary ```json code sample in a normal chat no longer
triggers the button. REQUIRED (no backward compatibility, per user):
`validate` rejects documents without it or with a wrong value; saved /
exported plans always carry it (encodePlan).
-}
planTypeMarker : String
planTypeMarker =
    "alayaface-plan"


-- Model


type alias TaskNode =
    { id : String
    , title : String
    , prompt : String
    , dependsOn : List String
    , preset : Maybe String
    , tools : Maybe String
    , maxAttempts : Int
    }


type alias Plan =
    { schemaVersion : Int
    , name : String
    , goal : String
    , concurrency : Int
    , defaultMaxAttempts : Int
    , tasks : List TaskNode
    -- The top-level "type" marker. REQUIRED (P26, user: no backward
    -- compatibility): missing or wrong values are rejected by validate
    -- ("Missing top-level ... marker" / "Not an AlayaFace plan: ...").
    -- normalize keeps Just planTypeMarker so encodePlan always writes it.
    , planType : Maybe String
    }


-- Runner types (defined here so Types.elm stays the single model home;
-- state machine logic lives in Plan.Runner)


type NodeStatus
    = Pending
    | Starting
    | Running
    | Waiting
    | Succeeded
    | Failed
    | Blocked
    | Canceled
    -- The node's last assistant message was a plan JSON (delegation):
    -- a sub-plan was auto-created and the node is waiting for its
    -- result to be fed back (R-series recursion). No timeout applies;
    -- the parent run stays InProgress. Exits: feedback+continue →
    -- Running; manual TaskDone without delegation → Succeeded; Stop →
    -- Canceled.
    | WaitingForPlan


type RunStatus
    = NotStarted
    | InProgress
    | Paused
    | Completed
    | FailedRun
    | Stopped


type alias FailureRecord =
    { attempt : Int
    , reason : String
    , at : Int
    }


type alias NodeRunState =
    { nodeId : String
    , status : NodeStatus
    , attempts : Int
    , maxAttempts : Int
    -- P39/Phase B: the node session's CONVERSATION id (stable across
    -- forks — never rewritten when a fork replaces the physical
    -- instance). For a root conversation it equals the instance id, so
    -- pre-fork data is unchanged. Persisted in run.json as
    -- "conversation_id" (legacy "session_id" still decodes). The LIVE
    -- binding aspect is tracked separately (cleared on close); the
    -- conversation binding itself is what node matching uses.
    , conversationId : Maybe String
    -- The session that last ran this node. Kept even after the session
    -- was closed (failure/stop), so the DAG can reopen it (resume_session)
    -- from disk. sessionId is the LIVE binding (cleared on close).
    , lastSessionId : Maybe String
    -- Every session id ever bound to this node (attempt history, oldest
    -- first, deduplicated). Each id maps to a session dir on disk, so an
    -- old failed attempt can be reopened (resume_session) even after a
    -- retry replaced the live binding. Never cleared by retries/stop;
    -- only a fresh RunState starts empty.
    , attemptSessions : List String
    , failures : List FailureRecord
    , startedAt : Maybe Int
    , finishedAt : Maybe Int
    -- The final assistant answer of the node's last successful attempt
    -- (recorded when the task completes). Downstream prompts can
    -- reference it via {{<id>.output}} (Plan.Inject). Persisted so a
    -- resumed run can still inject upstream outputs. Nothing until the
    -- node succeeds (failures/retries don't record output).
    , output : Maybe String
    }


type alias RunState =
    { plan : Plan
    , runId : String
    , status : RunStatus
    , concurrency : Int
    , nodes : Dict String NodeRunState
    , startedAt : Maybe Int
    , finishedAt : Maybe Int
    }


type Effect
    = CreateSessionFor String
    -- SendPrompt sessionId promptText — the prompt text is carried by
    -- the effect (resolved by the runner from the plan) so the update
    -- layer never has to re-resolve it from possibly stale state.
    | SendPrompt String String
    | CloseSessionFor String String
    | ScheduleRetry String Int
    | PersistRunState
    | Notify String


emptyNodeRunState : TaskNode -> NodeRunState
emptyNodeRunState node =
    { nodeId = node.id
    , status = Pending
    , attempts = 0
    , maxAttempts = node.maxAttempts
    , conversationId = Nothing
    , lastSessionId = Nothing
    , attemptSessions = []
    , failures = []
    , startedAt = Nothing
    , finishedAt = Nothing
    , output = Nothing
    }


emptyRunState : String -> Plan -> RunState
emptyRunState runId plan =
    { plan = plan
    , runId = runId
    , status = NotStarted
    , concurrency = plan.concurrency
    , nodes = Dict.fromList (List.map (\t -> ( t.id, emptyNodeRunState t )) plan.tasks)
    , startedAt = Nothing
    , finishedAt = Nothing
    }


-- JSON decoding (lenient: missing optionals get defaults)


taskDecoder : D.Decoder TaskNode
taskDecoder =
    D.map7 TaskNode
        (D.field "id" D.string)
        (D.field "title" D.string)
        (D.field "prompt" D.string)
        (D.oneOf [ D.field "depends_on" (D.list D.string), D.succeed [] ])
        (D.maybe (D.field "preset" D.string))
        (D.maybe (D.field "tools" D.string))
        (D.oneOf [ D.field "max_attempts" D.int, D.succeed defaultMaxAttempts ])


planDecoder : D.Decoder Plan
planDecoder =
    -- map7: planType is lenient (missing → Nothing, wrong value → validate)
    D.map7 Plan
        (D.oneOf [ D.field "schema_version" D.int, D.succeed schemaVersion ])
        (D.field "name" D.string)
        (D.oneOf [ D.field "goal" D.string, D.succeed "" ])
        (D.oneOf [ D.field "concurrency" D.int, D.succeed defaultConcurrency ])
        (D.oneOf [ D.field "default_max_attempts" D.int, D.succeed defaultMaxAttempts ])
        (D.field "tasks" (D.list taskDecoder))
        (D.maybe (D.field "type" D.string))


decodePlan : D.Decoder Plan
decodePlan =
    planDecoder


-- Known top-level and task-level fields of the v1 schema. Used by the
-- unknown-field check so a typo (e.g. "depend_on", "concurreny") is
-- reported instead of silently ignored (which would change the plan's
-- behavior — a misspelled dependency becomes "no dependency").
knownPlanKeys : List String
knownPlanKeys =
    [ "type", "schema_version", "name", "goal", "concurrency", "default_max_attempts", "tasks" ]


knownTaskKeys : List String
knownTaskKeys =
    [ "id", "title", "prompt", "depends_on", "preset", "tools", "max_attempts" ]


unknownKeysIn : List String -> D.Decoder (List String)
unknownKeysIn known =
    D.keyValuePairs D.value
        |> D.map
            (List.filterMap
                (\( k, _ ) ->
                    if List.member k known then
                        Nothing

                    else
                        Just k
                )
            )


{-| Collect unknown (misspelled / unsupported) fields at the top level
and in every task. Runs on the RAW json (in addition to planDecoder,
which silently drops unknown fields).
-}
unknownKeyErrors : D.Decoder (List String)
unknownKeyErrors =
    D.map2
        (\planUnk taskErrs -> List.map (\k -> "Unknown plan field: " ++ k) planUnk ++ List.concat taskErrs)
        (unknownKeysIn knownPlanKeys)
        (D.oneOf
            [ D.field "tasks"
                (D.list
                    (D.map2
                        (\tid unk ->
                            List.map
                                (\u -> "Unknown task field \"" ++ u ++ "\" (task \"" ++ tid ++ "\")")
                                unk
                        )
                        (D.oneOf [ D.field "id" D.string, D.succeed "?" ])
                        (unknownKeysIn knownTaskKeys)
                    )
                )
            , D.succeed []
            ]
        )


{-| Parse raw plan JSON text: repair model-typical JSON quirks, then
decode, normalize and validate. Errors are a readable list (all problems
found, not just the first); unknown/misspelled fields are reported too
(a typo would otherwise be silently ignored and change the plan's
behavior).
-}
parsePlan : String -> Result (List String) Plan
parsePlan rawText =
    let
        text =
            repairJson rawText

        unknownErrs =
            D.decodeString unknownKeyErrors text
                |> Result.withDefault []
    in
    case D.decodeString planDecoder text of
        Ok plan ->
            case normalizeAndValidate plan of
                Ok p ->
                    if List.isEmpty unknownErrs then
                        Ok p

                    else
                        Err unknownErrs

                Err errs ->
                    Err (errs ++ unknownErrs)

        Err err ->
            Err (D.errorToString err :: unknownErrs)


{-| Escape RAW control characters (newline, tab, ...) that appear inside
JSON string literals — models routinely write a long string with real
line breaks instead of `\n` escapes, which makes the whole document
invalid JSON and would silently kill detection (the marker check) and
parsing. Outside strings, whitespace control chars are legal JSON and
are left untouched; already-valid documents pass through unchanged.
-}
repairJson : String -> String
repairJson text =
    String.toList text
        |> List.foldl repairJsonStep ( False, False, [] )
        |> (\( _, _, out ) -> String.fromList (List.reverse out))


repairJsonStep : Char -> ( Bool, Bool, List Char ) -> ( Bool, Bool, List Char )
repairJsonStep c ( inString, escaped, out ) =
    if escaped then
        -- a character escaped by a backslash: copy verbatim
        ( inString, False, c :: out )

    else if c == '\\' && inString then
        ( inString, True, c :: out )

    else if c == '"' then
        ( not inString, False, c :: out )

    else if inString && Char.toCode c < 0x20 then
        -- raw control char inside a string: escape it
        ( inString, False, List.reverse (escapeControl c) ++ out )

    else
        ( inString, False, c :: out )


escapeControl : Char -> List Char
escapeControl c =
    case c of
        '\n' ->
            [ '\\', 'n' ]

        '\r' ->
            [ '\\', 'r' ]

        '\t' ->
            [ '\\', 't' ]

        -- backspace (0x08) / form feed (0x0C): Elm has no \b / \f escapes
        c2 ->
            if c2 == Char.fromCode 8 then
                [ '\\', 'b' ]

            else if c2 == Char.fromCode 12 then
                [ '\\', 'f' ]

            else
                [ '\\', 'u' ] ++ String.toList (hex4 (Char.toCode c2))


{-| 4-digit lowercase hex of an int (e.g. 10 → "000a").
-}
hex4 : Int -> String
hex4 n =
    String.fromList
        (List.map
            (\shift -> hexDigit (modBy 16 (n // (16 ^ shift))))
            [ 3, 2, 1, 0 ]
        )


hexDigit : Int -> Char
hexDigit d =
    if d < 10 then
        Char.fromCode (Char.toCode '0' + d)

    else
        Char.fromCode (Char.toCode 'a' + d - 10)


{-| Normalize defaults and validate. Returns the normalized plan on
success (schema_version fixed to 1, defaults filled, bounded values).
-}
normalizeAndValidate : Plan -> Result (List String) Plan
normalizeAndValidate plan =
    let
        errors =
            validate plan
    in
    if List.isEmpty errors then
        Ok (normalize plan)

    else
        Err errors


normalize : Plan -> Plan
normalize plan =
    { plan
        | schemaVersion = schemaVersion
        , concurrency = clamp minConcurrency maxConcurrency plan.concurrency
        , defaultMaxAttempts = max 1 plan.defaultMaxAttempts
        , tasks = List.map normalizeTask plan.tasks
        -- every normalized plan carries the marker (encode always
        -- writes it, so saved/exported plans are always recognized)
        , planType = Just planTypeMarker
    }


normalizeTask : TaskNode -> TaskNode
normalizeTask t =
    { t | maxAttempts = max 1 t.maxAttempts }


validate : Plan -> List String
validate plan =
    List.concat
        [ if plan.schemaVersion == schemaVersion then
            []

          else
            [ "Unsupported schema_version: " ++ String.fromInt plan.schemaVersion ++ " (expected " ++ String.fromInt schemaVersion ++ ")" ]
        , if String.isEmpty (String.trim plan.name) then
            [ "Plan name must not be empty" ]

          else
            []
        , if List.isEmpty plan.tasks then
            [ "Plan must contain at least one task" ]

          else
            []
        , if plan.concurrency < minConcurrency || plan.concurrency > maxConcurrency then
            [ "concurrency must be between " ++ String.fromInt minConcurrency ++ " and " ++ String.fromInt maxConcurrency ]

          else
            []
        , if plan.defaultMaxAttempts < 1 then
            [ "default_max_attempts must be >= 1" ]

          else
            []
        , case plan.planType of
            Just t ->
                if t /= planTypeMarker then
                    [ "Not an AlayaFace plan: top-level \"type\" is \"" ++ t ++ "\" (expected \"" ++ planTypeMarker ++ "\")" ]

                else
                    []

            Nothing ->
                [ "Missing top-level \"type\": \"" ++ planTypeMarker ++ "\" marker" ]
        , List.concatMap (validateTask plan) plan.tasks
        , duplicateIdErrors plan.tasks
        , cycleErrors plan.tasks
        ]


validateTask : Plan -> TaskNode -> List String
validateTask plan t =
    List.concat
        [ if String.isEmpty (String.trim t.id) then
            [ "Task id must not be empty" ]

          else
            []
        , if String.isEmpty (String.trim t.title) then
            [ "Task \"" ++ t.id ++ "\" title must not be empty" ]

          else
            []
        , if String.isEmpty (String.trim t.prompt) then
            [ "Task \"" ++ t.id ++ "\" prompt must not be empty" ]

          else
            []
        , if t.maxAttempts < 1 then
            [ "Task \"" ++ t.id ++ "\" max_attempts must be >= 1" ]

          else
            []
        , if List.member t.id t.dependsOn then
            [ "Task \"" ++ t.id ++ "\" depends on itself" ]

          else
            []
        , List.filterMap (unknownDepError plan t) t.dependsOn
        ]


unknownDepError : Plan -> TaskNode -> String -> Maybe String
unknownDepError plan t dep =
    if List.any (\other -> other.id == dep) plan.tasks then
        Nothing

    else
        Just ("Task \"" ++ t.id ++ "\" depends on unknown task \"" ++ dep ++ "\"")


duplicateIdErrors : List TaskNode -> List String
duplicateIdErrors tasks =
    let
        counts =
            List.foldl
                (\t acc ->
                    Dict.update t.id
                        (\maybeN -> Just (Maybe.withDefault 0 maybeN + 1))
                        acc
                )
                Dict.empty
                tasks
    in
    Dict.toList counts
        |> List.filter (\( _, n ) -> n > 1)
        |> List.map (\( id, n ) -> "Duplicate task id \"" ++ id ++ "\" (" ++ String.fromInt n ++ " times)")


cycleErrors : List TaskNode -> List String
cycleErrors tasks =
    let
        byId =
            List.foldl (\t acc -> Dict.insert t.id t acc) Dict.empty tasks

        remaining =
            remainingAfterTopo byId
    in
    if List.isEmpty remaining then
        []

    else
        [ "Circular dependency involving: " ++ String.join ", " remaining ]


{-| Node ids that cannot be processed by Kahn's algorithm — i.e. nodes
in a cycle or depending on a cycle. Dependencies on unknown ids are
ignored here (reported separately by unknownDepError).
-}
remainingAfterTopo : Dict String TaskNode -> List String
remainingAfterTopo byId =
    let
        indegree : Dict String Int
        indegree =
            Dict.map
                (\_ t -> List.filter (\d -> Dict.member d byId) t.dependsOn |> List.length)
                byId

        initialQueue =
            Dict.foldl
                (\id n acc -> if n == 0 then id :: acc else acc)
                []
                indegree

        step : List String -> List String -> Dict String Int -> List String
        step queue visited indeg =
            case queue of
                [] ->
                    -- done: nodes never visited are cyclic (or depend on a cycle)
                    Dict.keys byId |> List.filter (\id -> not (List.member id visited))

                id :: rest ->
                    case Dict.get id byId of
                        Nothing ->
                            step rest visited indeg

                        Just t ->
                            let
                                ( newIndeg, zeros ) =
                                    -- Kahn: decrement indegree of t's SUCCESSORS
                                    -- (nodes that depend on t), not its deps.
                                    successors t.id byId
                                        |> List.foldl
                                            (\s ( ind, newZeros ) ->
                                                case Dict.get s ind of
                                                    Just n ->
                                                        let
                                                            n2 = n - 1
                                                        in
                                                        if n2 <= 0 then
                                                            ( Dict.insert s 0 ind, s :: newZeros )

                                                        else
                                                            ( Dict.insert s n2 ind, newZeros )

                                                    Nothing ->
                                                        ( ind, newZeros )
                                            )
                                            ( indeg, [] )
                            in
                            step (rest ++ List.reverse zeros) (id :: visited) newIndeg
    in
    step initialQueue [] indegree


{-| Ids of nodes that depend on the given id (its successors in the DAG).
-}
successors : String -> Dict String TaskNode -> List String
successors id byId =
    Dict.foldl
        (\_ t acc -> if List.member id t.dependsOn then t.id :: acc else acc)
        []
        byId


-- JSON encoding (normalized plan → disk)


encodePlan : Plan -> E.Value
encodePlan p =
    E.object
        (List.filterMap identity
            [ Just ( "type", E.string planTypeMarker )
            , Just ( "schema_version", E.int p.schemaVersion )
            , Just ( "name", E.string p.name )
            , Just ( "goal", E.string p.goal )
            , Just ( "concurrency", E.int p.concurrency )
            , Just ( "default_max_attempts", E.int p.defaultMaxAttempts )
            , Just ( "tasks", E.list encodeTask p.tasks )
            ]
        )


encodeTask : TaskNode -> E.Value
encodeTask t =
    E.object
        (List.filterMap identity
            [ Just ( "id", E.string t.id )
            , Just ( "title", E.string t.title )
            , Just ( "prompt", E.string t.prompt )
            , Just ( "depends_on", E.list E.string t.dependsOn )
            , Maybe.map (\p -> ( "preset", E.string p )) t.preset
            , Maybe.map (\x -> ( "tools", E.string x )) t.tools
            , Just ( "max_attempts", E.int t.maxAttempts )
            ]
        )


{-| Filesystem-safe slug from a plan name (lowercase, non-alphanumeric
→ "-", collapsed; empty result falls back to "plan").
-}
slugify : String -> String
slugify name =
    let
        raw =
            name
                |> String.toLower
                |> String.toList
                |> List.map (\c -> if Char.isAlphaNum c then c else '-')
                |> String.fromList
                |> String.split "-"
                |> List.filter (not << String.isEmpty)
                |> String.join "-"
    in
    if String.isEmpty raw then
        "plan"

    else
        raw


-- ─── Run state JSON (run.json persistence) ─────────────────────────


nodeStatusToString : NodeStatus -> String
nodeStatusToString s =
    case s of
        Pending -> "pending"
        Starting -> "starting"
        Running -> "running"
        Waiting -> "waiting"
        Succeeded -> "succeeded"
        Failed -> "failed"
        Blocked -> "blocked"
        Canceled -> "canceled"
        WaitingForPlan -> "waiting_for_plan"


nodeStatusFromString : String -> Maybe NodeStatus
nodeStatusFromString s =
    case s of
        "pending" -> Just Pending
        "starting" -> Just Starting
        "running" -> Just Running
        "waiting" -> Just Waiting
        "succeeded" -> Just Succeeded
        "failed" -> Just Failed
        "blocked" -> Just Blocked
        "canceled" -> Just Canceled
        "waiting_for_plan" -> Just WaitingForPlan
        _ -> Nothing


runStatusToString : RunStatus -> String
runStatusToString s =
    case s of
        NotStarted -> "not_started"
        InProgress -> "in_progress"
        Paused -> "paused"
        Completed -> "completed"
        FailedRun -> "failed"
        Stopped -> "stopped"


runStatusFromString : String -> Maybe RunStatus
runStatusFromString s =
    case s of
        "not_started" -> Just NotStarted
        "in_progress" -> Just InProgress
        "paused" -> Just Paused
        "completed" -> Just Completed
        "failed" -> Just FailedRun
        "stopped" -> Just Stopped
        _ -> Nothing


encodeRunState : RunState -> E.Value
encodeRunState run =
    E.object
        [ ( "run_id", E.string run.runId )
        , ( "status", E.string (runStatusToString run.status) )
        , ( "concurrency", E.int run.concurrency )
        , ( "started_at", maybeInt run.startedAt )
        , ( "finished_at", maybeInt run.finishedAt )
        , ( "nodes"
          , E.dict identity encodeNodeRunState run.nodes
          )
        ]


encodeNodeRunState : NodeRunState -> E.Value
encodeNodeRunState n =
    E.object
        [ ( "status", E.string (nodeStatusToString n.status) )
        , ( "attempts", E.int n.attempts )
        , ( "max_attempts", E.int n.maxAttempts )
        -- P39/Phase B: the node binding is a CONVERSATION id (stable
        -- across forks). Written as conversation_id; legacy session_id
        -- still decodes (see nodeRunStateDecoder).
        , ( "conversation_id", maybeString n.conversationId )
        , ( "last_session_id", maybeString n.lastSessionId )
        , ( "attempt_session_ids", E.list E.string n.attemptSessions )
        , ( "failures", E.list encodeFailure n.failures )
        , ( "started_at", maybeInt n.startedAt )
        , ( "finished_at", maybeInt n.finishedAt )
        , ( "output", maybeString n.output )
        ]


encodeFailure : FailureRecord -> E.Value
encodeFailure f =
    E.object
        [ ( "attempt", E.int f.attempt )
        , ( "reason", E.string f.reason )
        , ( "at", E.int f.at )
        ]


maybeInt : Maybe Int -> E.Value
maybeInt v =
    case v of
        Just i ->
            E.int i

        Nothing ->
            E.null


maybeString : Maybe String -> E.Value
maybeString v =
    case v of
        Just s ->
            E.string s

        Nothing ->
            E.null


{-| Decode the run-state overlay (everything except the plan itself,
which lives in plan.json). Apply with `applyRunStateOverlay` (Update).
-}
decodeRunStateOverlay : D.Decoder { status : RunStatus, concurrency : Int, startedAt : Maybe Int, finishedAt : Maybe Int, nodes : Dict String NodeRunState }
decodeRunStateOverlay =
    D.map5
        (\status concurrency startedAt finishedAt nodes ->
            { status = status
            , concurrency = concurrency
            , startedAt = startedAt
            , finishedAt = finishedAt
            , nodes = nodes
            }
        )
        (D.field "status" D.string
            |> D.andThen
                (\s ->
                    case runStatusFromString s of
                        Just st -> D.succeed st
                        Nothing -> D.fail ("Unknown run status: " ++ s)
                )
        )
        (D.oneOf [ D.field "concurrency" D.int, D.succeed defaultConcurrency ])
        (D.field "started_at" (D.nullable D.int))
        (D.field "finished_at" (D.nullable D.int))
        (D.field "nodes"
            (D.keyValuePairs nodeRunStateDecoder
                -- run.json encodes nodes keyed by node id but the per-node
                -- value omits node_id; restore it from the dict key so
                -- schedule/allDepsSucceeded work after a restart.
                |> D.map
                    (List.map
                        (\pair ->
                            case pair of
                                ( k, n ) ->
                                    ( k, { n | nodeId = k } )
                        )
                    )
                |> D.map Dict.fromList
            )
        )


nodeRunStateDecoder : D.Decoder NodeRunState
nodeRunStateDecoder =
    -- elm/json has no map9: overlay output (missing → Nothing) on top of
    -- attempt_session_ids (missing in old run files → []) on top of the
    -- last_session_id overlay (missing → Nothing) on top of the map8
    -- base record.
    D.map2
        (\output n -> { n | output = output })
        (D.oneOf [ D.field "output" (D.nullable D.string), D.succeed Nothing ])
        (D.map2
            (\attemptIds n -> { n | attemptSessions = attemptIds })
            (D.oneOf [ D.field "attempt_session_ids" (D.list D.string), D.succeed [] ])
            (D.map2
                (\lastSid n -> { n | lastSessionId = lastSid })
                (D.oneOf [ D.field "last_session_id" (D.nullable D.string), D.succeed Nothing ])
                (D.map8
                    (\nodeId status attempts maxAttempts conversationId failures startedAt finishedAt ->
                        { nodeId = nodeId
                        , status = status
                        , attempts = attempts
                        , maxAttempts = maxAttempts
                        , conversationId = conversationId
                        , lastSessionId = Nothing
                        , attemptSessions = []
                        , failures = failures
                        , startedAt = startedAt
                        , finishedAt = finishedAt
                        , output = Nothing
                        }
                    )
                    (D.oneOf [ D.field "node_id" D.string, D.succeed "" ])
                    (D.field "status" D.string
                        |> D.andThen
                            (\s ->
                                case nodeStatusFromString s of
                                    Just st -> D.succeed st
                                    Nothing -> D.fail ("Unknown node status: " ++ s)
                            )
                    )
                    (D.oneOf [ D.field "attempts" D.int, D.succeed 0 ])
                    (D.oneOf [ D.field "max_attempts" D.int, D.succeed defaultMaxAttempts ])
                    -- P39/Phase B: the binding is a CONVERSATION id —
                    -- accept the new field name AND the legacy
                    -- "session_id" (pre-lineage run.json files).
                    (D.oneOf
                        [ D.field "conversation_id" (D.nullable D.string)
                        , D.field "session_id" (D.nullable D.string)
                        ]
                    )
                    (D.field "failures" (D.list failureDecoder))
                    (D.field "started_at" (D.nullable D.int))
                    (D.field "finished_at" (D.nullable D.int))
                )
            )
        )


-- Public alias for tests (lenient missing-field behavior).
nodeRunStateDecoderPublic : D.Decoder NodeRunState
nodeRunStateDecoderPublic =
    nodeRunStateDecoder


failureDecoder : D.Decoder FailureRecord
failureDecoder =
    D.map3 FailureRecord
        (D.field "attempt" D.int)
        (D.field "reason" D.string)
        (D.field "at" D.int)


{-| Apply a decoded overlay onto an existing RunState (plan comes from
plan.json). Node ids missing from the overlay keep their current state.
-}
applyRunStateOverlay :
    { status : RunStatus
    , concurrency : Int
    , startedAt : Maybe Int
    , finishedAt : Maybe Int
    , nodes : Dict String NodeRunState
    }
    -> RunState
    -> RunState
applyRunStateOverlay overlay run =
    let
        merged =
            Dict.union overlay.nodes run.nodes

        -- nodes in the plan but absent from the overlay stay Pending
        nodes =
            Dict.foldl
                (\id n acc ->
                    case Dict.get id acc of
                        Just _ ->
                            acc

                        Nothing ->
                            Dict.insert id n acc
                )
                merged
                run.nodes
    in
    { run
        | status = overlay.status
        , concurrency = overlay.concurrency
        , startedAt = overlay.startedAt
        , finishedAt = overlay.finishedAt
        , nodes = nodes
    }
