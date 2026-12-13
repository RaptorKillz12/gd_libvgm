extends Control
class_name GenesisRegisterVisualizer

## Compact Genesis sound-test monitor: six FM lanes and four PSG lanes.
## Feed decoded events from VGMNoteEventParser.consume_live_register_writes().
const LANE_NAMES: Array[String] = ["FM 1", "FM 2", "FM 3", "FM 4", "FM 5", "FM 6", "PSG 1", "PSG 2", "PSG 3", "NOISE"]
const EVENT_HOLD_SECONDS := 0.18
const LEFT_GUTTER := 48.0
const TOP_GUTTER := 22.0
const BOTTOM_GUTTER := 8.0

var _active: Array[bool] = []
var _frequencies: Array[float] = []
var _midi_notes: Array[int] = []
var _activity: Array[float] = []
var _operator_masks: Array[int] = []
var _last_event_msec: Array[int] = []
var _noise_modes: Array[String] = []
var _font: Font

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	_font = ThemeDB.fallback_font
	for i in range(10):
		_active.append(false)
		_frequencies.append(0.0)
		_midi_notes.append(-1)
		_activity.append(0.0)
		_operator_masks.append(0)
		_last_event_msec.append(0)
		_noise_modes.append("")

func clear() -> void:
	for i in range(10):
		_active[i] = false
		_frequencies[i] = 0.0
		_midi_notes[i] = -1
		_activity[i] = 0.0
		_operator_masks[i] = 0
		_last_event_msec[i] = 0
	queue_redraw()

## Accepts the dictionaries returned by VGMNoteEventParser.decode_live_register_writes().
func consume_events(decoded_events: Array[Dictionary]) -> void:
	var now := Time.get_ticks_msec()
	for event in decoded_events:
		var chip := str(event.get("chip", ""))
		var channel := int(event.get("channel", -1))
		var lane := channel if chip == "YM2612" else channel + 6
		if lane < 0 or lane >= 10:
			continue
		var kind := str(event.get("type", ""))
		if kind == "note_on" or kind == "noise_on":
			_active[lane] = true
		elif kind == "note_off" or kind == "noise_off":
			_active[lane] = false
		elif kind == "operator_on":
			_operator_masks[lane] |= 1 << int(event.get("operator", 0))
		elif kind == "operator_off":
			_operator_masks[lane] &= ~(1 << int(event.get("operator", 0)))
		elif kind == "noise_mode_change":
			_noise_modes[lane] = "WHITE" if bool(event.get("white_noise", false)) else "PERIODIC"
		if event.has("frequency"):
			_frequencies[lane] = float(event.frequency)
		if event.has("midi_note"):
			_midi_notes[lane] = int(event.midi_note)
		if kind in ["note_on", "noise_on", "pitch_change", "operator_on", "volume_change"]:
			_activity[lane] = 1.0
			_last_event_msec[lane] = now
	queue_redraw()

func _process(_delta: float) -> void:
	var now := Time.get_ticks_msec()
	var changed := false
	for i in range(10):
		if _activity[i] > 0.0:
			var age := float(now - _last_event_msec[i]) / 1000.0
			var next_value := clampf(1.0 - age / EVENT_HOLD_SECONDS, 0.0, 1.0)
			if not is_equal_approx(next_value, _activity[i]):
				_activity[i] = next_value
				changed = true
	if changed:
		queue_redraw()

func _draw() -> void:
	var size := get_size()
	draw_rect(Rect2(Vector2.ZERO, size), Color("#101323"), true)
	draw_rect(Rect2(Vector2(0, 0), Vector2(size.x, 20)), Color("#202944"), true)
	draw_string(_font, Vector2(8, 14), "GENESIS SOUND MONITOR", HORIZONTAL_ALIGNMENT_LEFT, -1, 10, Color("#e8edff"))
	var lane_height := maxf((size.y - TOP_GUTTER - BOTTOM_GUTTER) / 10.0, 12.0)
	var bar_width := maxf(size.x - LEFT_GUTTER - 12.0, 1.0)
	for i in range(10):
		var y := TOP_GUTTER + float(i) * lane_height
		var center_y := y + lane_height * 0.5
		var is_fm := i < 6
		var lane_color := Color("#54d6ff") if is_fm else Color("#ffca63")
		if i == 2:
			lane_color = Color("#a78bfa")
		draw_rect(Rect2(Vector2(LEFT_GUTTER, y), Vector2(bar_width, lane_height - 2.0)), Color("#1a2034"), true)
		draw_string(_font, Vector2(7, center_y + 4), LANE_NAMES[i], HORIZONTAL_ALIGNMENT_LEFT, LEFT_GUTTER - 10, 10, Color("#cbd5ed"))
		var level := _activity[i]
		var fill_width := bar_width * (0.12 + 0.88 * level) if _active[i] else bar_width * level
		if fill_width > 0.5:
			draw_rect(Rect2(Vector2(LEFT_GUTTER, y + 2), Vector2(fill_width, lane_height - 6.0)), Color(lane_color, 0.22 + 0.78 * level), true)
		if _active[i]:
			draw_rect(Rect2(Vector2(LEFT_GUTTER, y + 2), Vector2(3, lane_height - 6.0)), lane_color, true)
		var note_text := _noise_modes[i] if i == 9 else (_note_name(_midi_notes[i]) if _midi_notes[i] >= 0 else "--")
		var hz_text := "%.1f Hz" % _frequencies[i] if _frequencies[i] > 0.0 else ""
		var right_text := note_text + ("  " + hz_text if hz_text != "" else "")
		if is_fm:
			right_text += "  OP:%X" % _operator_masks[i]
		draw_string(_font, Vector2(LEFT_GUTTER + 5, center_y + 4), right_text, HORIZONTAL_ALIGNMENT_LEFT, bar_width - 8, 9, Color("#f4f6ff"))
		draw_line(Vector2(LEFT_GUTTER, y + lane_height - 1), Vector2(size.x - 8, y + lane_height - 1), Color("#333c55"), 1.0)

func _note_name(midi: int) -> String:
	const NAMES := ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
	return "%s%d" % [NAMES[posmod(midi, 12)], floori(float(midi) / 12.0) - 1]
