module HandlersTest exposing (tests, userEchoMediaTests)

import Expect
import Dict
import Json.Decode as D
import Json.Encode as E
import Test exposing (Test, describe, test)
import Session.Handlers as H
import Session.Protocol exposing (DeltaEvent, FrameEvent)
import Session.Types exposing (SessionState, emptySession)


contains : String -> String -> Expect.Expectation
contains needle hay =
    Expect.equal True (String.contains needle hay)


notContains : String -> String -> Expect.Expectation
notContains needle hay =
    Expect.equal False (String.contains needle hay)


applyFrame : FrameEvent -> SessionState -> SessionState
applyFrame ev s =
    H.handleFrameEvent s ev


-- A streaming fragment as alayacore sends it on the delta port.
applyFrameE : DeltaEvent -> SessionState -> SessionState
applyFrameE ev s =
    H.handleDeltaEvent s ev


frame : String -> D.Value -> FrameEvent
frame tag json =
    { sessionId = "s1"
    , tag = tag
    , rawValue = ""
    , historyId = Nothing
    , content = Nothing
    , json = Just json
    , contentType = Nothing
    }


-- A content frame as alayacore v14 emits it: one plane tag (UX user echo,
-- AX assistant) plus the content item's kind. "AXR" marks assistant
-- reasoning (the kind is not in the tag).
textFrame : String -> Maybe String -> String -> FrameEvent
textFrame tag hid text =
    let
        ( realTag, kind ) =
            case tag of
                "UX" -> ( "UX", "text" )
                "AX" -> ( "AX", "text" )
                "AXR" -> ( "AX", "reasoning" )
                _ -> ( tag, "text" )
    in
    { sessionId = "s1"
    , tag = realTag
    , rawValue = ""
    , historyId = hid
    , content = Just text
    , json = Nothing
    , contentType = Just kind
    }


toolCall : String -> String -> D.Value
toolCall id name =
    E.object
        [ ( "call-id", E.string id )
        , ( "name", E.string name )
        , ( "input", E.object [] )
        ]


-- Start AF frame as alayacore emits it live: id + name only (input is
-- delivered later in a separate complete frame).
toolCallStart : String -> String -> D.Value
toolCallStart id name =
    E.object
        [ ( "call-id", E.string id )
        , ( "name", E.string name )
        ]


-- Complete AF frame: id + input only (name is omitted by the wire
-- protocol; some adapters send it as an explicit empty string).
toolCallInput : String -> D.Value -> D.Value
toolCallInput id input =
    E.object
        [ ( "call-id", E.string id )
        , ( "input", input )
        ]


toolCallInputWithEmptyName : String -> D.Value -> D.Value
toolCallInputWithEmptyName id input =
    E.object
        [ ( "call-id", E.string id )
        , ( "name", E.string "" )
        , ( "input", input )
        ]


toolResult : String -> D.Value -> D.Value
toolResult id output =
    E.object
        [ ( "call-id", E.string id )
        , ( "output", output )
        ]


-- A content frame carrying the protocol's "time", as alayacore stamps every
-- authoritative frame. The plain textFrame carries no json, which is the shape
-- of a frame with NO time — the case the renderer draws no stamp for.
timedFrame : String -> Maybe String -> String -> String -> FrameEvent
timedFrame tag hid text time =
    let
        base =
            textFrame tag hid text
    in
    { base | json = Just (E.object [ ( "time", E.string time ) ]) }


-- A frame event with an explicit history id and json, for the tool plane.
framed : String -> Maybe String -> D.Value -> FrameEvent
framed tag hid json =
    let
        base =
            frame tag json
    in
    { base | historyId = hid }


toolPreview : String -> String -> D.Value
toolPreview id text =
    E.object
        [ ( "call-id", E.string id )
        , ( "text", E.string text )
        ]


msgContent : SessionState -> String
msgContent s =
    case List.reverse s.messages |> List.head of
        Just m ->
            m.content

        Nothing ->
            ""


msgHistoryId : SessionState -> Maybe String
msgHistoryId s =
    case List.reverse s.messages |> List.head of
        Just m ->
            m.historyId

        Nothing ->
            Nothing


-- A session with one tool call started (AF).
withToolCall : SessionState
withToolCall =
    emptySession "s1"
        |> applyFrame (frame "AF" (toolCall "t1" "execute_command"))


