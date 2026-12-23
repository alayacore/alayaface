module Session.Types exposing
    ( Role(..)
    , roleToString
    , roleFromString
    , roleLabel
    , MediaType(..)
    , mediaTypeToString
    , mediaTypeFromString
    , MediaItem
    , StagedMedia
    , Message
    , defaultCollapsed
    , isMsgCollapsed
    , toggleMsgCollapsed
    , ToolCall
    , SessionState
    , ModelInfo
    , ModelDraft
    , McpInfo
    , McpDraft
    , emptyMcpDraft
    , latestMcpProtoVersion
    , mcpProtoVersions
    , emptySession
    , FilePickerState
    , emptyFilePicker
    , PendingConfirm
    , McpAuth
    , FileMode(..)
    , DirEntry
    )

import Dict exposing (Dict)
import Set exposing (Set)
import Json.Encode as E
import Session.Selector


-- Media Types

type MediaType
    = Image
    | Audio
    | Video
    | Document


mediaTypeToString : MediaType -> String
mediaTypeToString mt =
    case mt of
        Image -> "image"
        Audio -> "audio"
        Video -> "video"
        Document -> "document"


mediaTypeFromString : String -> Maybe MediaType
mediaTypeFromString s =
    case s of
        "image" -> Just Image
        "audio" -> Just Audio
        "video" -> Just Video
        "document" -> Just Document
        _ -> Nothing


-- File Picker Types

type FileMode
    = Local
    | Url


type alias DirEntry =
    { name : String
    , isDir : Bool
    }


type alias MediaItem =
    { mediaType : MediaType
    , uri : String
    , name : Maybe String
    }


type alias StagedMedia =
    { id : String
    , mediaType : MediaType
    , uri : String
    , name : Maybe String
    }


-- Role

type Role
    = User
    | Assistant
    | Tool
    | System
    | Reasoning
    | Notify
    | Error


roleToString : Role -> String
roleToString r =
    case r of
        User -> "user"
        Assistant -> "assistant"
        Tool -> "tool"
        System -> "system"
        Reasoning -> "reasoning"
        Notify -> "notify"
        Error -> "error"


roleFromString : String -> Maybe Role
roleFromString s =
    case s of
        "user" -> Just User
        "assistant" -> Just Assistant
        "tool" -> Just Tool
        "system" -> Just System
        "reasoning" -> Just Reasoning
        "notify" -> Just Notify
        "error" -> Just Error
        _ -> Nothing


-- Display label for a role. Mirrors roleToString but uses the
-- human-facing tag in the message header (USER PROMPT / TOOL CALL). Kept
-- separate from roleToString because that one is the wire format
-- (lowercase, used for HTML class names and JSON serialization) — the
-- two cannot drift.

roleLabel : Role -> String
roleLabel r =
    case r of
        User ->
            "USER PROMPT"

        Assistant ->
            "ASSISTANT"

        Tool ->
            "TOOL CALL"

        System ->
            "SYSTEM"

        Reasoning ->
            "REASONING"

        Notify ->
            "SYSTEM NOTIFY"

        Error ->
            "SYSTEM ERROR"


-- Message

{-| One transcript window.

`time` is the moment the window OPENED, taken from the protocol: the `"time"`
field of the frame that opened it — the empty `AX` that starts a content block,
the `AF` that starts a tool call, the `UX` that echoes a user message. It is
RFC3339 as the frame carried it, and **empty when no frame said otherwise**;
this client never reads a clock of its own, which is the rule AlayaCore's TUI
follows (`applyWireTime`: a frame without a time leaves the window's time zero,
and a row with no time draws no stamp rather than inventing one).

Set ONCE, at creation. A window's later frames never move it: a block's closing
`AX` carries the same value anyway, and a tool's `UF` carries its own later time
(the moment the tool ended) which belongs to the result part in the record, not
to the call's row on screen.
-}
type alias Message =
    { id : String
    , role : Role
    , content : String
    , toolId : Maybe String
    , toolName : Maybe String
    , isError : Bool
    , historyId : Maybe String
    , media : Maybe (List MediaItem)
    , time : String
    }


-- Message Collapse
--
-- Collapse state is a Dict keyed by message id holding the user's
-- EXPLICIT choice (True = collapsed, False = expanded). Messages without
-- an entry fall back to a role-based default, so tool/reasoning/user
-- frames start collapsed while assistant frames start expanded. Only
-- the assistant's reply is the thing the user actively reads; user
-- echoes, tool windows, and reasoning are reference material that gets
-- in the way when expanded.

defaultCollapsed : Role -> Bool
defaultCollapsed role =
    case role of
        Tool ->
            True

        Reasoning ->
            True

        -- User echoes are replayed back from the core for every prompt;
        -- the user just typed them, so there's no new info to expand
        -- into. Keep them folded by default.
        User ->
            True

        -- Error/Notify frames (incl. local voice-input errors) are
        -- collapsed by default too: they are transient status rows, not
        -- conversation content — expand to read the details.
        Error ->
            True

        Notify ->
            True

        _ ->
            False


