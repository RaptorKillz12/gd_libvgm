extends RefCounted
class_name VGMNoteEventParser

## Extracts note and pitch events directly from VGM/VGZ command data.
## Timestamps are in the VGM 44,100 Hz sample clock, not wall-clock time.
## Supports YM2612 and SN76489/96. PSG note gates are inferred from attenuation writes.

signal event_found(event: Dictionary)
signal parsing_finished(events: Array)

const VGM_RATE: int = 44100
const CHIP_SN76489: String = "SN76489"
const CHIP_YM2612: String = "YM2612"

var events: Array[Dictionary] = []
var _ym_state: Dictionary = {}
var _sn_state: Dictionary = {}
var _time_scale: float = 1.0 / float(VGM_RATE)
var _live_ym_clock: int = 7670454
var _live_sn_clock: int = 3579545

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
	var sample_position: int = 0
	var pos: int = data_offset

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
			# YM2612 DAC stream command; it is not a melodic FM note.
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

	events.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return int(a.sample) < int(b.sample)
	)
	parsing_finished.emit(events)
	return events

## Starts a new live decode session. Call once when a VGM playback starts or restarts.
## The native playback event sample counter uses the active output sample rate.
func begin_live_decode(playback_sample_rate: int = 44100, ym_clock: int = 7670454, sn_clock: int = 3579545) -> void:
	_reset()
	_time_scale = 1.0 / float(maxi(playback_sample_rate, 1))
	_live_ym_clock = maxi(ym_clock, 0)
	_live_sn_clock = maxi(sn_clock, 0)

## Decodes raw dictionaries returned by VGMStreamPlayback.poll_register_writes().
## Decoder chip state is retained between calls, so call begin_live_decode() only once per playback.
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
	events.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return int(a.sample) < int(b.sample)
	)
	parsing_finished.emit(events)
	return events

func get_events() -> Array[Dictionary]:
	return events

func _reset() -> void:
	events.clear()
	_ym_state.clear()
	_sn_state.clear()
	for chip in range(2):
		_ym_state[chip] = {
			"fnum": PackedInt32Array([0, 0, 0, 0, 0, 0]),
			"block": PackedInt32Array([0, 0, 0, 0, 0, 0]),
			"key_mask": PackedInt32Array([0, 0, 0, 0, 0, 0])
		}
		_sn_state[chip] = {
			"latch": 0,
			"period": PackedInt32Array([0, 0, 0]),
			"volume": PackedInt32Array([15, 15, 15, 15]),
			"noise": 0
		}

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
	var state: Dictionary = _ym_state[instance]
	if register == 0x28 and port == 0:
		var channel := (value & 0x03) + (3 if (value & 0x04) != 0 else 0)
		if channel >= 6:
			return
		var new_mask := (value >> 4) & 0x0f
		var old_mask: int = state.key_mask[channel]
		state.key_mask[channel] = new_mask
		if old_mask == 0 and new_mask != 0:
			_push_event("note_on", CHIP_YM2612, instance, channel, sample, _ym_note_data(state, channel, clock))
		elif old_mask != 0 and new_mask == 0:
			_push_event("note_off", CHIP_YM2612, instance, channel, sample, _ym_note_data(state, channel, clock))
		else:
			for operator in range(4):
				var was_on := (old_mask & (1 << operator)) != 0
				var is_on := (new_mask & (1 << operator)) != 0
				if was_on != is_on:
					_push_event("operator_on" if is_on else "operator_off", CHIP_YM2612, instance, channel, sample, {"operator": operator})
		return

	if register >= 0xa0 and register <= 0xa2:
		var channel := register - 0xa0 + port * 3
		state.fnum[channel] = (state.fnum[channel] & 0x700) | value
		_emit_ym_pitch_if_keyed(instance, channel, sample, state, clock)
	elif register >= 0xa4 and register <= 0xa6:
		var channel := register - 0xa4 + port * 3
		state.fnum[channel] = (state.fnum[channel] & 0xff) | ((value & 0x07) << 8)
		state.block[channel] = (value >> 3) & 0x07
		_emit_ym_pitch_if_keyed(instance, channel, sample, state, clock)

func _emit_ym_pitch_if_keyed(instance: int, channel: int, sample: int, state: Dictionary, clock: int) -> void:
	if state.key_mask[channel] == 0:
		return
	_push_event("pitch_change", CHIP_YM2612, instance, channel, sample, _ym_note_data(state, channel, clock))

func _ym_note_data(state: Dictionary, channel: int, clock: int) -> Dictionary:
	var fnum: int = state.fnum[channel]
	var block: int = state.block[channel]
	var frequency := 0.0
	if clock > 0 and fnum > 0:
		frequency = float(clock) * float(fnum) / (144.0 * pow(2.0, float(20 - block)))
	var midi := -1
	if frequency > 0.0:
		midi = int(round(69.0 + 12.0 * log(frequency / 440.0) / log(2.0)))
	return {"frequency": frequency, "midi_note": midi, "f_number": fnum, "block": block, "operator_mask": state.key_mask[channel]}

func _decode_sn_write(instance: int, value: int, sample: int, clock: int) -> void:
	var state: Dictionary = _sn_state[instance]
	var register: int
	if (value & 0x80) != 0:
		register = (value >> 4) & 0x07
		state.latch = register
	else:
		register = state.latch

	var channel := register >> 1
	var is_volume := (register & 1) != 0
	if is_volume:
		var attenuation := value & 0x0f
		var old_attenuation: int = state.volume[channel]
		state.volume[channel] = attenuation
		if old_attenuation == 15 and attenuation < 15:
			_push_event("note_on", CHIP_SN76489, instance, channel, sample, _sn_note_data(state, channel, clock))
		elif old_attenuation < 15 and attenuation == 15:
			_push_event("note_off", CHIP_SN76489, instance, channel, sample, _sn_note_data(state, channel, clock))
		elif old_attenuation != attenuation and attenuation < 15:
			_push_event("volume_change", CHIP_SN76489, instance, channel, sample, {"attenuation": attenuation})
	elif register == 6:
		state.noise = value & 0x07
		_push_event("noise_mode_change", CHIP_SN76489, instance, 3, sample, {"noise_control": state.noise})
	else:
		if (value & 0x80) != 0:
			state.period[channel] = (state.period[channel] & 0x3f0) | (value & 0x0f)
		else:
			state.period[channel] = (state.period[channel] & 0x00f) | ((value & 0x3f) << 4)
		if channel < 3 and state.volume[channel] < 15:
			_push_event("pitch_change", CHIP_SN76489, instance, channel, sample, _sn_note_data(state, channel, clock))

func _sn_note_data(state: Dictionary, channel: int, clock: int) -> Dictionary:
	var period := 0
	var frequency := 0.0
	if channel < 3:
		period = state.period[channel]
		if clock > 0 and period > 0:
			frequency = float(clock) / (32.0 * float(period))
	var midi := -1
	if frequency > 0.0:
		midi = int(round(69.0 + 12.0 * log(frequency / 440.0) / log(2.0)))
	return {"frequency": frequency, "midi_note": midi, "period": period, "attenuation": state.volume[channel]}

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
