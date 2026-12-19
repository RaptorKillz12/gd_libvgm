extends Control
## Standalone VGM piano-roll visualizer.
## This Control is independent of the oscilloscope and does not use AudioEffectCapture.
## Assign a VGMStream to the sibling AudioStreamPlayer's Stream property.

const NOTE_PARSER = preload("res://VGMNoteEventParser.gd")

@export var player_path: NodePath
@export_range(24, 60, 1) var first_midi_note := 36
@export_range(60, 108, 1) var last_midi_note := 96
@export_range(60.0, 900.0, 10.0) var fall_speed := 260.0
@export_range(50.0, 180.0, 1.0) var keyboard_height := 88.0
@export var show_note_names := true
@export var show_channel_controls := true

const CHANNEL_COLORS: Array[Color] = [
    Color("#ff6262"), Color("#ffad42"), Color("#ffe45e"),
    Color("#70df83"), Color("#55c7ff"), Color("#b68aff"),
    Color("#ff83c8"), Color("#6fe4d1"), Color("#a9a6ff"),
    Color("#dddddd")
]
const CHANNEL_NAMES: Array[String] = [
    "FM 1", "FM 2", "FM 3", "FM 4", "FM 5", "FM 6",
    "PSG 1", "PSG 2", "PSG 3", "PSG NOISE"
]

var _player: AudioStreamPlayer
var _parser: VGMNoteEventParser
var _playback: Object
var _clock := 0.0
var _active: Dictionary = {}
var _notes: Array[Dictionary] = []
var _key_lights: Dictionary = {}
var _status := "Waiting for VGM playback"
var _lane_enabled: Array[bool] = []
var _lane_devices: Array[int] = []
var _lane_channels: Array[int] = []
var _channel_grid: GridContainer
var _stream: Resource


func _ready() -> void:
    _parser = NOTE_PARSER.new()
    _lane_enabled.resize(10)
    _lane_devices.resize(10)
    _lane_channels.resize(10)
    for i in range(10):
        _lane_enabled[i] = true
        _lane_devices[i] = -1
        _lane_channels[i] = -1
    _create_channel_controls()
    _player = _find_vgm_player()
    if _player != null:
        _connect_player_finished()
    else:
        _status = "Searching for a playing VGM AudioStreamPlayer..."
    set_process(true)
    queue_redraw()


func _create_channel_controls() -> void:
    if not show_channel_controls:
        return
    _channel_grid = GridContainer.new()
    _channel_grid.columns = 5
    _channel_grid.position = Vector2(8, 26)
    _channel_grid.add_theme_constant_override("h_separation", 5)
    _channel_grid.add_theme_constant_override("v_separation", 2)
    add_child(_channel_grid)

    for lane in range(10):
        var toggle := CheckButton.new()
        toggle.text = CHANNEL_NAMES[lane]
        toggle.button_pressed = true
        toggle.focus_mode = Control.FOCUS_NONE
        toggle.add_theme_font_size_override("font_size", 11)
        toggle.toggled.connect(_on_channel_toggled.bind(lane))
        _channel_grid.add_child(toggle)


