extends Node
class_name GenesisVisualizerController

## Attach this to a node with an AudioStreamPlayer child and a
## GenesisRegisterVisualizer child. Assign the VGMStream to the player.
@export var player_path: NodePath = ^"AudioStreamPlayer"
@export var visualizer_path: NodePath = ^"GenesisRegisterVisualizer"

const PARSER_SCRIPT := preload("res://scripts/VGMNoteEventParser.gd")

var _player: AudioStreamPlayer
var _visualizer: GenesisRegisterVisualizer
var _parser: RefCounted
var _playback_instance: Object

func _ready() -> void:
	_player = get_node_or_null(player_path) as AudioStreamPlayer
	_visualizer = get_node_or_null(visualizer_path) as GenesisRegisterVisualizer
	if _player == null:
		push_error("GenesisVisualizerController: AudioStreamPlayer path is invalid.")
		set_process(false)
		return
	if _visualizer == null:
		push_error("GenesisVisualizerController: GenesisRegisterVisualizer path is invalid.")
		set_process(false)
		return
	_parser = PARSER_SCRIPT.new()
	_player.playing.connect(_on_player_started)
	_player.finished.connect(_on_player_finished)
	if _player.playing:
		_on_player_started()

func _on_player_started() -> void:
	_playback_instance = null
	_visualizer.clear()
	var mix_rate := int(AudioServer.get_mix_rate())
	_parser.begin_live_decode(mix_rate)

func _on_player_finished() -> void:
	_playback_instance = null
	_visualizer.clear()

func _process(_delta: float) -> void:
	if _player == null or not _player.playing:
		return
	if not _player.has_stream_playback():
		return
	var playback := _player.get_stream_playback()
	if playback == null or not playback.has_method("poll_register_writes"):
		return
	# A new playback object means the song was restarted or replaced.
	if playback != _playback_instance:
		_playback_instance = playback
		_parser.begin_live_decode(int(AudioServer.get_mix_rate()))
		_visualizer.clear()
	var writes: Array = playback.poll_register_writes()
	if writes.is_empty():
		return
	var decoded: Array[Dictionary] = _parser.decode_live_register_writes(writes)
	_visualizer.consume_events(decoded)
