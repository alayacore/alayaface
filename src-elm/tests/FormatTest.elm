module FormatTest exposing (suite)

import Expect
import Session.Format exposing (formatTokens, formatTokenUsage, formatWireTime)
import Test exposing (Test, describe, test)


suite : Test
suite =
    describe "Session.Format"
        [ describe "formatTokens"
            [ test "zero stays a plain integer" <|
                \_ -> Expect.equal "0" (formatTokens 0)
            , test "small counts stay plain integers" <|
                \_ -> Expect.equal "999" (formatTokens 999)
            , test "one thousand gets one decimal K" <|
                \_ -> Expect.equal "1.0K" (formatTokens 1000)
            , test "4096 -> 4.1K" <|
                \_ -> Expect.equal "4.1K" (formatTokens 4096)
            , test "decimal rounding at the tenth" <|
                \_ -> Expect.equal "4.2K" (formatTokens 4199)
            , test "trailing zero in the tenth is kept" <|
                \_ -> Expect.equal "4.0K" (formatTokens 4000)
            , test "one million gets one decimal M" <|
                \_ -> Expect.equal "1.0M" (formatTokens 1000000)
            , test "1.5M" <|
                \_ -> Expect.equal "1.5M" (formatTokens 1500000)
            ]
        , describe "formatTokenUsage"
            [ test "no data at all renders empty (view hides it)" <|
                \_ -> Expect.equal "" (formatTokenUsage 0 0)
            , test "unknown limit shows only the used count" <|
                \_ -> Expect.equal "4.1K" (formatTokenUsage 4096 0)
            , test "full readout with used, limit and percentage" <|
                \_ -> Expect.equal "4.1K/8.2K 50.0%" (formatTokenUsage 4096 8192)
            , test "small percentage keeps one decimal" <|
                \_ -> Expect.equal "4.0K/1.0M 0.4%" (formatTokenUsage 4000 1000000)
            , test "100 percent renders 100.0%" <|
                \_ -> Expect.equal "8.2K/8.2K 100.0%" (formatTokenUsage 8192 8192)
            , test "over-limit usage is shown honestly" <|
                \_ -> Expect.equal "9.0K/8.2K 109.9%" (formatTokenUsage 9000 8192)
            ]
        , describe "formatWireTime"
            [ test "the protocol's stamp loses its year and its offset" <|
                \_ ->
                    -- The shape AlayaCore's terminal draws: 14 cells, no year.
                    Expect.equal "09/14 16:32:07"
                        (formatWireTime "2026-09-14T16:32:07+08:00")
            , test "a negative offset is dropped the same way" <|
                \_ ->
                    -- The digits are the producing host's wall clock, so the
                    -- offset is never converted — only removed.
                    Expect.equal "09/14 00:32:07"
                        (formatWireTime "2026-09-14T00:32:07-05:00")
            , test "a stamp with no offset still formats" <|
                \_ ->
                    Expect.equal "12/31 23:59:59" (formatWireTime "2026-12-31T23:59:59Z")
            , test "a fractional-seconds stamp is truncated, not mis-sliced" <|
                \_ ->
                    Expect.equal "01/01 00:00:00"
                        (formatWireTime "2027-01-01T00:00:00.123456789+00:00")
            , test "an empty time draws no stamp" <|
                \_ -> Expect.equal "" (formatWireTime "")
            , test "a time too short to be RFC3339 draws no stamp" <|
                \_ -> Expect.equal "" (formatWireTime "2026-09-14")
            , test "a non-numeric field draws no stamp rather than junk" <|
                \_ -> Expect.equal "" (formatWireTime "????-??-??T??:??:??")
            ]
        ]
