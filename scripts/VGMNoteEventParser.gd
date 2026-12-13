extends RefCounted
class_name VGMNoteEventParser

## Decodes note-related register activity from VGM/VGZ streams.
## File timestamps use the VGM 44,100 Hz sample clock.
## Live timestamps use the sample rate supplied to begin_live_decode().
## Supports YM2612 (FM1-FM6) and SN76489 (PSG tone 1-3 + noise).

signal event_found(event: Dictionary)
signal parsing_finished(events: Array)

const VGM_RATE: int = 44100
const CHIP_SN76489: String = "SN76489"
const CHIP_YM2612: String = "YM2612"
const DEFAULT_YM_CLOCK: int = 7670454
const DEFAULT_SN_CLOCK: int = 3579545

# YM2612 operator register offsets are encoded in hardware order 1, 3, 2, 4.
const YM_OPERATOR_MAP: Array[int] = [0, 2, 1, 3]

var events: Array[Dictionary] = []
var _ym_state: Dictionary = {}
var _sn_state: Dictionary = {}
var _time_scale: float = 1.0 / float(VGM_RATE)
var _live_ym_clock: int = DEFAULT_YM_CLOCK
var _live_sn_clock: int = DEFAULT_SN_CLOCK

func parse_file(path: String) -> Array[Dictionary]:
	if not FileAccess.file_exists(path):
		push_error("VGMNoteEventParser: File not found: " + path)
		return []
	return parse_bytes(FileAccess.get_file_as_bytes(path))

func parse_bytes(input: PackedByteArray) -> Array[Dictionary]:
	_reset()
	_time_scale = 1.0 / float(VGM_RATE)

	var data := input
	if data.size() >= 2 and data[0] == 0x1f and data[1] == 0x8b:
		data = data.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)

	if data.size() < 0x40 or data.slice(0, 4).get_string_from_ascii() != "Vgm ":
		push_error("VGMNoteEventParser: Invalid or unsupported VGM/VGZ data.")
		return []

	var version := _u32(data, 0x08)
	var data_offset := 0x40
	if version >= 0x150:
		var relative := _u32(data, 0x34)
		if relative != 0:
			data_offset = 0x34 + relative
	if data_offset < 0x40 or data_offset >= data.size():
		push_error("VGMNoteEventParser: Invalid VGM command-data offset.")
		return []

	var sn_clock := _u32(data, 0x0c) & 0x3fffffff
	var ym_clock := _u32(data, 0x2c) & 0x3fffffff
	var sample_position := 0
	var pos := data_offset

	while pos < data.size():
		var command: int = data[pos]
		if command == 0x66:
			break

		if command == 0x61:
			if pos + 2 >= data.size():
				break
			sample_position += data[pos + 1] | (data[pos + 2] << 8)
			pos += 3
			continue
		if command == 0x62:
			sample_position += 735
			pos += 1
			continue
		if command == 0x63:
			sample_position += 882
			pos += 1
			continue
		if command >= 0x70 and command <= 0x7f:
			sample_position += (command & 0x0f) + 1
			pos += 1
			continue
		if command >= 0x80 and command <= 0x8f:
			# DAC data advances playback time but is not an FM note.
			sample_position += command & 0x0f
			pos += 1
			continue
		if command == 0x67:
			if pos + 6 >= data.size():
				break
			var block_size := _u32(data, pos + 3) & 0x7fffffff
			pos += 7 + block_size
			continue
		if command == 0x68:
			pos += 12
			continue

		var length := _command_length(command)
		if length <= 0 or pos + length > data.size():
			push_warning("VGMNoteEventParser: Stopped at unsupported/truncated command 0x%02X." % command)
			break

		match command:
			0x50:
				_decode_sn_write(0, data[pos + 1], sample_position, sn_clock)
			0x30:
				_decode_sn_write(1, data[pos + 1], sample_position, sn_clock)
			0x52, 0x53:
				_decode_ym_write(0, command - 0x52, data[pos + 1], data[pos + 2], sample_position, ym_clock)
			0xa2, 0xa3:
				_decode_ym_write(1, command - 0xa2, data[pos + 1], data[pos + 2], sample_position, ym_clock)
		pos += length

	_sort_events()
	parsing_finished.emit(events)
	return events

