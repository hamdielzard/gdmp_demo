extends Control

var landmarks = []
var visibility = []
var preview_rect = Rect2(0, 0, 0, 0)
var connections = [
	[0, 1], [1, 2], [2, 3], [3, 7],
	[0, 4], [4, 5], [5, 6], [6, 8],
	[9, 10],
	[11, 12],
	[11, 13], [13, 15], [15, 17], [15, 19], [15, 21], [17, 19],
	[12, 14], [14, 16], [16, 18], [16, 20], [16, 22], [18, 20],
	[11, 23], [12, 24], [23, 24],
	[23, 25], [25, 27], [27, 29], [29, 31],
	[24, 26], [26, 28], [28, 30], [30, 32]
]
var min_visibility := 0.25

func update_landmarks(new_landmarks: Array, new_preview_rect: Rect2, new_visibility: Array) -> void:
	landmarks = new_landmarks
	preview_rect = new_preview_rect
	visibility = new_visibility
	queue_redraw()


func _is_visible(index: int) -> bool:
	if index < 0 or index >= visibility.size():
		return true
	return float(visibility[index]) >= min_visibility

func _draw() -> void:
	if landmarks.is_empty():
		return
	
	if preview_rect.size.x <= 0.0 or preview_rect.size.y <= 0.0:
		return
	
	for i in range(landmarks.size()):
		if not _is_visible(i):
			continue
		var pos = landmarks[i]
		var x = preview_rect.position.x + pos.x * preview_rect.size.x
		var y = preview_rect.position.y + pos.y * preview_rect.size.y
		draw_circle(Vector2(x, y), 7.0, Color.RED)
	
	for conn in connections:
		if conn[0] < landmarks.size() and conn[1] < landmarks.size():
			if not _is_visible(conn[0]) or not _is_visible(conn[1]):
				continue
			var ax = preview_rect.position.x + landmarks[conn[0]].x * preview_rect.size.x
			var ay = preview_rect.position.y + landmarks[conn[0]].y * preview_rect.size.y
			var bx = preview_rect.position.x + landmarks[conn[1]].x * preview_rect.size.x
			var by = preview_rect.position.y + landmarks[conn[1]].y * preview_rect.size.y
			draw_line(Vector2(ax, ay), Vector2(bx, by), Color.YELLOW, 2.5)
