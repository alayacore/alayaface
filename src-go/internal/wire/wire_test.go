package wire

import (
	"bufio"
	"bytes"
	"encoding/json"
	"strings"
	"testing"
)

func readOne(t *testing.T, raw []byte) (*Frame, error) {
	t.Helper()
	return ReadFrame(bufio.NewReader(bytes.NewReader(raw)))
}

func TestEncodeReadRoundtrip(t *testing.T) {
	value := `{"type":"text","text":"hello world"}`
	var buf bytes.Buffer
	if err := WriteFrame(&buf, "UX", value); err != nil {
		t.Fatal(err)
	}

	frame, err := ReadFrame(bufio.NewReader(&buf))
	if err != nil {
		t.Fatal(err)
	}
	if frame == nil {
		t.Fatal("expected a frame, got EOF")
	}
	if frame.Tag != "UX" {
		t.Errorf("tag = %q, want UX", frame.Tag)
	}
	if frame.Value != value {
		t.Errorf("value = %q, want %q", frame.Value, value)
	}
	// A control frame carries no value.
	if err := WriteFrame(&buf, "UE", ""); err != nil {
		t.Fatal(err)
	}
	// Whole stream consumed: the next read is a clean EOF.
	next, err := ReadFrame(bufio.NewReader(&buf))
	if err != nil {
		t.Fatal(err)
	}
	if next == nil {
		t.Fatal("expected the UE control frame, got EOF")
	}
	if next.Tag != "UE" || next.Value != "" {
		t.Errorf("control frame = %+v, want UE with empty value", next)
	}
}

func TestEncodeIsTagValueNewline(t *testing.T) {
	value := `{"type":"text","text":"hi"}`
	buf, err := Encode("UX", value)
	if err != nil {
		t.Fatal(err)
	}
	// [tag 2][value][\n] — no length field, no separator.
	want := "UX" + value + "\n"
	if string(buf) != want {
		t.Errorf("encoded frame = %q, want %q", buf, want)
	}
}

func TestReadFrameEOFReturnsNil(t *testing.T) {
	frame, err := readOne(t, nil)
	if err != nil {
		t.Fatal(err)
	}
	if frame != nil {
		t.Errorf("expected EOF, got %+v", frame)
	}
}

func TestReadFrameTruncatedLineIsError(t *testing.T) {
	// A stream that ends mid-frame is a failure to report, not a frame.
	if _, err := readOne(t, []byte(`UX{"type":"text"`)); err == nil {
		t.Error("expected an error for an unterminated frame")
	}
}

func TestReadFrameBlankLineIsError(t *testing.T) {
	if _, err := readOne(t, []byte("\n")); err == nil {
		t.Error("expected an error for a blank line")
	}
}

func TestReadFrameShortTagIsError(t *testing.T) {
	if _, err := readOne(t, []byte("U\n")); err == nil {
		t.Error("expected an error for a one-letter tag")
	}
}

func TestReadFrameNonLetterTagIsError(t *testing.T) {
	if _, err := readOne(t, []byte(`1X{"type":"text"}`+"\n")); err == nil {
		t.Error("expected an error for a non-letter tag")
	}
}

func TestReadFrameValueNotJSONObjectIsError(t *testing.T) {
	if _, err := readOne(t, []byte("UXhello\n")); err == nil {
		t.Error("expected an error for a value that is not a JSON object")
	}
}

func TestReadFrameAcceptsTrailingCR(t *testing.T) {
	// A writer on a platform that translates line endings emits CRLF.
	frame, err := readOne(t, []byte(`UX{"type":"text","text":"hi"}`+"\r\n"))
	if err != nil {
		t.Fatal(err)
	}
	if frame == nil || frame.Tag != "UX" || frame.Value != `{"type":"text","text":"hi"}` {
		t.Errorf("CRLF frame = %+v", frame)
	}
}

func TestEncodeRejectsBadInput(t *testing.T) {
	cases := []struct {
		name  string
		tag   string
		value string
	}{
		{"short tag", "U", "{}"},
		{"non-letter tag", "1X", "{}"},
		{"value not an object", "UX", "hello"},
		{"value with raw LF", "UX", "{\n}"},
		{"value with raw CR", "UX", "{\r}"},
	}
	for _, tc := range cases {
		if _, err := Encode(tc.tag, tc.value); err == nil {
			t.Errorf("%s: expected an encode error", tc.name)
		}
	}
}

func TestEncodeRejectsOversizedFrame(t *testing.T) {
	// A frame is tag + value + terminator; one byte over the bound is refused
	// without building it.
	value := "{" + strings.Repeat("x", MaxFrameSize) + "}"
	if _, err := Encode("UX", value); err == nil {
		t.Error("expected an error for an oversized frame")
	}
}