## Starts a fresh live decode. Call once at playback start/restart, not every frame.
func begin_live_decode(playback_sample_rate: int = VGM_RATE, ym_clock: int = DEFAULT_YM_CLOCK, sn_clock: int = DEFAULT_SN_CLOCK) -> void:
	_reset()
	_time_scale = 1.0 / float(maxi(playback_sample_rate, 1))
	_live_ym_clock = maxi(ym_clock, 0)
	_live_sn_clock = maxi(sn_clock, 0)

## Decodes dictionaries from VGMStreamPlayback.poll_register_writes().
## Expected keys: sample, chip_type, chip_id, port, register, data.
## Decoder register state is retained between calls.
func decode_live_register_writes(raw_writes: Array) -> Array[Dictionary]:
	events.clear()
	for raw_event in raw_writes:
		if typeof(raw_event) != TYPE_DICTIONARY:
			continue
		var sample := int(raw_event.get("sample", 0))
		var chip_type := int(raw_event.get("chip_type", -1))
		var instance := int(raw_event.get("chip_id", 0))
		var port := int(raw_event.get("port", 0))
		var register := int(raw_event.get("register", 0))
		var value := int(raw_event.get("data", 0))
		if chip_type == 0:
			_decode_sn_write(instance, value, sample, _live_sn_clock)
		elif chip_type == 2:
			_decode_ym_write(instance, port, register, value, sample, _live_ym_clock)

	_sort_events()
	parsing_finished.emit(events)
	return events

func get_events() -> Array[Dictionary]:
	return events

func _sort_events() -> void:
	events.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return int(a.sample) < int(b.sample)
	)

func _reset() -> void:
	events.clear()
	_ym_state.clear()
	_sn_state.clear()

func _ensure_ym_state(instance: int) -> Dictionary:
	if not _ym_state.has(instance):
		_ym_state[instance] = {
			"fnum": PackedInt32Array([0, 0, 0, 0, 0, 0]),
			"block": PackedInt32Array([0, 0, 0, 0, 0, 0]),
			"key_mask": PackedInt32Array([0, 0, 0, 0, 0, 0]),
			"total_level": {},
			"special_fnum": PackedInt32Array([0, 0, 0]),
			"special_block": PackedInt32Array([0, 0, 0]),
			"channel3_mode": false
		}
	return _ym_state[instance]

func _ensure_sn_state(instance: int) -> Dictionary:
	if not _sn_state.has(instance):
		_sn_state[instance] = {
			"latch": 0,
			"period": PackedInt32Array([0, 0, 0]),
			"volume": PackedInt32Array([15, 15, 15, 15]),
			"noise": 0
		}
	return _sn_state[instance]

func _push_event(kind: String, chip: String, instance: int, channel: int, sample: int, extra: Dictionary = {}) -> void:
	var item: Dictionary = {
		"type": kind,
		"chip": chip,
		"instance": instance,
		"channel": channel,
		"sample": sample,
		"time": float(sample) * _time_scale
	}
	for key in extra:
		item[key] = extra[key]
	events.append(item)
	event_found.emit(item)