{-| A CO frame as this client receives it. The wire carries only `command_id`
and `result`; the backend reader injects `name` — resolved from the CI it sent —
so a result can be rendered without tracking command ids on the frontend.

The name in it is the name THIS client sent, which is why the render table in
`Session.Handlers` is keyed on the core's current command vocabulary: when
AlayaCore renames a command (v20: `mcp_confirm` is `mcp_authorize`) the old name
stops appearing here, and the transcript line is silently lost. `make
check-protocol` guards what we SEND; these tests guard what we render.
-}
commandResult : String -> D.Value -> FrameEvent
commandResult name result =
    frame "CO"
        (E.object
            [ ( "command_id", E.string "cmd-1" )
            , ( "name", E.string name )
            , ( "result", result )
            , ( "is-error", E.bool False )
            ]
        )


tests : Test
tests =
    describe "Session.Handlers tool frames"
        [ describe "AF (tool call)"
            [ test "creates a message with empty body (header only)" <|
                \_ ->
                    Expect.equal "" (msgContent withToolCall)
            , test "start frame creates the call with no input yet" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (frame "AF" (toolCallStart "t1" "edit_file"))
                    in
                    case Dict.get "t1" s.toolCalls of
                        Just tc ->
                            Expect.equal (tc.name, tc.input) ( "edit_file", Nothing )

                        Nothing ->
                            Expect.fail "tool call missing after AF start"
            , test "complete frame fills the input into the existing call" <|
                \_ ->
                    let
                        input =
                            E.object
                                [ ( "path", E.string "src/Main.elm" )
                                , ( "old-string", E.string "old" )
                                , ( "new-string", E.string "new" )
                                ]

                        s =
                            emptySession "s1"
                                |> applyFrame (frame "AF" (toolCallStart "t1" "edit_file"))
                                |> applyFrame (frame "AF" (toolCallInput "t1" input))
                    in
                    case Dict.get "t1" s.toolCalls of
                        Just c ->
                            case c.input of
                                Just d ->
                                    case Dict.get "raw" d of
                                        Just raw ->
                                            Expect.equal (D.decodeValue (D.field "path" D.string) raw) (Ok "src/Main.elm")

                                        Nothing ->
                                            Expect.fail "raw input missing"

                                Nothing ->
                                    Expect.fail "input missing after AF complete"

                        Nothing ->
                            Expect.fail "tool call missing after AF complete"
            , test "complete frame does not create a duplicate message" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (frame "AF" (toolCallStart "t1" "edit_file"))
                                |> applyFrame (frame "AF" (toolCallInput "t1" (E.object [])))
                    in
                    Expect.equal 1 (List.length (List.filter (\m -> m.toolId == Just "t1") s.messages))
            , test "complete frame with explicit empty name also fills the input" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (frame "AF" (toolCallStart "t1" "edit_file"))
                                |> applyFrame (frame "AF" (toolCallInputWithEmptyName "t1" (E.object [])))
                    in
                    case Dict.get "t1" s.toolCalls of
                        Just tc ->
                            Expect.equal True (tc.input /= Nothing)

                        Nothing ->
                            Expect.fail "tool call missing"
            , test "complete frame before the start frame is ignored" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (frame "AF" (toolCallInput "t1" (E.object [])))
                    in
                    Expect.equal Dict.empty s.toolCalls
            , test "full replayed frame (name + input) creates the call with input" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (frame "AF" (toolCall "t1" "write_file"))
                    in
                    case Dict.get "t1" s.toolCalls of
                        Just tc ->
                            Expect.equal True (tc.input /= Nothing)

                        Nothing ->
                            Expect.fail "tool call missing after replayed AF"
            , test "complete frame clears streamed input text from the message body" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (frame "AF" (toolCallStart "t1" "edit_file"))
                                |> applyFrame (frame "Af" (E.object [ ( "call-id", E.string "t1" ), ( "delta", E.string "{\"path\":" ) ]))
                                |> applyFrame (frame "AF" (toolCallInput "t1" (E.object [])))
                    in
                    Expect.equal "" (msgContent s)
            ]
        , describe "UF (authoritative result)"
            [ test "renders text output blocks joined by newline (no prefix)" <|
                \_ ->
                    let
                        s =
                            withToolCall
                                |> applyFrame
                                    (frame "UF"
                                        (toolResult "t1"
                                            (E.list identity
                                                [ E.object [ ( "type", E.string "text" ), ( "text", E.string "hello" ) ]
                                                , E.object [ ( "type", E.string "text" ), ( "text", E.string "world" ) ]
                                                ]
                                            )
                                        )
                                    )
                    in
                    Expect.equal "hello\nworld" (msgContent s)
            , test "falls back to placeholder when output has no text" <|
                \_ ->
                    let
                        s =
                            withToolCall
                                |> applyFrame (frame "UF" (toolResult "t1" (E.list identity [])))
                    in
                    contains "<output received>" (msgContent s)
            , test "renders error code and message (no prefix)" <|
                \_ ->
                    let
                        s =
                            withToolCall
                                |> applyFrame
                                    (frame "UF"
                                        (E.object
                                            [ ( "call-id", E.string "t1" )
                                            , ( "is-error", E.bool True )
                                            , ( "output"
                                              , E.object
                                                    [ ( "code", E.string "E2" )
                                                    , ( "message", E.string "boom" )
                                                    ]
                                              )
                                            ]
                                        )
                                    )
                    in
                    Expect.equal "E2: boom" (msgContent s)
            , test "truncates long output" <|
                \_ ->
                    let
                        longText =
                            String.repeat 9000 "x"

                        s =
                            withToolCall
                                |> applyFrame
                                    (frame "UF"
                                        (toolResult "t1"
                                            (E.list identity
                                                [ E.object [ ( "type", E.string "text" ), ( "text", E.string longText ) ]
                                                ]
                                            )
                                        )
                                    )
                    in
                    contains "truncated" (msgContent s)
            , test "ends input streaming so the header status flips to done" <|
                \_ ->
                    let
                        delta v =
                            frame "Af"
                                (E.object
                                    [ ( "call-id", E.string "t1" )
                                    , ( "delta", E.string v )
                                    ]
                                )

                        s =
                            withToolCall
                                |> applyFrame (delta "{\"cmd\":\"ls\"}")
                                |> applyFrame (frame "UF" (toolResult "t1" (E.list identity [])))

                        tc =
                            Dict.get "t1" s.toolCalls
                    in
                    case tc of
                        Just t ->
                            Expect.equal
                                ( Nothing, Nothing )
                                ( t.output, t.accumulatedDelta )

                        Nothing ->
                            Expect.fail "tool call missing after UF"
            ]
        , describe "Uf (ephemeral preview)"
            [ test "is a snapshot: each frame replaces the previous" <|
                \_ ->
                    let
                        s =
                            withToolCall
                                |> applyFrame (frame "Uf" (toolPreview "t1" "one"))
                                |> applyFrame (frame "Uf" (toolPreview "t1" "two"))
                    in
                    msgContent s
                        |> Expect.all
                            [ contains "two"
                            , notContains "one"
                            ]
            , test "ignored for unknown tool ids" <|
                \_ ->
                    withToolCall
                        |> applyFrame (frame "Uf" (toolPreview "ghost" "nope"))
                        |> msgContent
                        |> notContains "nope"
            , test "authoritative UF overwrites the preview" <|
                \_ ->
                    let
                        s =
                            withToolCall
                                |> applyFrame (frame "Uf" (toolPreview "t1" "live preview"))
                                |> applyFrame
                                    (frame "UF"
                                        (toolResult "t1"
                                            (E.list identity
                                                [ E.object [ ( "type", E.string "text" ), ( "text", E.string "final" ) ]
                                                ]
                                            )
                                        )
                                    )
                    in
                    msgContent s
                        |> Expect.all
                            [ contains "final"
                            , notContains "live preview"
                            ]
            ]
        , describe "Af (argument delta)"
            [ test "accumulates partial JSON chunks" <|
                \_ ->
                    let
                        delta v =
                            frame "Af"
                                (E.object
                                    [ ( "call-id", E.string "t1" )
                                    , ( "delta", E.string v )
                                    ]
                                )

                        s =
                            withToolCall
                                |> applyFrame (delta "{\"cmd\":\"ls\"")
                                |> applyFrame (delta ",\"flag\":true}")
                    in
                    contains "{\"cmd\":\"ls\",\"flag\":true}" (msgContent s)
            ]
        , describe "resume replay rendering"
            [ test "replayed history renders completely (user, assistant, tool call/result)" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (textFrame "UX" (Just "1") "Collect data from sales.db")
                                |> applyFrame (textFrame "AX" (Just "2") "I will read the file now.")
                                |> applyFrame (frame "AF" (toolCall "t1" "read_file"))
                                |> applyFrame
                                    (frame "UF"
                                        (toolResult "t1"
                                            (E.list identity
                                                [ E.object
                                                    [ ( "type", E.string "text" )
                                                    , ( "text", E.string "found 42 rows" )
                                                    ]
                                                ]
                                            )
                                        )
                                    )
                                |> applyFrame (textFrame "AX" (Just "5") "Done. 42 rows collected.")
                    in
                    Expect.all
                        [ \st -> Expect.equal 4 (List.length st.messages)
                        , \st -> Expect.equal True (List.any (\m -> m.content == "Collect data from sales.db") st.messages)
                        , \st -> Expect.equal True (List.any (\m -> m.content == "I will read the file now.") st.messages)
                        , \st -> Expect.equal True (List.any (\m -> m.toolName == Just "read_file") st.messages)
                        , \st -> Expect.equal True (List.any (\m -> m.content == "found 42 rows") st.messages)
                        , \st -> Expect.equal True (List.any (\m -> m.content == "Done. 42 rows collected.") st.messages)
                        ]
                        s
            ]
        , describe "plan-result continuation insertion (R3 feedback echo)"
            [ test "appends the [Plan Result] user echo and reply without touching earlier messages" <|
                \_ ->
                    let
                        planJson =
                            "```json\n{\"type\":\"alayaface-plan\",\"schema_version\":1,\"name\":\"P\",\"tasks\":[]}\n```"

                        s =
                            emptySession "s1"
                                |> applyFrame (textFrame "UX" (Just "1") "make a plan")
                                |> applyFrame (textFrame "AX" (Just "2") planJson)
                                -- plan runs, completes: feedback prompt is
                                -- echoed as a NEW user message (hid 3) and
                                -- the model's continuation as AT (hid 4).
                                |> applyFrame (textFrame "UX" (Just "3") "[Plan Result] The plan has completed. Results:\n\n## t1\nok\n\n[Plan: p1]")
                                |> applyFrame (textFrame "AX" (Just "4") "The plan finished; here is the outcome.")
                    in
                    Expect.all
                        [ \st -> Expect.equal 4 (List.length st.messages)
                        , \st ->
                            Expect.equal
                                [ "make a plan", planJson, "[Plan Result] The plan has completed. Results:\n\n## t1\nok\n\n[Plan: p1]", "The plan finished; here is the outcome." ]
                                (List.map .content st.messages)
                        , \st -> Expect.equal False (List.any (\m -> m.isError) st.messages)
                        ]
                        s
            , test "earlier user/assistant messages survive when the plan reply streams deltas" <|
                \_ ->
                    let
                        planJson =
                            "```json\n{\"type\":\"alayaface-plan\",\"schema_version\":1,\"name\":\"P\",\"tasks\":[]}\n```"

                        -- Real alayacore in delta mode: the block OPENS with an
                        -- empty AX (v26), Ax carries the chunks (accumulated per
                        -- history id), and a final empty AX terminates it.
                        delta v =
                            { sessionId = "s1"
                            , historyId = "4"
                            , content = v
                            , tag = "Ax"
                            , contentType = "text"
                            }

                        s0 =
                            emptySession "s1"
                                |> applyFrame (textFrame "UX" (Just "1") "make a plan")
                                |> applyFrame (textFrame "AX" (Just "2") planJson)
                                |> applyFrame (textFrame "UX" (Just "3") "[Plan Result] done")
                                |> applyFrame (textFrame "AX" (Just "4") "")

                        s =
                            H.handleDeltaEvent (H.handleDeltaEvent s0 (delta "The plan ")) (delta "finished.")
                    in
                    Expect.all
                        [ \st -> Expect.equal 4 (List.length st.messages)
                        , \st -> Expect.equal "The plan finished." (msgContent st)
                        , \st -> Expect.equal True (List.any (\m -> m.content == planJson) st.messages)
                        , \st -> Expect.equal True (List.any (\m -> m.content == "make a plan") st.messages)
                        ]
                        s
            , test "a v26 block is AX(start) → Ax… → AX(close), and only one window results" <|
                \_ ->
                    -- The sequence alayacore v26 actually sends, pinned here
                    -- because handleDeltaEvent no longer creates windows: the
                    -- start frame is the ONLY thing that opens one, so a stream
                    -- that skips it loses its text without an error. An empty AX
                    -- means start-or-terminator and the frame cannot say which,
                    -- so both halves of that disambiguation are asserted: the
                    -- first empty AX opens, the second is a no-op.
                    let
                        delta v =
                            { sessionId = "s1"
                            , historyId = "7"
                            , content = v
                            , tag = "Ax"
                            , contentType = "text"
                            }

                        streamed =
                            emptySession "s1"
                                |> applyFrame (textFrame "AX" (Just "7") "")
                                |> applyFrameE (delta "Hel")
                                |> applyFrameE (delta "lo")
                                |> applyFrame (textFrame "AX" (Just "7") "")

                        -- Reasoning is a block too, and opens the same way.
                        reasoning =
                            emptySession "s1"
                                |> applyFrame (textFrame "AXR" (Just "8") "")
                                |> applyFrameE
                                    { sessionId = "s1"
                                    , historyId = "8"
                                    , content = "think"
                                    , tag = "Ax"
                                    , contentType = "reasoning"
                                    }
                                |> applyFrame (textFrame "AXR" (Just "8") "")
                    in
                    Expect.all
                        [ \(first, second) -> Expect.equal 1 (List.length first.messages)
                        , \(first, second) -> Expect.equal "Hello" (msgContent first)
                        , \(first, second) -> Expect.equal (Just "7") (msgHistoryId first)
                        , \(first, second) -> Expect.equal 1 (List.length second.messages)
                        , \(first, second) -> Expect.equal "think" (msgContent second)
                        ]
                        ( streamed, reasoning )
            , test "--no-delta and replay deliver a whole block in one content-bearing AX" <|
                \_ ->
                    -- Neither shape has a start frame carrying text: --no-delta
                    -- is start(empty) then close(full), replay is one AX(full)
                    -- with no start and no deltas at all (the core's
                    -- replayContentsToAdapter writes TagAssistantX only). Both
                    -- must land the text in exactly one window.
                    let
                        noDelta =
                            emptySession "s1"
                                |> applyFrame (textFrame "AX" (Just "9") "")
                                |> applyFrame (textFrame "AX" (Just "9") "the whole answer")

                        replay =
                            emptySession "s1"
                                |> applyFrame (textFrame "AX" (Just "9") "the whole answer")
                    in
                    Expect.all
                        [ \(first, second) -> Expect.equal 1 (List.length first.messages)
                        , \(first, second) -> Expect.equal "the whole answer" (msgContent first)
                        , \(first, second) -> Expect.equal 1 (List.length second.messages)
                        , \(first, second) -> Expect.equal "the whole answer" (msgContent second)
                        ]
                        ( noDelta, replay )
            , test "a window takes its time from the frame that opens it" <|
                \_ ->
                    -- The stamp is the protocol's, taken once: the opening AX
                    -- fixes it and the terminator does not move it. This is what
                    -- v26 exists for — before it the window was born on the first
                    -- fragment and the closing AX restamped it, so a row's time
                    -- jumped by the model's time-to-first-token.
                    let
                        delta v =
                            { sessionId = "s1"
                            , historyId = "4"
                            , content = v
                            , tag = "Ax"
                            , contentType = "text"
                            }

                        s =
                            emptySession "s1"
                                |> applyFrame (timedFrame "AX" (Just "4") "" "2026-09-14T16:32:07+08:00")
                                |> applyFrameE (delta "Hello")
                                |> applyFrame (timedFrame "AX" (Just "4") "" "2026-09-14T16:33:00+08:00")
                    in
                    Expect.all
                        [ \st -> Expect.equal 1 (List.length st.messages)
                        , \st -> Expect.equal "Hello" (msgContent st)
                        , \st ->
                            Expect.equal "2026-09-14T16:32:07+08:00"
                                (st.messages |> List.head |> Maybe.map .time |> Maybe.withDefault "<none>")
                        ]
                        s
            , test "a user echo is stamped from its own UX frame" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (timedFrame "UX" (Just "1") "make a plan" "2026-09-14T09:00:00+08:00")
                    in
                    Expect.equal "2026-09-14T09:00:00+08:00"
                        (s.messages |> List.head |> Maybe.map .time |> Maybe.withDefault "<none>")
            , test "a frame with no time leaves the row unstamped rather than inventing one" <|
                \_ ->
                    -- The client never reads a clock of its own, which is the
                    -- core's rule (applyWireTime returns without touching the
                    -- window). textFrame carries no json: that IS a frame with no
                    -- time, and "" is what reaches the renderer.
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame (textFrame "AX" (Just "6") "no stamp here")
                    in
                    Expect.equal ""
                        (s.messages |> List.head |> Maybe.map .time |> Maybe.withDefault "<none>")
            , test "a tool row keeps the time of the call that opened it, not the result's" <|
                \_ ->
                    -- The one case where set-once is not merely defensive: a UF
                    -- carries its own LATER time (the moment the tool ended), and
                    -- that belongs to the result part in the record, not to the
                    -- call's row on screen. Moving the row would make a five-minute
                    -- command appear to have started five minutes late.
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (framed "AF" (Just "7")
                                        (E.object
                                            [ ( "call-id", E.string "t1" )
                                            , ( "name", E.string "shell" )
                                            , ( "time", E.string "2026-09-14T16:32:07+08:00" )
                                            ]
                                        )
                                    )
                                |> applyFrame
                                    (framed "UF" (Just "7")
                                        (E.object
                                            [ ( "call-id", E.string "t1" )
                                            , ( "is-error", E.bool False )
                                            , ( "output", E.list identity [] )
                                            , ( "time", E.string "2026-09-14T16:37:07+08:00" )
                                            ]
                                        )
                                    )
                    in
                    Expect.all
                        [ \st -> Expect.equal 1 (List.length st.messages)
                        , \st ->
                            Expect.equal "2026-09-14T16:32:07+08:00"
                                (st.messages |> List.head |> Maybe.map .time |> Maybe.withDefault "<none>")
                        ]
                        s
            , test "same role+historyId replaces content in place (idempotent replay), never appends" <|
                \_ ->
                    let
                        -- This is the ONLY code path that can overwrite an
                        -- earlier message: handleCompleteFrame /
                        -- handleDeltaEvent key on (role, historyId). Under
                        -- normal operation alayacore never reuses a history
                        -- id in the same process, so this only fires on
                        -- replay (same content, harmless) or after a
                        -- restart whose restored counter is stale (new
                        -- reply reusing an old id → earlier message
                        -- overwritten).
                        s =
                            emptySession "s1"
                                |> applyFrame (textFrame "UX" (Just "1") "hello")
                                |> applyFrame (textFrame "AX" (Just "2") "first answer")
                                |> applyFrame (textFrame "AX" (Just "2") "second answer")
                    in
                    Expect.all
                        [ \st -> Expect.equal 2 (List.length st.messages)
                        , \st ->
                            Expect.equal
                                [ "hello", "second answer" ]
                                (List.map .content st.messages)
                        ]
                        s
            , test "merges the feedback echo into a still-last user message (known edge: prompt sent while plan ran)" <|
                \_ ->
                    let
                        planJson =
                            "```json\n{\"type\":\"alayaface-plan\",\"schema_version\":1,\"name\":\"P\",\"tasks\":[]}\n```"

                        -- The user typed a follow-up while the plan was
                        -- running and the model had not replied yet, so the
                        -- last message is User when the feedback echo lands:
                        -- the echo is merged into that message (multi-part
                        -- echo behavior), NOT appended as its own message.
                        s =
                            emptySession "s1"
                                |> applyFrame (textFrame "UX" (Just "1") "make a plan")
                                |> applyFrame (textFrame "AX" (Just "2") planJson)
                                |> applyFrame (textFrame "UX" (Just "3") "meanwhile, check X")
                                |> applyFrame (textFrame "UX" (Just "4") "[Plan Result] done")
                    in
                    Expect.all
                        [ \st -> Expect.equal 3 (List.length st.messages)
                        , \st ->
                            Expect.equal
                                [ "make a plan", planJson, "meanwhile, check X\n\n[Plan Result] done" ]
                                (List.map .content st.messages)
                        , \st -> Expect.equal (Just "4") (msgHistoryId st)
                        ]
                        s
            ]
        , describe "system task/model frames (token usage + speed)"
            [ test "task frame context updates the session token count" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (frame "SM"
                                        (E.object
                                            [ ( "type", E.string "task" )
                                            , ( "data"
                                              , E.object
                                                    [ ( "in-progress", E.bool False )
                                                    , ( "context", E.int 4096 )
                                                    ]
                                              )
                                            ]
                                        )
                                    )
                    in
                    Expect.equal 4096 s.contextTokens
            , test "task frame falls back to the legacy context field" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (frame "SM"
                                        (E.object
                                            [ ( "type", E.string "task" )
                                            , ( "data"
                                              , E.object
                                                    [ ( "in-progress", E.bool False )
                                                    , ( "context-tokens", E.int 2048 )
                                                    ]
                                              )
                                            ]
                                        )
                                    )
                    in
                    Expect.equal 2048 s.contextTokens
            , test "task frame step-tps/ttft-ms update the speed readout" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (frame "SM"
                                        (E.object
                                            [ ( "type", E.string "task" )
                                            , ( "data"
                                              , E.object
                                                    [ ( "in-progress", E.bool True )
                                                    , ( "current-step", E.int 2 )
                                                    , ( "max-steps", E.int 10 )
                                                    , ( "context", E.int 8600 )
                                                    , ( "step-tps", E.float 12.5 )
                                                    , ( "ttft-ms", E.int 1200 )
                                                    ]
                                              )
                                            ]
                                        )
                                    )
                    in
                    Expect.all
                        [ \st -> Expect.within (Expect.Absolute 0.0001) 12.5 st.taskStepTps
                        , \st -> Expect.equal 1200 st.taskTtftMs
                        , \st -> Expect.equal 8600 st.contextTokens
                        , \st -> Expect.equal True st.taskRunning
                        , \st -> Expect.equal 2 st.taskCurrentStep
                        , \st -> Expect.equal 10 st.taskMaxSteps
                        ]
                        s
            , test "task frame without speed fields leaves the readout empty" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (frame "SM"
                                        (E.object
                                            [ ( "type", E.string "task" )
                                            , ( "data"
                                              , E.object
                                                    [ ( "in-progress", E.bool False )
                                                    , ( "context", E.int 100 )
                                                    ]
                                              )
                                            ]
                                        )
                                    )
                    in
                    Expect.all
                        [ \st -> Expect.equal 0 st.taskStepTps
                        , \st -> Expect.equal 0 st.taskTtftMs
                        , \st -> Expect.equal False st.taskRunning
                        ]
                        s
            , test "model frame context-limit updates the session limit" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (frame "SM"
                                        (E.object
                                            [ ( "type", E.string "model" )
                                            , ( "data"
                                              , E.object
                                                    [ ( "active-id", E.int 1 )
                                                    , ( "active-name", E.string "fake-model-1" )
                                                    , ( "context-limit", E.int 8192 )
                                                    ]
                                              )
                                            ]
                                        )
                                    )
                    in
                    Expect.equal 8192 s.contextLimit
            ]
        , describe "session lifecycle frames (protocol v12)"
            [ test "ready is the only state that changes anything" <|
                \_ ->
                    let
                        apply name =
                            emptySession "s1"
                                |> applyFrame
                                    (frame "SM"
                                        (E.object
                                            [ ( "type", E.string "session" )
                                            , ( "data", E.object [ ( "state", E.string name ) ] )
                                            ]
                                        )
                                    )

                        -- `closed` is v12's terminal frame. The client's END comes
                        -- from the backend's core-status (which is also what fails a
                        -- plan node), so this arm must stay a no-op for it: a second
                        -- producer of `connected` here would announce one death
                        -- twice.
                        unchanged name =
                            Expect.equal (emptySession "s1") (apply name)
                    in
                    Expect.all
                        [ \_ -> Expect.equal True (apply "ready").ready
                        , \_ -> unchanged "closed"
                        , \_ -> unchanged "starting"
                        , \_ -> unchanged "initializing"
                        , \_ -> unchanged ""
                        ]
                    <|
                        \_ -> ()
            , test "a state that is not a string is ignored, not a crash" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (frame "SM"
                                        (E.object
                                            [ ( "type", E.string "session" )
                                            , ( "data", E.object [ ( "state", E.null ) ] )
                                            ]
                                        )
                                    )
                    in
                    Expect.equal (emptySession "s1") s
            ]
        , describe "command result frames (CO)"
            [ test "mcp-authorize renders the code-received line (v22 name)" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (commandResult "mcp-authorize"
                                        (E.object [ ( "server", E.string "github" ) ])
                                    )
                    in
                    contains "MCP auth code received for \"github\"" (msgContent s)
            , test "mcp-decline renders the declined line" <|
                \_ ->
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (commandResult "mcp-decline"
                                        (E.object [ ( "server", E.string "github" ) ])
                                    )
                    in
                    contains "MCP authorization for \"github\" declined" (msgContent s)
            , test "the name AlayaCore retired in v20 renders nothing" <|
                \_ ->
                    -- `mcp_confirm` was renamed, not aliased. A render arm kept
                    -- for it would be a name no v20 core ever answers with —
                    -- dead code that also hides the fact that the live name
                    -- has no arm at all.
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (commandResult "mcp_confirm"
                                        (E.object [ ( "server", E.string "github" ) ])
                                    )
                    in
                    Expect.equal 0 (List.length s.messages)
            , test "…and neither does the one v22 retired" <|
                \_ ->
                    -- The two retired spellings are pinned because the arms above
                    -- were green while PRODUCTION had already moved: this suite fed
                    -- the renderer the old name too, so a rename on one side alone
                    -- kept the suite passing and silently dropped the status line
                    -- from every authorize and decline. Feeding the retired name
                    -- here says which spelling is live.
                    let
                        s =
                            emptySession "s1"
                                |> applyFrame
                                    (commandResult "mcp_authorize"
                                        (E.object [ ( "server", E.string "github" ) ])
                                    )
                    in
                    Expect.equal 0 (List.length s.messages)
            , test "a save and a fork render their path line" <|
                \_ ->
                    -- The other two arms, and the reason fakecore answers the fork
                    -- with {path, history-id} rather than {"message": "forked"}: a
                    -- fake that answers a different shape leaves this line reading
                    -- "Session forked to  (up to content ID 0)" and nothing notices.
                    let
                        saved =
                            emptySession "s1"
                                |> applyFrame
                                    (commandResult "save" (E.object [ ( "path", E.string "/tmp/s.alaya" ) ]))

                        forked =
                            emptySession "s1"
                                |> applyFrame
                                    (commandResult "fork"
                                        (E.object [ ( "path", E.string "/tmp/f.alaya" ), ( "history-id", E.int 7 ) ])
                                    )
                    in
                    Expect.all
                        [ \_ -> contains "Session saved to /tmp/s.alaya" (msgContent saved)
                        , \_ -> contains "Session forked to /tmp/f.alaya (up to content ID 7)" (msgContent forked)
                        ]
                        ()
            ]
        ]


