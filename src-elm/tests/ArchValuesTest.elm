module ArchValuesTest exposing (tests)

import Arch.Values as V
import Dict
import Expect
import Json.Decode as D
import Json.Encode as E
import Session.Types as T
import Test exposing (Test, describe, test)


msg : Int -> T.Message
msg n =
    { id = "m-" ++ String.fromInt n
    , role = if modBy 2 n == 0 then T.User else T.Assistant
    , content = "content " ++ String.fromInt n
    , toolId = Nothing
    , toolName = Nothing
    , isError = False
    , historyId = Just ("h-" ++ String.fromInt n)
    , media = Nothing
    , time = ""
    }


withMedia : T.Message -> T.Message
withMedia m =
    { m
        | media =
            Just
                [ { mediaType = T.Image
                  , uri = "file:///tmp/x.png"
                  , name = Just "x.png"
                  }
                ]
    }


tests : Test
tests =
    describe "Arch.Values (C persistent structure)"
        [ describe "chunkMessages"
            [ test "empty list → no blocks" <|
                \_ ->
                    V.chunkMessages []
                        |> Expect.equal []
            , test "exactly blockSize → one block" <|
                \_ ->
                    List.range 1 V.blockSize |> List.map msg
                        |> V.chunkMessages
                        |> List.map (List.length << .messages)
                        |> Expect.equal [ V.blockSize ]
            , test "blockSize + 1 → two blocks (50 + 1)" <|
                \_ ->
                    List.range 1 (V.blockSize + 1) |> List.map msg
                        |> V.chunkMessages
                        |> List.map (List.length << .messages)
                        |> Expect.equal [ V.blockSize, 1 ]
            , test "preserves order across chunks" <|
                \_ ->
                    let
                        msgs =
                            List.range 1 120 |> List.map msg

                        ids =
                            V.chunkMessages msgs
                                |> List.concatMap .messages
                                |> List.map .id
                    in
                    Expect.equal ids (List.map .id msgs)
            ]
        , describe "message roundtrip"
            [ test "plain message" <|
                \_ ->
                    D.decodeString V.decodeMessage (E.encode 2 (V.encodeMessage (msg 3)))
                        |> Expect.equal (Ok (msg 3))
            , test "message with media survives" <|
                \_ ->
                    D.decodeString V.decodeMessage (E.encode 2 (V.encodeMessage (withMedia (msg 4))))
                        |> Expect.equal (Ok (withMedia (msg 4)))
            , test "the timestamp survives the roundtrip" <|
                \_ ->
                    -- Message.time is new, and it is encoded: a version frozen
                    -- from now on must be able to draw its rows' stamps.
                    let
                        base =
                            msg 5

                        stamped =
                            { base | time = "2026-09-14T16:32:07+08:00" }
                    in
                    D.decodeString V.decodeMessage (E.encode 2 (V.encodeMessage stamped))
                        |> Expect.equal (Ok stamped)
            , test "a block frozen BEFORE time existed still decodes" <|
                \_ ->
                    -- The compatibility case that matters. encodeMessage's output
                    -- IS the object key, so adding a field moves the hash of every
                    -- block written from now on — harmless, because blocks are
                    -- immutable and an old version keeps pointing at the objects it
                    -- was frozen with. What would NOT be harmless is demanding the
                    -- new field on read: every session written before this change
                    -- would fail to browse, with the history sitting on disk and no
                    -- way to reach it. Absent decodes as "" — no frame stamped the
                    -- row, which is what "" means everywhere else.
                    let
                        legacy =
                            """{"id":"h-1","role":"assistant","content":"old","toolId":null,"toolName":null,"isError":false,"historyId":"1","media":null}"""

                        base =
                            msg 1
                    in
                    D.decodeString V.decodeMessage legacy
                        |> Expect.equal
                            (Ok { base | id = "h-1", content = "old", historyId = Just "1", time = "" })
            ]
        , describe "object roundtrips"
            [ test "block" <|
                \_ ->
                    let
                        b =
                            V.Block (List.range 1 5 |> List.map msg)
                    in
                    D.decodeString V.decodeBlock (V.blockContent b)
                        |> Expect.equal (Ok b)
            , test "run summary" <|
                \_ ->
                    let
                        r =
                            V.RunSummary "r1" "completed" 100 (Just 200) "## t1\nout"
                    in
                    D.decodeString V.decodeRunSummary (V.runContent r)
                        |> Expect.equal (Ok r)
            , test "version with plan views + parent" <|
                \_ ->
                    let
                        v =
                            { blocks = [ "b0", "b1" ]
                            , planViews = Dict.fromList [ ( "p1", Just "run-1" ), ( "p2", Nothing ) ]
                            , parent = Just "v0"
                            }
                    in
                    D.decodeString V.decodeVersion (V.versionContent v)
                        |> Expect.equal (Ok v)
            , test "session refs" <|
                \_ ->
                    let
                        s =
                            V.SessionRefs "s1" "v2" [ "v0", "v1", "v2" ] Nothing
                    in
                    D.decodeString V.decodeSessionRefs (V.refsContent s)
                        |> Expect.equal (Ok s)
            , test "session refs round-trips a work copy (C2b)" <|
                \_ ->
                    let
                        s =
                            V.SessionRefs "s1" "v2" [ "v0", "v1" ] (Just "wc-9")
                    in
                    D.decodeString V.decodeSessionRefs (V.refsContent s)
                        |> Expect.equal (Ok s)
            , test "session refs without a workCopy field decode as Nothing (lenient, pre-C2b)" <|
                \_ ->
                    -- Old files have no workCopy field: the root directory
                    -- IS the work copy.
                    D.decodeString V.decodeSessionRefs
                        """{"id":"s1","head":"v2","versions":["v0"]}"""
                        |> Expect.equal (Ok (V.SessionRefs "s1" "v2" [ "v0" ] Nothing))
            ]
        , describe "content determinism"
            [ test "same value encodes identically (hash stability)" <|
                \_ ->
                    let
                        v =
                            { blocks = [ "b0" ]
                            , planViews = Dict.empty
                            , parent = Nothing
                            }
                    in
                    Expect.equal (V.versionContent v) (V.versionContent v)
            ]
        ]