func _refresh_channel_mapping() -> void:
    if _player == null:
        return
    var song := _player.stream
    if song == null or not song.has_method("get_device_count"):
        return
    if song == _stream:
        return
    _stream = song

    for lane in range(10):
        _lane_devices[lane] = -1
        _lane_channels[lane] = -1

    for device in range(int(song.call("get_device_count"))):
        var chip_name := str(song.call("get_device_name", device)).to_upper()
        var base_lane := -1
        if chip_name.contains("YM2612") or chip_name.contains("YM3438"):
            base_lane = 0
        elif chip_name.contains("SN764") or chip_name.contains("PSG") or chip_name.contains("76496"):
            base_lane = 6

        # Some libvgm builds report the PSG under a less specific device name.
        # For a Genesis VGM, use the non-YM device as the PSG fallback.
        if base_lane < 0:
            var is_ym_device := false
            for other_device in range(int(song.call("get_device_count"))):
                var other_name := str(song.call("get_device_name", other_device)).to_upper()
                if other_name.contains("YM2612") or other_name.contains("YM3438"):
                    is_ym_device = true
                    break
            if not is_ym_device and int(song.call("get_device_count")) == 1:
                base_lane = 6

        if base_lane < 0:
            continue

        # Genesis exposes six YM channels or four PSG channels
        # (three tone generators plus noise).
        var channel_count := 6 if base_lane == 0 else 4
        for channel in range(channel_count):
            var lane := base_lane + channel
            _lane_devices[lane] = device
            _lane_channels[lane] = channel

    if _channel_grid != null:
        for lane in range(10):
            var toggle := _channel_grid.get_child(lane) as CheckButton
            toggle.disabled = _lane_devices[lane] < 0


func _on_channel_toggled(enabled: bool, lane: int) -> void:
    _lane_enabled[lane] = enabled
    var device := _lane_devices[lane]
    var channel := _lane_channels[lane]
    if device >= 0 and channel >= 0 and _player != null:
        var parameter := "parameters/chip_%d_muted_channels" % device
        var mask := int(_player.get(parameter))
        var bit := 1 << channel
        if enabled:
            mask &= ~bit
        else:
            mask |= bit
        _player.set(parameter, mask)

    if not enabled:
        # Erase after collecting IDs so dictionary iteration stays stable.
        var ids_to_close: Array = []
        for id in _active.keys():
            var note: Dictionary = _active[id]
            if int(note.lane) == lane:
                note.end = _clock
                ids_to_close.append(id)
        for id in ids_to_close:
            _active.erase(id)
    queue_redraw()


func _find_vgm_player() -> AudioStreamPlayer:
    # A manually entered NodePath is optional. No Inspector drag-and-drop is needed.
    if not player_path.is_empty():
        var assigned := get_node_or_null(player_path) as AudioStreamPlayer
        if assigned != null:
            return assigned

    # Search the running scene for an AudioStreamPlayer whose playback exposes
    # gd_libvgm's register-write polling method. Ignore ordinary audio players.
    var players := get_tree().root.find_children("*", "AudioStreamPlayer", true, false)
    for candidate in players:
        var audio_player := candidate as AudioStreamPlayer
        if audio_player == null or not audio_player.playing:
            continue
        if not audio_player.has_stream_playback():
            continue
        var playback := audio_player.get_stream_playback()
        if playback != null and playback.has_method("poll_register_writes"):
            return audio_player
    return null


func _connect_player_finished() -> void:
    if _player != null and not _player.finished.is_connected(_on_player_finished):
        _player.finished.connect(_on_player_finished)


func _on_player_finished() -> void:
    _active.clear()
    _key_lights.clear()
    _playback = null
    _status = "Playback finished"
    queue_redraw()


func _process(delta: float) -> void:
    if _player == null or not is_instance_valid(_player):
        _player = _find_vgm_player()
        if _player != null:
            _connect_player_finished()
        else:
            _status = "Searching for a playing VGM AudioStreamPlayer..."
            queue_redraw()
            return

    if not _player.playing or not _player.has_stream_playback():
        _status = "Waiting for VGM playback"
        queue_redraw()
        return

    var current_playback: Object = _player.get_stream_playback()
    if current_playback == null or not current_playback.has_method("poll_register_writes"):
        _status = "Playback has no register-write polling API"
        return

    if current_playback != _playback:
        _playback = current_playback
        _parser.begin_live_decode(int(AudioServer.get_mix_rate()))
        _clock = 0.0
        _active.clear()
        _notes.clear()
        _key_lights.clear()

    _clock += delta
    _refresh_channel_mapping()
    var writes: Array = _playback.call("poll_register_writes")
    if not writes.is_empty():
        var events: Array[Dictionary] = _parser.decode_live_register_writes(writes)
        for event in events:
            _consume_event(event)

    _rebuild_key_lights()
    _trim_old_notes()
    _status = "LIVE  |  %d visible notes" % _notes.size()
    queue_redraw()


