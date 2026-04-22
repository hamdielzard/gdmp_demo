extends Node2D

const NativeCameraScript = preload("res://addons/NativeCameraPlugin/NativeCamera.gd")

@onready var status_label: Label = $UI/StatusLabel
@onready var cam_preview: TextureRect = $CameraPreview
@onready var drawer: Control = $Skeleton/Drawer

var pose_landmarker: MediaPipePoseLandmarker
var pose_ready := false
var last_result: MediaPipePoseLandmarkerResult

var native_camera: Node
var use_native_camera := false

var camera_feed: CameraFeed
var camera_texture: CameraTexture
var y_texture: CameraTexture
var cbcr_texture: CameraTexture

var preview_texture: ImageTexture
var latest_frame: Image
var preview_material: ShaderMaterial
var ycbcr_preview_material: ShaderMaterial
@export var preview_channel_mode := 0
@export var swap_cbcr := false
@export var detection_fps := 10.0
var use_ycbcr_sep_preview := false
var camera_source_info := ""
var requested_separate_output := false
var _detect_accum := 0.0

var _cam_width := 640
var _cam_height := 480
var _cached_landmarks := []
var _cached_visibility := []


func _get_preview_rect(control_size: Vector2, image_size: Vector2) -> Rect2:
	if image_size.x <= 0.0 or image_size.y <= 0.0:
		return Rect2(Vector2.ZERO, control_size)
	var image_aspect = image_size.x / image_size.y
	var control_aspect = control_size.x / control_size.y
	var draw_size = control_size
	if image_aspect > control_aspect:
		draw_size = Vector2(control_size.x, control_size.x / image_aspect)
	else:
		draw_size = Vector2(control_size.y * image_aspect, control_size.y)
	var offset = (control_size - draw_size) * 0.5
	return Rect2(offset, draw_size)


func _ready() -> void:
	cam_preview.set_anchors_preset(Control.PRESET_FULL_RECT)
	drawer.set_anchors_preset(Control.PRESET_FULL_RECT)
	preview_texture = ImageTexture.new()
	cam_preview.texture = preview_texture
	var preview_shader := Shader.new()
	preview_shader.code = "shader_type canvas_item;\nuniform int channel_mode = 0;\nvoid fragment() {\n\tvec4 c = texture(TEXTURE, UV);\n\tif (channel_mode == 1) {\n\t\tCOLOR = vec4(c.b, c.g, c.r, c.a);\n\t} else if (channel_mode == 2) {\n\t\tCOLOR = vec4(c.g, c.b, c.r, c.a);\n\t} else if (channel_mode == 3) {\n\t\tCOLOR = vec4(c.r, c.b, c.g, c.a);\n\t} else if (channel_mode == 4) {\n\t\tCOLOR = vec4(c.b, c.r, c.g, c.a);\n\t} else if (channel_mode == 5) {\n\t\tCOLOR = vec4(c.g, c.r, c.b, c.a);\n\t} else {\n\t\tCOLOR = c;\n\t}\n}\n"
	preview_material = ShaderMaterial.new()
	preview_material.shader = preview_shader
	preview_material.set_shader_parameter("channel_mode", preview_channel_mode)
	cam_preview.material = preview_material

	status_label.text = "Loading pose..."
	_init_pose()
	_init_camera_source()


func _exit_tree() -> void:
	if native_camera != null and native_camera.has_method("stop"):
		native_camera.call("stop")
	if camera_feed != null:
		camera_feed.feed_is_active = false


func _init_pose() -> void:
	var mf = FileAccess.open("res://models/pose_landmarker_heavy.task", FileAccess.READ)
	if mf == null:
		status_label.text = "No model"
		return

	var buf = mf.get_buffer(mf.get_length())
	mf.close()

	var opts = MediaPipeTaskBaseOptions.new()
	opts.model_asset_buffer = buf
	opts.delegate = MediaPipeTaskBaseOptions.DELEGATE_CPU

	pose_landmarker = MediaPipePoseLandmarker.new()
	var ok = pose_landmarker.initialize(opts, MediaPipeVisionTask.RUNNING_MODE_IMAGE)
	if not ok:
		status_label.text = "Pose init failed"
		return

	pose_ready = true
	status_label.text = "Pose ready"


