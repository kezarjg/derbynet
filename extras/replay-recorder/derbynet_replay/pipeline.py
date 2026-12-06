"""Builds the long-lived ffmpeg command line that fills the segment buffer."""

SEGMENT_TAIL = ["-f", "segment", "-segment_time", "1", "-segment_format", "mpegts",
                "-reset_timestamps", "1", "-strftime", "0"]
X264_PARAMS = "b-pyramid=none:b-adapt=0:scenecut=0"


def ffmpeg_args(settings: dict, seg_dir, duration=None) -> list:
    """Arguments (without the leading 'ffmpeg') for the capture+encode process.

    duration, if given, stops after that many seconds of a "test" source
    (otherwise the test source is paced in real time with -re)."""
    src = settings["source"]
    kind = src.get("kind", "usb")
    enc = settings.get("encoder", "vaapi")
    w, h, fps = int(settings["width"]), int(settings["height"]), int(settings["fps"])
    a = ["-hide_banner", "-loglevel", "warning"]

    if kind == "rtsp":
        a += ["-rtsp_transport", "tcp", "-i", src["url"], "-an", "-c:v", "copy"]
    else:
        if kind == "test":
            if duration is None:
                a += ["-re"]
            a += ["-f", "lavfi", "-i", "testsrc2=size=%dx%d:rate=%d" % (w, h, fps)]
            if duration is not None:
                a += ["-t", str(duration)]
        else:
            if enc == "vaapi":
                a += ["-hwaccel", "vaapi", "-hwaccel_output_format", "vaapi"]
            a += ["-f", "v4l2", "-input_format", "mjpeg", "-video_size", "%dx%d" % (w, h),
                  "-framerate", str(fps), "-i", src["device"]]
        if enc == "vaapi":
            if kind == "test":  # no hardware frames from lavfi
                a += ["-vaapi_device", "/dev/dri/renderD128",
                      "-vf", "format=nv12,hwupload"]
            else:
                a += ["-vf", "scale_vaapi=format=nv12"]
            a += ["-c:v", "h264_vaapi", "-profile:v", "main", "-b:v", "12M",
                  "-g", "30", "-bf", "1"]
        else:
            a += ["-c:v", "libx264", "-preset", "ultrafast", "-bf", "1",
                  "-x264-params", X264_PARAMS, "-g", "30", "-pix_fmt", "yuv420p"]
        a += ["-an"]
    return a + SEGMENT_TAIL + ["%s/seg%%06d.ts" % str(seg_dir).rstrip("/")]