{-| A user message is echoed as SEVERAL UX frames. v14 gives each item its own
history id, but this suite deliberately reuses ONE id across a text item and
its attachments: an adapter that does so must still render every item, and
keying the echo dedup on the history id alone threw away every frame after the
first — a voice message lost its audio chip, an image+text message lost the
image preview (the attachment still reached the model, so the bug was only
visible in the transcript). `voice-e2e.mjs`'s "UA echo rendered an audio
chip" assertion is the same observation from the browser side.
-}
userEchoMediaTests : Test
userEchoMediaTests =
    let
        echoFrame kind text =
            { sessionId = "s1"
            , tag = "UX"
            , rawValue = ""
            , historyId = Just "hist-1"
            , content = Just text
            , json = Nothing
            , contentType = Just kind
            }
    in
    describe "user echo frames sharing one history id"
        [ test "text + audio echo keeps both the text and the media chip" <|
            \_ ->
                let
                    s =
                        emptySession "s1"
                            |> applyFrame (echoFrame "text" "hello")
                            |> applyFrame (echoFrame "audio" "data:audio/wav;base64,AAAA")
                in
                case List.head (List.reverse s.messages) of
                    Just msg ->
                        Expect.all
                            [ \_ -> Expect.equal "hello" msg.content
                            , \_ ->
                                case msg.media of
                                    Just [ m ] ->
                                        Expect.equal "data:audio/wav;base64,AAAA" m.uri

                                    other ->
                                        Expect.fail ("audio echo dropped its media (media = " ++ Debug.toString other ++ ")")
                            ]
                            msg

                    Nothing ->
                        Expect.fail "no user message rendered"
        , test "a repeated echo of the same frame is still deduplicated" <|
            \_ ->
                let
                    s =
                        emptySession "s1"
                            |> applyFrame (echoFrame "text" "hello")
                            |> applyFrame (echoFrame "text" "hello")
                in
                Expect.equal 1 (List.length s.messages)
        , test "two attachments on one message both render" <|
            \_ ->
                let
                    s =
                        emptySession "s1"
                            |> applyFrame (echoFrame "text" "two files")
                            |> applyFrame (echoFrame "image" "data:image/png;base64,AA")
                            |> applyFrame (echoFrame "document" "data:application/pdf;base64,BB")
                in
                case List.head (List.reverse s.messages) of
                    Just msg ->
                        Expect.equal 2 (msg.media |> Maybe.withDefault [] |> List.length)

                    Nothing ->
                        Expect.fail "no user message rendered"
        ]
