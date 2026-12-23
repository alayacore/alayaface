module Session.Format exposing (formatTokens, formatTokenUsage, formatSpeed, formatWireTime)

{-| Token-count formatting for the session bar readout.

`formatTokens` compacts a raw token count into human units:

    0         -> "0"
    999       -> "999"
    1000      -> "1.0K"
    4096      -> "4.1K"
    1000000   -> "1.0M"

`formatTokenUsage` renders the readout "used/limit pct%" (e.g.
"4.1K/8.2K 50.0%"). Until the limit is known (no SM "model" frame has
arrived yet) only the used count is shown, and with no data at all the
readout is empty (the view hides it).
-}


formatTokens : Int -> String
formatTokens n =
    if n >= 1000000 then
        oneDecimal (toFloat n / 1000000) ++ "M"

    else if n >= 1000 then
        oneDecimal (toFloat n / 1000) ++ "K"

    else
        String.fromInt n


formatTokenUsage : Int -> Int -> String
formatTokenUsage used limit =
    if limit <= 0 then
        if used <= 0 then
            ""

        else
            formatTokens used

    else
        formatTokens used
            ++ "/"
            ++ formatTokens limit
            ++ " "
            ++ oneDecimal (toFloat used * 100 / toFloat limit)
            ++ "%"


{-| Speed readout for the session bar, mirroring the terminal adapter's
status-bar speed segment: the latest completed step's end-to-end
throughput, with TTFT when the core reported it.

    12.5 0      -> "12.5 tok/s"
    12.5 1200   -> "12.5 tok/s · ttft 1.2s"
    0    1200   -> ""        (no step with output tokens yet)

`step_tps` / `ttft_ms` come from SM task frames (adapter-guide); they are
absent (0) until the first step with output tokens completes.
-}
formatSpeed : Float -> Int -> String
formatSpeed stepTps ttftMs =
    if stepTps <= 0 then
        ""

    else if ttftMs > 0 then
        oneDecimal stepTps ++ " tok/s · ttft " ++ oneDecimal (toFloat ttftMs / 1000) ++ "s"

    else
        oneDecimal stepTps ++ " tok/s"


{-| One decimal place, always shown: 4.096 -> "4.1", 4.0 -> "4.0",
0.4 -> "0.4" (String.fromFloat would drop the trailing ".0").
-}
oneDecimal : Float -> String
oneDecimal v =
    let
        scaled =
            round (v * 10)

        whole =
            scaled // 10

        frac =
            abs (modBy 10 scaled)
    in
    String.fromInt whole ++ "." ++ String.fromInt frac


{-| The wall clock a transcript row carries: "2026-09-14T16:32:07+08:00" →
"09/14 16:32:07". AlayaCore's terminal draws the same shape (`timestampLayout`,
"01/02 15:04:05"), and drops the year for the same reason: a transcript is read
top to bottom, so row order IS the ordering and nothing looks a row up by its
year. A session crossing New Year still reads in order.

Pure string surgery on the first 19 characters, which is all RFC3339's date and
time. There is deliberately no Date parsing and no timezone conversion: the core
stamps a frame with its own host's `time.Now()` and writes RFC3339, so those
digits ALREADY are that host's wall clock. Running them through a timezone would
move a row off the moment its block was born — the one thing protocol v26 exists
to prevent — so the offset is dropped, not converted.

Anything that is not that shape yields "", and the view draws no stamp for it.
That is the core's rule rather than a fallback: a frame with no time leaves the
window's time zero and the row shows its label alone, never a clock invented
here.
-}
formatWireTime : String -> String
formatWireTime t =
    if String.length t < 19 then
        ""

    else
        -- RFC3339's date and time are the first 19 characters: YYYY-MM-DD then
        -- HH:MM:SS. Validating means the six digit runs are digits AND the two
        -- separators are colons — the core parses with time.Parse and draws
        -- nothing when that fails, so a frame carrying junk must not reach the
        -- row as junk. (Checking one concatenated string of digits would be
        -- simpler and wrong: the time's own colons are not digits.)
        let
            digitsOnly =
                String.slice 0 4 t
                    ++ String.slice 5 7 t
                    ++ String.slice 8 10 t
                    ++ String.slice 11 13 t
                    ++ String.slice 14 16 t
                    ++ String.slice 17 19 t

            colonsOk =
                String.slice 13 14 t == ":" && String.slice 16 17 t == ":"
        in
        if String.length digitsOnly == 14 && String.all Char.isDigit digitsOnly && colonsOk then
            String.slice 5 7 t ++ "/" ++ String.slice 8 10 t ++ " " ++ String.slice 11 19 t

        else
            ""
