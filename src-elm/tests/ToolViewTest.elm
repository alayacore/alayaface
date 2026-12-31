module ToolViewTest exposing (tests)

import Expect
import Json.Decode as D
import Json.Encode as E
import Test exposing (Test, describe, test)
import Session.ToolView as TV exposing (DiffLine(..))


tests : Test
tests =
    describe "Session.ToolView"
        [ describe "diffBlocks (edit block replacement)"
            [ test "identical text is all context lines" <|
                \_ ->
                    TV.diffBlocks "a\nb\nc" "a\nb\nc"
                        |> Expect.equal [ Context "a", Context "b", Context "c" ]
            , test "single-line change keeps common prefix and suffix as context" <|
                \_ ->
                    TV.diffBlocks "alpha\nOLD\nomega" "alpha\nNEW\nomega"
                        |> Expect.equal
                            [ Context "alpha"
                            , Deleted "OLD"
                            , Added "NEW"
                            , Context "omega"
                            ]
            , test "complete rewrite is deletions followed by additions" <|
                \_ ->
                    TV.diffBlocks "one\ntwo" "three\nfour"
                        |> Expect.equal [ Deleted "one", Deleted "two", Added "three", Added "four" ]
            , test "pure insertion has no deletion lines" <|
                \_ ->
                    TV.diffBlocks "" "hello\nworld"
                        |> Expect.equal [ Added "hello", Added "world" ]
            , test "pure deletion has no addition lines" <|
                \_ ->
                    TV.diffBlocks "hello\nworld" ""
                        |> Expect.equal [ Deleted "hello", Deleted "world" ]
            , test "inserted middle line is one addition between context" <|
                \_ ->
                    TV.diffBlocks "a\nb\nc" "a\nb\nb\nc"
                        |> Expect.equal [ Context "a", Context "b", Added "b", Context "c" ]
            , test "empty strings produce an empty diff" <|
                \_ ->
                    TV.diffBlocks "" ""
                        |> Expect.equal []
            ]
        , describe "editFileDecoder"
            [ test "decodes path, old and new" <|
                \_ ->
                    E.object
                        [ ( "path", E.string "src/Main.elm" )
                        , ( "old", E.string "old text" )
                        , ( "new", E.string "new text" )
                        ]
                        |> D.decodeValue TV.editFileDecoder
                        |> Result.map .old
                        |> Expect.equal (Ok "old text")
            , test "the pre-v27 spelling is refused, so a stale frame is visible as the fallback" <|
                \_ ->
                    -- v27 renamed `old-string`/`new-string` to `old`/`new`. This is
                    -- the frame a v26 core sends, and the decoder must NOT accept it:
                    -- a decoder that took either spelling would keep the diff working
                    -- against an old core while hiding that the wire moved. A failure
                    -- here is what sends editView to the JSON fallback, which is the
                    -- honest render for an input this client cannot read.
                    E.object
                        [ ( "path", E.string "src/Main.elm" )
                        , ( "old-string", E.string "old text" )
                        , ( "new-string", E.string "new text" )
                        ]
                        |> D.decodeValue TV.editFileDecoder
                        |> Expect.err
            , test "fails when a required field is missing" <|
                \_ ->
                    E.object [ ( "path", E.string "x" ) ]
                        |> D.decodeValue TV.editFileDecoder
                        |> Expect.err
            ]
        ]