// TestContentDataRoundtrip pins the v14+ content-frame body: a content item's
// kind travels in "type", the history id in "id", and the message time in
// "time".
func TestContentDataRoundtrip(t *testing.T) {
	data := ContentData{
		ContentMeta: ContentMeta{ID: "7", Time: "2026-10-14T02:06:07Z"},
		ContentItem: ContentItem{Type: "text", Text: "hi"},
	}
	b, err := json.Marshal(data)
	if err != nil {
		t.Fatal(err)
	}
	if string(b) != `{"id":"7","time":"2026-10-14T02:06:07Z","type":"text","text":"hi"}` {
		t.Errorf("content body = %s", b)
	}
	var back ContentData
	if err := json.Unmarshal(b, &back); err != nil {
		t.Fatal(err)
	}
	if back.ID != "7" || back.Type != "text" || back.Text != "hi" {
		t.Errorf("roundtrip = %+v", back)
	}
}

// A video's fps is a NUMBER, not only an integer (AlayaCore v23): 0.5 is a
// legal rate, and a whole rate still writes 5. An int field fails the whole
// unmarshal on a fraction and drops the frame — silently, so it is pinned.
// Mirrors Rust's a_fractional_video_rate_decodes.
func TestFractionalVideoRateDecodes(t *testing.T) {
	var item ContentData
	if err := json.Unmarshal([]byte(`{"type":"video","uri":"v.mp4","fps":0.5,"res":1}`), &item); err != nil {
		t.Fatalf("a fractional rate must decode: %v", err)
	}
	if item.FPS != 0.5 || item.Res != 1 {
		t.Errorf("decoded fps=%v res=%d, want 0.5 and 1", item.FPS, item.Res)
	}

	// A whole rate must not gain a decimal point on the way back out.
	b, err := json.Marshal(ContentData{ContentItem: ContentItem{Type: "video", FPS: 5}})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `"fps":5`) {
		t.Errorf("whole rate wrote %s, want \"fps\":5", b)
	}
}

// The payload keys are the WIRE, and a marshal-then-unmarshal round trip
// cannot see them: a struct whose tag says `call_id` round-trips perfectly and
// still speaks a vocabulary the core stopped reading at v22. These two cases
// pin the spelling in both directions, which is what a rename actually breaks.
func TestPayloadKeysAreTheWireSpelling(t *testing.T) {
	// Decoding the core's own spelling must fill the struct.
	var in ToolOutputData
	if err := json.Unmarshal([]byte(`{"call-id":"t5","output":[],"is-error":true}`), &in); err != nil {
		t.Fatal(err)
	}
	if in.CallID != "t5" || !in.IsError {
		t.Errorf("decoded %+v from the core's keys; the tags do not name them", in)
	}

	// Encoding must emit the core's spelling.
	b, err := json.Marshal(ToolOutputData{CallID: "t5", Output: json.RawMessage(`[]`)})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `"call-id"`) {
		t.Errorf("encoded %s — no call-id key", b)
	}

	cmd, err := json.Marshal(CmdMsg{CommandID: "c1", Name: "save"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(cmd), `"command-id"`) {
		t.Errorf("encoded %s — no command-id key", cmd)
	}
	var backCmd CmdMsg
	if err := json.Unmarshal([]byte(`{"command-id":"c1","name":"save"}`), &backCmd); err != nil {
		t.Fatal(err)
	}
	if backCmd.CommandID != "c1" {
		t.Errorf("decoded %+v from the core's CI keys; the tags do not name them", backCmd)
	}
}

func TestJSONPayloadsRoundtrip(t *testing.T) {
	out := ToolOutputData{
		CallID: "t5",
		Output: json.RawMessage(`[{"type": "text", "text": "ok"}]`),
	}
	s, err := json.Marshal(out)
	if err != nil {
		t.Fatal(err)
	}
	var back ToolOutputData
	if err := json.Unmarshal(s, &back); err != nil {
		t.Fatal(err)
	}
	if back.CallID != "t5" {
		t.Errorf("call-id = %q, want t5", back.CallID)
	}
	if back.IsError {
		t.Error("is-error should default to false")
	}
	var arr []map[string]any
	if err := json.Unmarshal(back.Output, &arr); err != nil {
		t.Fatal(err)
	}
	if arr[0]["text"] != "ok" {
		t.Errorf("output[0].text = %v, want ok", arr[0]["text"])
	}

	cmd := CmdMsg{CommandID: "c1", Name: "save", Args: "/tmp/x"}
	s, err = json.Marshal(cmd)
	if err != nil {
		t.Fatal(err)
	}
	var backCmd CmdMsg
	if err := json.Unmarshal(s, &backCmd); err != nil {
		t.Fatal(err)
	}
	if backCmd.Name != "save" {
		t.Errorf("name = %q, want save", backCmd.Name)
	}
	if backCmd.Args != "/tmp/x" {
		t.Errorf("args = %q, want /tmp/x", backCmd.Args)
	}
	if backCmd.CommandID != "c1" {
		t.Errorf("command-id = %q, want c1", backCmd.CommandID)
	}
}