isMsgCollapsed : Dict String Bool -> Message -> Bool
isMsgCollapsed dict msg =
    case Dict.get msg.id dict of
        Just v ->
            v

        Nothing ->
            defaultCollapsed msg.role


toggleMsgCollapsed : Dict String Bool -> Message -> Dict String Bool
toggleMsgCollapsed dict msg =
    Dict.insert msg.id (not (isMsgCollapsed dict msg)) dict


-- Tool Call

type alias ToolCall =
    { id : String
    , name : String
    , input : Maybe (Dict String E.Value)
    , output : Maybe String
    , isError : Bool
    , started : Bool
    , inputReceived : Bool
    , accumulatedDelta : Maybe String
    }


-- Pending Confirm

type alias PendingConfirm =
    { id : String
    , toolName : Maybe String
    , toolInput : Maybe String
    }


-- MCP OAuth request for one server. Multiple servers can need
-- authorization during a single init; each is tracked independently.

type alias McpAuth =
    { server : String
    , url : String
    }


-- Session State

type alias SessionState =
    { id : String
    , connected : Bool
    -- True once the core's explicit readiness signal arrives
    -- (SM {"type":"session","data":{"state":"ready"}}): MCP servers are
    -- initialized, replay ended, the session is interactive. Node prompts are
    -- held until this flips — see Plan/Update.elm's SendPrompt arm for why the
    -- client still gates on it now that a pre-ready prompt is held core-side
    -- rather than refused.
    , ready : Bool
    , statusMsg : String
    , messages : List Message
    , staged : List StagedMedia
    , models : List ModelInfo
    , activeModelId : Maybe Int
    , activeModelName : String
      -- Reasoning level (0|1|2), set via the `:reasoning_level_set` command /
      -- the input-bar selector; the core reports the active level in its
      -- boot SM {"type":"reasoning_level",...}.
    , reasoningLevel : Int
    , taskRunning : Bool
    , taskCurrentStep : Int
    , taskMaxSteps : Int
      -- Latest completed step's end-to-end throughput (tokens/sec,
      -- latency included) and time-to-first-token (ms), reported by the
      -- core in SM task frames (step_tps / ttft_ms). 0 until a step
      -- with output tokens completes; the session-bar renders them as a
      -- compact speed readout (mirrors the terminal adapter's status
      -- bar speed segment).
    , taskStepTps : Float
    , taskTtftMs : Int
    , contextTokens : Int
    , contextLimit : Int
    , historyContents : Dict String String
    , toolCalls : Dict String ToolCall
    , input : String
    , sendPending : Bool
    , atBottom : Bool
    , processedEchoIds : Set.Set String
    , msgCollapsed : Dict.Dict String Bool
    , pendingConfirm : List PendingConfirm
    -- Close-session confirmation overlay (per-session, like
    -- pendingConfirm): True while the user is choosing between Close /
    -- Close and Delete / Cancel for THIS session (window ✕ or Ctrl+W).
    , closeConfirm : Bool
    -- Cancel-task confirmation overlay (per-session): True while the
    -- user is choosing whether to abort THIS session's running task
    -- (send button's Cancel state, or Ctrl+G).
    , cancelTaskConfirm : Bool
    , pendingMcpAuths : List McpAuth
    , mcpAuthRunning : Maybe String
    , filePicker : FilePickerState
    , mediaPreview : Maybe MediaItem
    , mcpStatus : Maybe String
    , mcpServers : List String
      -- Overlay state (per-session)
    , showModelSelector : Bool
    , modelSelector : Session.Selector.State ModelInfo ModelDraft
      -- Voice input (P-series): voiceActive = mic recording in progress
      -- (toggle on the mic button); asrBusy = transcription running
      -- (waiting for the asr_transcribe result — the mic button turns
      -- into a cancel); asrDiscard = the user cancelled a pending
      -- transcription, so its result must be dropped when it arrives.
      -- rawRecording = the raw-audio button is recording the mic; on
      -- stop the WAV data URI is sent straight to AlayaCore as a UA
      -- (user audio) frame.
    , voiceActive : Bool
    , asrBusy : Bool
    , asrDiscard : Bool
    , rawRecording : Bool
    }


-- File Picker State
--
-- All picker UI state grouped in one record (previously 14 flat
-- filePicker* fields on SessionState). Pure logic lives in
-- Session/FilePicker.elm.

type alias FilePickerState =
    { show : Bool
    , mode : FileMode
    , input : String
    , filter : String
    , entries : List DirEntry
    , dir : String
    , baseDir : String
    , selected : Int
    , loading : Bool
    , error : Maybe String
    , savedLocalPath : String
    , savedUrlPath : String
    , pendingFileName : String
    }


emptyFilePicker : FilePickerState
emptyFilePicker =
    { show = False
    , mode = Local
    , input = ""
    , filter = ""
    , entries = []
    , dir = ""
    , baseDir = ""
    , selected = 0
    , loading = False
    , error = Nothing
    , savedLocalPath = ""
    , savedUrlPath = ""
    , pendingFileName = ""
    }