func _init_camera_source() -> void:
	var mobile_target = OS.has_feature("ios") or OS.has_feature("android")
	if mobile_target and not Engine.has_singleton("NativeCameraPlugin"):
		status_label.text = "NativeCameraPlugin singleton missing"
		if OS.has_feature("ios"):
			return

	if mobile_target and NativeCameraScript != null:
		native_camera = NativeCameraScript.new()
		add_child(native_camera)
		use_native_camera = true
		_connect_native_camera_signals()
		if native_camera.has_method("has_camera_permission") and bool(native_camera.call("has_camera_permission")):
			_start_native_camera()
		elif native_camera.has_method("request_camera_permission"):
			status_label.text = "Requesting camera permission..."
			native_camera.call("request_camera_permission")
		else:
			status_label.text = "NativeCamera: permission API missing"
		return

	if OS.has_feature("ios"):
		status_label.text = "NativeCamera plugin missing on iOS"
		return

	use_native_camera = false
	status_label.text = "NativeCamera missing, using CameraServer"
	preview_material.set_shader_parameter("channel_mode", preview_channel_mode)
	CameraServer.camera_feeds_updated.connect(_on_feeds, CONNECT_ONE_SHOT | CONNECT_DEFERRED)
	CameraServer.monitoring_feeds = true


func _connect_native_camera_signals() -> void:
	if native_camera.has_signal("camera_permission_granted"):
		native_camera.connect("camera_permission_granted", Callable(self, "_on_native_camera_permission_granted"))
	if native_camera.has_signal("camera_permission_denied"):
		native_camera.connect("camera_permission_denied", Callable(self, "_on_native_camera_permission_denied"))
	if native_camera.has_signal("frame_available"):
		native_camera.connect("frame_available", Callable(self, "_on_native_frame_available"))


func _on_native_camera_permission_granted() -> void:
	_start_native_camera()


func _on_native_camera_permission_denied() -> void:
	status_label.text = "Camera permission denied"


func _pick_camera(cameras: Array) -> Variant:
	if cameras.is_empty():
		return null
	for cam in cameras:
		if cam != null and cam.has_method("is_front_facing") and bool(cam.call("is_front_facing")):
			return cam
	return cameras[0]


func _pick_output_size(camera_info) -> Vector2i:
	var target = Vector2i(1280, 960)
	if camera_info == null or not camera_info.has_method("get_output_sizes"):
		return target
	var sizes = camera_info.call("get_output_sizes")
	if sizes is not Array or sizes.is_empty():
		return target

	var best = target
	var best_score := INF
	for size_obj in sizes:
		if size_obj == null or not size_obj.has_method("get_width") or not size_obj.has_method("get_height"):
			continue
		var w = int(size_obj.call("get_width"))
		var h = int(size_obj.call("get_height"))
		if w <= 0 or h <= 0:
			continue
		var score = absf(float(w - target.x)) + absf(float(h - target.y))
		if score < best_score:
			best_score = score
			best = Vector2i(w, h)
	return best


func _set_request_if_exists(request, method_name: String, value) -> void:
	if request != null and request.has_method(method_name):
		request.call(method_name, value)