func _consume_event(event: Dictionary) -> void:
    var chip := str(event.get("chip", ""))
    var channel := int(event.get("channel", -1))
    var lane := channel if chip == "YM2612" else channel + 6
    if chip not in ["YM2612", "SN76489"] or lane < 0 or lane >= 10:
        return

    var midi := int(event.get("midi_note", -1))
    var kind := str(event.get("type", ""))
    var id := "%s:%d:%d" % [
        chip, int(event.get("instance", 0)), channel
    ]
    if not _lane_enabled[lane]:
        if _active.has(id):
            var muted_note: Dictionary = _active[id]
            muted_note.end = _clock
            _active.erase(id)
        return

    if kind == "note_on":
        if midi < first_midi_note or midi > last_midi_note:
            return
        var note := {
            "midi": midi,
            "lane": lane,
            "start": _clock,
            "end": -1.0
        }
        _notes.append(note)
        _active[id] = note
    elif kind == "pitch_change":
        if midi < first_midi_note or midi > last_midi_note:
            return

        # PSG tone channels can receive their volume-enable write before their
        # frequency is initialized. In that case the parser's first event is a
        # pitch_change rather than note_on. Start a visible note in that case.
        if not _active.has(id):
            _notes.append({
                "midi": midi,
                "lane": lane,
                "start": _clock,
                "end": -1.0
            })
            _active[id] = _notes.back()
        else:
            var old_note: Dictionary = _active[id]
            if midi != int(old_note.midi):
                old_note.end = _clock
                _notes.append({
                    "midi": midi,
                    "lane": lane,
                    "start": _clock,
                    "end": -1.0
                })
                _active[id] = _notes.back()
    elif kind == "note_off":
        if _active.has(id):
            var old_note: Dictionary = _active[id]
            old_note.end = _clock
            _active.erase(id)


func _rebuild_key_lights() -> void:
    _key_lights.clear()
    for id in _active:
        var note: Dictionary = _active[id]
        _key_lights[int(note.midi)] = int(note.lane)


func _trim_old_notes() -> void:
    var visible_seconds := maxf((size.y - keyboard_height) / maxf(fall_speed, 1.0), 0.1)
    for i in range(_notes.size() - 1, -1, -1):
        var note: Dictionary = _notes[i]
        if _clock - float(note.start) > visible_seconds + 2.0:
            _notes.remove_at(i)


func _draw() -> void:
    var roll_bottom := size.y - keyboard_height
    if size.x <= 0.0 or roll_bottom <= 0.0:
        return

    draw_rect(Rect2(Vector2.ZERO, size), Color("#10131e"))
    draw_string(ThemeDB.fallback_font, Vector2(10, 17), "VGM PIANO ROLL  |  " + _status,
        HORIZONTAL_ALIGNMENT_LEFT, size.x - 20, 12, Color("#e7edff"))

    _draw_roll(roll_bottom)
    _draw_keyboard(roll_bottom)


