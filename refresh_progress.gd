@tool
extends Window

signal cancelled

var _label := Label.new()
var _elapsed := Label.new()
var _bar := ProgressBar.new()
var _cancel := Button.new()
var _start := 0


func _init() -> void:
	visible = false
	title = "Pull Requests"
	transient = true
	exclusive = true
	wrap_controls = true
	unresizable = true
	var margin := MarginContainer.new()
	add_child(margin)
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 16)
	var box := VBoxContainer.new()
	margin.add_child(box)
	box.add_theme_constant_override("separation", 10)
	box.add_child(_label)
	box.add_child(_bar)
	_bar.custom_minimum_size = Vector2(360, 18)
	_bar.show_percentage = false
	_bar.indeterminate = true
	var footer := HBoxContainer.new()
	box.add_child(footer)
	footer.add_child(_elapsed)
	_elapsed.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	footer.add_child(_cancel)
	_cancel.text = "取消刷新"
	_cancel.pressed.connect(_request_cancel)
	close_requested.connect(_request_cancel)


func stage(message: String, can_cancel: bool) -> void:
	_label.text = message
	_cancel.visible = can_cancel
	if not visible:
		_start = Time.get_ticks_msec()
		_process(0.0)
		popup_centered()


func _process(_delta: float) -> void:
	_elapsed.text = "已用时 %d 秒" % floori((Time.get_ticks_msec() - _start) / 1000.0)


func _request_cancel() -> void:
	if _cancel.visible:
		cancelled.emit()