func _start_native_camera() -> void:
	if native_camera == null or not native_camera.has_method("get_all_cameras"):
		status_label.text = "NativeCamera API missing"
		return

	var cameras = native_camera.call("get_all_cameras")
	if cameras is not Array or cameras.is_empty():
		status_label.text = "No native cameras found"
		return

	var selected_camera = _pick_camera(cameras)
	var request = null
	if native_camera.has_method("create_feed_request"):
		request = native_camera.call("create_feed_request")
	if request == null and ClassDB.class_exists("FeedRequest"):
		request = ClassDB.instantiate("FeedRequest")
	if request == null:
		status_label.text = "FeedRequest missing"
		return

	var selected_size = _pick_output_size(selected_camera)
	var rotation_angle = 0
	if OS.has_feature("ios"):
		rotation_angle = 270
	if selected_camera != null and selected_camera.has_method("get_camera_id"):
		_set_request_if_exists(request, "set_camera_id", String(selected_camera.call("get_camera_id")))
	_set_request_if_exists(request, "set_width", selected_size.x)
	_set_request_if_exists(request, "set_height", selected_size.y)
	_set_request_if_exists(request, "set_grayscale", false)
	_set_request_if_exists(request, "set_rotation", rotation_angle)

	if selected_size.x <= 0 or selected_size.y <= 0:
		status_label.text = "Invalid camera size selected"
		return

	if native_camera.has_method("start"):
		native_camera.call("start", request)
		status_label.text = "Native camera started (%dx%d)" % [selected_size.x, selected_size.y]
		_cam_width = selected_size.x
		_cam_height = selected_size.y
	else:
		status_label.text = "NativeCamera start missing"


func _on_native_frame_available(frame) -> void:
	if frame == null or not frame.has_method("get_image"):
		return
	var img = frame.call("get_image")
	if img == null:
		return
	if img.get_format() != Image.FORMAT_RGB8:
		img = img.duplicate()
		img.convert(Image.FORMAT_RGB8)
	latest_frame = img
	_cam_width = img.get_width()
	_cam_height = img.get_height()
	
	if cam_preview.texture == null or Vector2i(cam_preview.texture.get_size()) != Vector2i(_cam_width, _cam_height):
		preview_texture = ImageTexture.create_from_image(img)
		cam_preview.texture = preview_texture
	else:
		preview_texture.update(img)


func _on_feeds() -> void:
	if use_native_camera:
		return
	var feeds = CameraServer.feeds()
	if feeds.is_empty():
		status_label.text = "No camera"
		return

	camera_feed = feeds[0]
	var requested_separate := false
	if camera_feed.has_method("get_formats") and camera_feed.has_method("set_format"):
		var formats = camera_feed.get_formats()
		for i in range(formats.size()):
			if camera_feed.set_format(i, {"output": "separate"}):
				requested_separate = true
				break
	requested_separate_output = requested_separate

	camera_texture = CameraTexture.new()
	camera_texture.camera_feed_id = camera_feed.get_id()
	camera_texture.which_feed = CameraServer.FEED_RGBA_IMAGE

	y_texture = CameraTexture.new()
	y_texture.camera_feed_id = camera_feed.get_id()
	y_texture.which_feed = CameraServer.FEED_Y_IMAGE

	cbcr_texture = CameraTexture.new()
	cbcr_texture.camera_feed_id = camera_feed.get_id()
	cbcr_texture.which_feed = CameraServer.FEED_CBCR_IMAGE

	var ycbcr_shader := Shader.new()
	ycbcr_shader.code = "shader_type canvas_item;\nuniform sampler2D cbcr_tex;\nuniform bool swap_cbcr = false;\nvoid fragment() {\n\tfloat y = texture(TEXTURE, UV).r;\n\tvec2 raw = texture(cbcr_tex, UV).rg - vec2(0.5, 0.5);\n\tfloat cb = swap_cbcr ? raw.y : raw.x;\n\tfloat cr = swap_cbcr ? raw.x : raw.y;\n\tfloat r = y + 1.402 * cr;\n\tfloat g = y - 0.344136 * cb - 0.714136 * cr;\n\tfloat b = y + 1.772 * cb;\n\tCOLOR = vec4(clamp(vec3(r, g, b), vec3(0.0), vec3(1.0)), 1.0);\n}\n"
	ycbcr_preview_material = ShaderMaterial.new()
	ycbcr_preview_material.shader = ycbcr_shader
	ycbcr_preview_material.set_shader_parameter("cbcr_tex", cbcr_texture)
	ycbcr_preview_material.set_shader_parameter("swap_cbcr", swap_cbcr)

	use_ycbcr_sep_preview = requested_separate_output
	if _has_valid_ycbcr_images():
		cam_preview.texture = y_texture
		cam_preview.material = ycbcr_preview_material
	else:
		cam_preview.texture = preview_texture
		cam_preview.material = preview_material
	camera_feed.feed_is_active = true
	camera_source_info = "CameraServer type %d sep_req=%s" % [camera_feed.get_datatype(), str(requested_separate_output)]
	status_label.text = camera_source_info