func _decode_ym_write(instance: int, port: int, register: int, value: int, sample: int, clock: int) -> void:
	if port < 0 or port > 1:
		return
	var state := _ensure_ym_state(instance)

	if register == 0x27 and port == 0:
		var was_special: bool = state.channel3_mode
		state.channel3_mode = (value & 0x40) != 0
		if was_special != state.channel3_mode:
			_push_event("channel3_mode_change", CHIP_YM2612, instance, 2, sample, {"special_mode": state.channel3_mode})
		return

	if register == 0x28 and port == 0:
		var channel := (value & 0x03) + (3 if (value & 0x04) != 0 else 0)
		if channel >= 6:
			return
		var new_mask := (value >> 4) & 0x0f
		var old_mask: int = state.key_mask[channel]
		state.key_mask[channel] = new_mask
		var note_data := _ym_note_data(state, channel, clock)
		if old_mask == 0 and new_mask != 0:
			_push_event("note_on", CHIP_YM2612, instance, channel, sample, note_data)
		elif old_mask != 0 and new_mask == 0:
			_push_event("note_off", CHIP_YM2612, instance, channel, sample, note_data)
		for encoded_operator in range(4):
			var bit := 1 << encoded_operator
			var was_on := (old_mask & bit) != 0
			var is_on := (new_mask & bit) != 0
			if was_on != is_on:
				var operator_index: int = YM_OPERATOR_MAP[encoded_operator]
				_push_event("operator_on" if is_on else "operator_off", CHIP_YM2612, instance, channel, sample, {
					"operator": operator_index,
					"operator_bit": encoded_operator,
					"frequency": note_data.frequency,
					"midi_note": note_data.midi_note
				})
		return

	# Normal six-channel frequency registers.
	if register >= 0xa0 and register <= 0xa2:
		var channel := register - 0xa0 + port * 3
		state.fnum[channel] = (state.fnum[channel] & 0x700) | value
		_emit_ym_pitch_if_keyed(instance, channel, sample, state, clock)
		return
	if register >= 0xa4 and register <= 0xa6:
		var channel := register - 0xa4 + port * 3
		state.fnum[channel] = (state.fnum[channel] & 0x0ff) | ((value & 0x07) << 8)
		state.block[channel] = (value >> 3) & 0x07
		_emit_ym_pitch_if_keyed(instance, channel, sample, state, clock)
		return

	# Channel 3 special-mode frequency registers: A8-AA / AC-AE on port 0.
	if port == 0 and register >= 0xa8 and register <= 0xaa:
		var slot := register - 0xa8
		state.special_fnum[slot] = (state.special_fnum[slot] & 0x700) | value
		_emit_channel3_pitch(instance, sample, state, clock, slot)
		return
	if port == 0 and register >= 0xac and register <= 0xae:
		var slot := register - 0xac
		state.special_fnum[slot] = (state.special_fnum[slot] & 0x0ff) | ((value & 0x07) << 8)
		state.special_block[slot] = (value >> 3) & 0x07
		_emit_channel3_pitch(instance, sample, state, clock, slot)
		return

	# Total-level writes: expose per-operator attenuation for active FM channels.
	if register >= 0x40 and register <= 0x4f:
		var channel := (register & 0x03) + port * 3
		var encoded_operator := (register >> 2) & 0x03
		var operator_index: int = YM_OPERATOR_MAP[encoded_operator]
		var key := "%d:%d" % [channel, operator_index]
		var old_level := int(state.total_level.get(key, -1))
		var new_level := value & 0x7f
		state.total_level[key] = new_level
		if old_level != new_level and state.key_mask[channel] != 0:
			_push_event("operator_level_change", CHIP_YM2612, instance, channel, sample, {
				"operator": operator_index,
				"total_level": new_level,
				"attenuation": new_level
			})

func _emit_ym_pitch_if_keyed(instance: int, channel: int, sample: int, state: Dictionary, clock: int) -> void:
	if state.key_mask[channel] == 0:
		return
	_push_event("pitch_change", CHIP_YM2612, instance, channel, sample, _ym_note_data(state, channel, clock))

func _emit_channel3_pitch(instance: int, sample: int, state: Dictionary, clock: int, slot: int) -> void:
	if not state.channel3_mode or state.key_mask[2] == 0:
		return
	var fnum: int = state.special_fnum[slot]
	var block: int = state.special_block[slot]
	var note_data := _frequency_data(fnum, block, clock)
	note_data["operator"] = slot
	note_data["special_mode"] = true
	_push_event("pitch_change", CHIP_YM2612, instance, 2, sample, note_data)

func _ym_note_data(state: Dictionary, channel: int, clock: int) -> Dictionary:
	if channel == 2 and state.channel3_mode:
		var slots: Array[Dictionary] = []
		for slot in range(3):
			slots.append(_frequency_data(state.special_fnum[slot], state.special_block[slot], clock))
		var base := _frequency_data(state.fnum[channel], state.block[channel], clock)
		base["special_mode"] = true
		base["slot_frequencies"] = slots
		return base
	var result := _frequency_data(state.fnum[channel], state.block[channel], clock)
	result["operator_mask"] = state.key_mask[channel]
	return result

func _frequency_data(fnum: int, block: int, clock: int) -> Dictionary:
	var frequency := 0.0
	# YM2612: f = master_clock * fnum * 2^(block-1) / (144 * 2^20).
	if clock > 0 and fnum > 0:
		frequency = float(clock) * float(fnum) * pow(2.0, float(block - 1)) / (144.0 * 1048576.0)
	var midi := -1
	if frequency > 0.0:
		midi = int(round(69.0 + 12.0 * log(frequency / 440.0) / log(2.0)))
	return {"frequency": frequency, "midi_note": midi, "f_number": fnum, "block": block}

