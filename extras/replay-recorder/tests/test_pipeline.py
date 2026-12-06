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
                      "-reset_timestamps 1 -strftime 0 /shm/segments/seg%06d.ts")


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