{-| One entry of AlayaCore's `model.conf`, as the UI knows it.

The field set mirrors AlayaCore's `protocol.ModelInfo` (the `:model_list`
payload) EXACTLY, and every field is editable in Overlay.ModelEditor.
That is not cosmetic: AlayaFace writes the whole `model.conf` and AlayaCore
reads it back, so a field missing here is a field deleted from the user's
config file. `extras` (see ModelConfig) catches keys newer than this record
for the same reason.
-}
type alias ModelInfo =
    { id : Int
    , name : String
    , protocolType : String
    , baseUrl : String
    , apiKey : String
    , modelId : String
    , contextLimit : Int
    , maxTokens : Int
    , reasoningField : String
    , reasoning0 : String
    , reasoning1 : String
    , reasoning2 : String
    , serialToolCalls : Bool
      -- The declaration as JSON array text (`["text","image"]`), because that
      -- is what model.conf holds and what the editor edits. "" is AlayaCore's
      -- "not declared" (the wire sends null, the file holds no line); "[]" is
      -- a declaration that reads as "no media". The two must stay apart: an
      -- empty list is not an absent one.
    , inputModalities : String
    , extras : Dict String String
    }


{-| The edit-form draft of a `ModelInfo`: every value is the text as typed,
so a half-finished input survives a keystroke instead of snapping to a
number. `Session.ModelConfig.modelFromDraft` converts on save, and
`draftProblems` blocks the save when the text cannot be converted.
-}
type alias ModelDraft =
    { id : Int
    , name : String
    , protocolType : String
    , baseUrl : String
    , apiKey : String
    , modelId : String
    , contextLimit : String
    , maxTokens : String
    , reasoningField : String
    , reasoning0 : String
    , reasoning1 : String
    , reasoning2 : String
    , serialToolCalls : String
    , inputModalities : String
    , extras : Dict String String
    }


-- MCP server (mirrors mcp.conf key-value blocks; args/env kept as raw JSON text)
-- `type` is a UI concept (http/stdio) inferred from url presence; not persisted.
-- `authScopes` is the raw `auth-scopes` JSON array (OAuth). `extras` carries
-- keys this build does not model (raw conf values) so a save cannot delete them.

type alias McpInfo =
    { id : Int
    , type_ : String
    , server : String
    , url : String
    , command : String
    , args : String
    , env : String
    , authType : String
    , authScopes : String
    , authToken : String
    , authClientId : String
    , authClientSecret : String
    , protoVersion : String
    , extras : Dict String String
    }


type alias McpDraft =
    { id : Int
    , type_ : String
    , server : String
    , url : String
    , command : String
    , args : String
    , env : String
    , authType : String
    , authScopes : String
    , authToken : String
    , authClientId : String
    , authClientSecret : String
    , protoVersion : String
    , extras : Dict String String
    }


emptyMcpDraft : McpDraft
emptyMcpDraft =
    { id = 0
    , type_ = "http"
    , server = ""
    , url = ""
    , command = ""
    , args = ""
    , env = ""
    , authType = ""
    , authScopes = ""
    , authToken = ""
    , authClientId = ""
    , authClientSecret = ""
    , protoVersion = latestMcpProtoVersion
    , extras = Dict.empty
    }


-- Latest MCP protocol version used as the default for new servers.
latestMcpProtoVersion : String
latestMcpProtoVersion =
    "2026-07-28"


-- Canonical list of known MCP protocol versions. Overlay/McpEditor
-- derives its dropdown options from this so the two cannot drift.
mcpProtoVersions : List String
mcpProtoVersions =
    [ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25", latestMcpProtoVersion ]


emptySession : String -> SessionState
emptySession id =
    { id = id
    , connected = True
    , ready = False
    , statusMsg = "Connected"
    , messages = []
    , staged = []
    , models = []
    , activeModelId = Nothing
    , activeModelName = ""
    , reasoningLevel = 1
    , taskRunning = False
    , taskCurrentStep = 0
    , taskMaxSteps = 0
    , taskStepTps = 0
    , taskTtftMs = 0
    , contextTokens = 0
    , contextLimit = 0
    , historyContents = Dict.empty
    , toolCalls = Dict.empty
    , input = ""
    , sendPending = False
    , atBottom = True
    , processedEchoIds = Set.empty
    , msgCollapsed = Dict.empty
    , pendingConfirm = []
    , closeConfirm = False
    , cancelTaskConfirm = False
    , pendingMcpAuths = []
    , mcpAuthRunning = Nothing
    , filePicker = emptyFilePicker
    , mediaPreview = Nothing
    , mcpStatus = Nothing
    , mcpServers = []
    , showModelSelector = False
    , modelSelector = Session.Selector.empty
    , voiceActive = False
    , asrBusy = False
    , asrDiscard = False
    , rawRecording = False
    }
