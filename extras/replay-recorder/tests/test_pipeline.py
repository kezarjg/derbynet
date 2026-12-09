from derbynet_replay import camera, config, pipeline

DEV = "/dev/v4l/by-id/usb-Global_Shutter_Camera_Global_Shutter_Camera_2605160001-video-index0"


def settings(**kw):
    s = camera.default_settings()
    s["source"]["device"] = DEV
    s.update(kw)
    return s


def joined(args):
    return " ".join(args)


def test_vaapi_default_args():
    a = pipeline.ffmpeg_args(settings(), "/shm/segments")
    j = joined(a)
    for want in ("scale_vaapi=format=nv12", "h264_vaapi", "-g 30", "-bf 1",
                 "-framerate 120", DEV, "-hwaccel vaapi",
                 "-hwaccel_output_format vaapi", "-input_format mjpeg",
                 "-video_size 1280x720", "-profile:v main", "-b:v 12M"):
        assert want in j, want
    assert j.endswith("-f segment -segment_time 1 -segment_format mpegts "
                      "-reset_timestamps 1 -strftime 0 "
                      "-segment_list /shm/segments/segments.csv -segment_list_type csv "
                      "-segment_list_size 40 /shm/segments/seg%06d.ts")


def test_software_args():
    a = pipeline.ffmpeg_args(settings(encoder="software"), "/s")
    j = joined(a)
    assert "libx264 -preset ultrafast" in j
    assert "-bf 1" in j and "-g 30" in j
    assert "-x264-params b-pyramid=none:b-adapt=0:scenecut=0" in j
    assert "-pix_fmt yuv420p" in j
    assert "vaapi" not in j


def test_test_source():
    s = settings(encoder="software")
    s["source"] = {"kind": "test"}
    j = joined(pipeline.ffmpeg_args(s, "/s"))
    assert "lavfi" in j and "testsrc2=size=1280x720:rate=120" in j
    assert "v4l2" not in j


def test_recording_keeps_the_cameras_own_frame_times():
    """A constant-rate output pads with duplicates: at 120 fps it kept only
    ~33 real camera frames a second on the venue PC.  Passthrough keeps every
    real frame (~108-110 fps) with its own timestamp."""
    for enc in ("vaapi", "software"):
        for source in ({"kind": "usb", "device": DEV}, {"kind": "test"}):
            s = settings(encoder=enc)
            s["source"] = source
            j = joined(pipeline.ffmpeg_args(s, "/s"))
            assert "-fps_mode:v passthrough -f segment" in j, (enc, source)


def test_config_load(tmp_path):
    p = tmp_path / "c.conf"
    p.write_text("[replay]\nserver_url = http://x/derbynet\ntimer_password = pw\n")
    c = config.load(str(p))
    assert c.server_url == "http://x/derbynet"
    assert c.timer_user == "Timer" and c.timer_password == "pw"
    assert c.state_dir == "/var/lib/derbynet-replay"
    assert c.shm_dir == "/dev/shm/derbynet-replay"
    assert c.website_dir == "/var/www/html/derbynet"


def test_config_missing_file_gives_defaults(tmp_path):
    c = config.load(str(tmp_path / "nope.conf"))
    assert c.timer_user == "Timer"


def test_preview_args_usb_stream_copies_every_nth_frame_atomically():
    a = pipeline.preview_args(settings(), "/shm")
    assert a == ["-map", "0:v", "-c:v", "copy", "-bsf:v", "noise=drop=mod(n\\,24)",
                 "-f", "image2", "-update", "1", "-atomic_writing", "1", "/shm/preview.jpg"]
    assert "-r" not in a
    # about 5 a second, whatever the mode; at least every frame
    for fps, n in ((60, 12), (30, 6), (25, 5), (5, 1), (3, 1)):
        s = settings()
        s["fps"] = fps
        assert pipeline.preview_args(s, "/shm")[5] == "noise=drop=mod(n\\,%d)" % n


def test_preview_args_test_and_rtsp_decode_at_5_fps():
    want = ["-map", "0:v", "-r", "5", "-c:v", "mjpeg", "-q:v", "5", "-f", "image2",
            "-update", "1", "-atomic_writing", "1", "/shm/preview.jpg"]
    s = settings()
    s["source"] = {"kind": "test"}
    assert pipeline.preview_args(s, "/shm/") == want
    s["source"] = {"kind": "rtsp", "url": "rtsp://x/y"}
    assert pipeline.preview_args(s, "/shm") == want


def test_ffmpeg_args_put_the_recording_first_and_the_preview_last():
    """-progress describes the first output, so it must be the recording."""
    for source in ({"kind": "usb", "device": DEV}, {"kind": "test"},
                   {"kind": "rtsp", "url": "rtsp://cam/s"}):
        s = settings()
        s["source"] = source
        base = pipeline.ffmpeg_args(s, "/s")
        a = pipeline.ffmpeg_args(s, "/s", preview_dir="/shm")
        assert base[-1] == "/s/seg%06d.ts"
        assert a[:len(base)] == base                  # the recording, unchanged, first
        assert a[len(base):] == pipeline.preview_args(s, "/shm")
        assert a[-1] == "/shm/preview.jpg"
        assert pipeline.ffmpeg_args(s, "/s", preview_dir=None) == base