func _process(delta: float) -> void:
	if not pose_ready:
		return

	var img = _get_current_frame()
	if img == null:
		return

	var vp = get_viewport().get_visible_rect()
	cam_preview.size = vp.size
	cam_preview.position = Vector2.ZERO
	drawer.size = vp.size

	if _has_valid_ycbcr_images():
		if cam_preview.texture != y_texture:
			cam_preview.texture = y_texture
			cam_preview.material = ycbcr_preview_material
	else:
		if cam_preview.texture != preview_texture:
			cam_preview.texture = preview_texture
			cam_preview.material = preview_material

	if cam_preview.texture == preview_texture:
		if Vector2i(preview_texture.get_size()) != Vector2i(_cam_width, _cam_height):
			preview_texture.set_image(img)
		else:
			preview_texture.update(img)

	_detect_accum += delta
	var detect_interval = 1.0 / maxf(1.0, detection_fps)
	if _detect_accum < detect_interval:
		return
	_detect_accum = 0.0

	var mp_img = MediaPipeImage.new()
	mp_img.set_image(img)

	var result = pose_landmarker.detect(mp_img)
	last_result = result

	if result.pose_landmarks == null or result.pose_landmarks.is_empty():
		status_label.text = "%s | Searching..." % camera_source_info
	else:
		status_label.text = "%s | Pose found" % camera_source_info
		_draw_skeleton(result.pose_landmarks)


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_C:
		preview_channel_mode = (preview_channel_mode + 1) % 6
		if preview_material != null:
			preview_material.set_shader_parameter("channel_mode", preview_channel_mode)
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_V:
		swap_cbcr = not swap_cbcr
		if ycbcr_preview_material != null:
			ycbcr_preview_material.set_shader_parameter("swap_cbcr", swap_cbcr)


func _get_current_frame() -> Image:
	if use_native_camera:
		if latest_frame == null:
			return null
		return latest_frame

	if camera_texture == null:
		return null
	var raw_img = camera_texture.get_image()
	if raw_img == null:
		return null
	if raw_img.get_format() != Image.FORMAT_RGB8:
		raw_img = raw_img.duplicate()
		raw_img.convert(Image.FORMAT_RGB8)
	_cam_width = raw_img.get_width()
	_cam_height = raw_img.get_height()
	return raw_img


func _has_valid_ycbcr_images() -> bool:
	if y_texture == null or cbcr_texture == null:
		return false
	var y_img = y_texture.get_image()
	var cbcr_img = cbcr_texture.get_image()
	if y_img == null or cbcr_img == null:
		return false
	return y_img.get_width() > 4 and y_img.get_height() > 4 and cbcr_img.get_width() > 1 and cbcr_img.get_height() > 1


func _draw_skeleton(landmarks_obj) -> void:
	_cached_landmarks.clear()
	_cached_visibility.clear()
	var group = landmarks_obj[0]
	var lm_array = group.landmarks
	for i in range(lm_array.size()):
		var lm = lm_array[i]
		_cached_landmarks.append(Vector2(lm.x, lm.y))
		_cached_visibility.append(lm.visibility)

	var preview_rect = _get_preview_rect(cam_preview.size, Vector2(_cam_width, _cam_height))
	drawer.update_landmarks(_cached_landmarks, preview_rect, _cached_visibility)