func _draw_roll(roll_bottom: float) -> void:
    var white_count := 0
    for midi in range(first_midi_note, last_midi_note + 1):
        if not _is_black(midi):
            white_count += 1
    var white_width := size.x / float(maxi(white_count, 1))

    # Draw the roll's vertical guides at the same white-key boundaries used
    # by the keyboard below. This keeps every note column registered to a key.
    var white_index := 0
    for midi in range(first_midi_note, last_midi_note + 1):
        if _is_black(midi):
            continue
        var x := float(white_index) * white_width
        var line_color := Color("#444b60") if midi % 12 == 0 else Color("#252b3a")
        draw_line(Vector2(x, 22), Vector2(x, roll_bottom), line_color, 1.0)
        white_index += 1
    draw_line(Vector2(size.x, 22), Vector2(size.x, roll_bottom), Color("#252b3a"), 1.0)

    for note in _notes:
        var midi := int(note.midi)
        var lane := int(note.lane)
        if midi < first_midi_note or midi > last_midi_note or not _lane_enabled[lane]:
            continue
        var age := _clock - float(note.start)
        var duration := _clock - float(note.start)
        if float(note.end) >= 0.0:
            duration = float(note.end) - float(note.start)
        var height := maxf(duration * fall_speed, 9.0)
        var y := 22.0 + age * fall_speed
        var key_bounds := _get_key_x_bounds(midi, white_width)
        var rect := Rect2(
            Vector2(key_bounds.x + 1.0, y - height),
            Vector2(maxf(key_bounds.y - 2.0, 1.0), height)
        )
        if rect.end.y < 22.0 or rect.position.y > roll_bottom:
            continue
        draw_rect(rect, CHANNEL_COLORS[lane])
        draw_rect(rect, CHANNEL_COLORS[lane].lightened(0.25), false, 1.0)


func _get_key_x_bounds(midi: int, white_width: float) -> Vector2:
    var preceding_white := 0
    for key in range(first_midi_note, midi):
        if not _is_black(key):
            preceding_white += 1

    if _is_black(midi):
        var black_width := white_width * 0.62
        return Vector2(preceding_white * white_width - black_width * 0.5, black_width)

    return Vector2(preceding_white * white_width, white_width)


func _draw_keyboard(roll_bottom: float) -> void:
    var white_count := 0
    for midi in range(first_midi_note, last_midi_note + 1):
        if not _is_black(midi):
            white_count += 1
    var white_width := size.x / float(maxi(white_count, 1))
    var white_index := 0

    for midi in range(first_midi_note, last_midi_note + 1):
        if _is_black(midi):
            continue
        var rect := Rect2(Vector2(white_index * white_width, roll_bottom),
            Vector2(white_width, keyboard_height))
        var color := Color("#f2f2ed")
        if _key_lights.has(midi):
            color = CHANNEL_COLORS[int(_key_lights[midi])]
        draw_rect(rect, color)
        draw_rect(rect, Color("#20232b"), false, 1.0)
        if show_note_names and midi % 12 == 0:
            draw_string(ThemeDB.fallback_font,
                Vector2(rect.position.x + 3, size.y - 5),
                _note_name(midi), HORIZONTAL_ALIGNMENT_LEFT,
                white_width - 4, 9, Color("#33343a"))
        white_index += 1

    for midi in range(first_midi_note, last_midi_note + 1):
        if not _is_black(midi):
            continue
        var preceding_white := 0
        for previous in range(first_midi_note, midi):
            if not _is_black(previous):
                preceding_white += 1
        var black_width := white_width * 0.62
        var rect := Rect2(
            Vector2(preceding_white * white_width - black_width * 0.5, roll_bottom),
            Vector2(black_width, keyboard_height * 0.62)
        )
        var color := Color("#171923")
        if _key_lights.has(midi):
            color = CHANNEL_COLORS[int(_key_lights[midi])]
        draw_rect(rect, color)
        draw_rect(rect, Color.BLACK, false, 1.0)


func _is_black(midi: int) -> bool:
    return midi % 12 in [1, 3, 6, 8, 10]


func _note_name(midi: int) -> String:
    const NAMES := ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    return "%s%d" % [NAMES[posmod(midi, 12)], floori(float(midi) / 12.0) - 1]


func reset_visualizer() -> void:
    _clock = 0.0
    _active.clear()
    _notes.clear()
    _key_lights.clear()
    if _parser != null:
        _parser.begin_live_decode(int(AudioServer.get_mix_rate()))
    queue_redraw()