func _decode_sn_write(instance: int, value: int, sample: int, clock: int) -> void:
	var state := _ensure_sn_state(instance)
	var register: int
	if (value & 0x80) != 0:
		register = (value >> 4) & 0x07
		state.latch = register
	else:
		register = int(state.latch)

	var channel := register >> 1
	var is_volume := (register & 1) != 0

	if is_volume:
		var attenuation := value & 0x0f
		var old_attenuation: int = state.volume[channel]
		state.volume[channel] = attenuation
		if old_attenuation == 15 and attenuation < 15:
			_push_event("noise_on" if channel == 3 else "note_on", CHIP_SN76489, instance, channel, sample, _sn_note_data(state, channel, clock))
		elif old_attenuation < 15 and attenuation == 15:
			_push_event("noise_off" if channel == 3 else "note_off", CHIP_SN76489, instance, channel, sample, _sn_note_data(state, channel, clock))
		elif old_attenuation != attenuation and attenuation < 15:
			_push_event("volume_change", CHIP_SN76489, instance, channel, sample, {
				"attenuation": attenuation,
				"linear_level": pow(10.0, -2.0 * float(attenuation) / 20.0)
			})
		return

	if register == 6:
		var old_noise: int = state.noise
		state.noise = value & 0x07
		if old_noise != state.noise:
			_push_event("noise_mode_change", CHIP_SN76489, instance, 3, sample, {
				"noise_control": state.noise,
				"white_noise": (state.noise & 0x04) != 0,
				"noise_rate": state.noise & 0x03
			})
		return

	if channel < 3:
		if (value & 0x80) != 0:
			state.period[channel] = (state.period[channel] & 0x3f0) | (value & 0x0f)
		else:
			state.period[channel] = (state.period[channel] & 0x00f) | ((value & 0x3f) << 4)
		if state.volume[channel] < 15:
			_push_event("pitch_change", CHIP_SN76489, instance, channel, sample, _sn_note_data(state, channel, clock))

func _sn_note_data(state: Dictionary, channel: int, clock: int) -> Dictionary:
	var period := 0
	var frequency := 0.0
	var noise_control := int(state.noise)
	if channel < 3:
		period = int(state.period[channel])
		if clock > 0 and period > 0:
			frequency = float(clock) / (32.0 * float(period))
	elif clock > 0:
		var noise_rate := noise_control & 0x03
		if noise_rate == 3:
			var tone2_period := int(state.period[2])
			if tone2_period > 0:
				frequency = float(clock) / (32.0 * float(tone2_period))
		else:
			frequency = float(clock) / float(512 << noise_rate)

	var midi := -1
	if frequency > 0.0:
		midi = int(round(69.0 + 12.0 * log(frequency / 440.0) / log(2.0)))
	return {
		"frequency": frequency,
		"midi_note": midi,
		"period": period,
		"attenuation": int(state.volume[channel]),
		"noise_control": noise_control,
		"white_noise": (noise_control & 0x04) != 0
	}

func _command_length(command: int) -> int:
	if command == 0x30 or command == 0x31 or command == 0x3f or command == 0x4f or command == 0x50:
		return 2
	if command >= 0x51 and command <= 0x5f:
		return 3
	if command >= 0xa0 and command <= 0xbf:
		return 3
	if command >= 0xc0 and command <= 0xc8:
		return 4
	if command == 0xc9:
		return 4
	if command >= 0xd0 and command <= 0xd6:
		return 4
	if command == 0xe0 or command == 0xe1:
		return 5
	if command == 0x90 or command == 0x91:
		return 5
	if command == 0x92:
		return 6
	if command == 0x93:
		return 11
	if command == 0x94:
		return 2
	if command == 0x95:
		return 5
	if command >= 0x40 and command <= 0x4e:
		return 3
	if command == 0x32:
		return 2
	if command == 0x64:
		return 4
	if command >= 0x30 and command <= 0x3f:
		return 2
	if command >= 0x70 and command <= 0x8f:
		return 1
	if command == 0x00 or command == 0x66 or command == 0x62 or command == 0x63:
		return 1
	if command == 0x61 or command == 0x67 or command == 0x68:
		return 0
	return 0

func _u32(data: PackedByteArray, offset: int) -> int:
	if offset < 0 or offset + 3 >= data.size():
		return 0
	return data[offset] | (data[offset + 1] << 8) | (data[offset + 2] << 16) | (data[offset + 3] << 24)
