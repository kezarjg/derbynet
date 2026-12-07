"""Builds the long-lived ffmpeg command line that fills the segment buffer."""

SEGMENT_TAIL = ["-f", "segment", "-segment_time", "1", "-segment_format", "mpegts",
                "-reset_timestamps", "1", "-strftime", "0"]
X264_PARAMS = "b-pyramid=none:b-adapt=0:scenecut=0"
LIST_NAME = "segments.csv"   # also in buffer.py
LIST_EXTRA = 10              # list entries kept beyond buffer_seconds


def segment_list_args(seg_dir, buffer_seconds) -> list:
    """The segment muxer's list of closed segments, name,start,end in video
    seconds (continuous across segments even with -reset_timestamps).  With
    a list size, ffmpeg rewrites it whole at each segment end (via a temp
    file and rename), keeping the last entries only."""
    return ["-segment_list", "%s/%s" % (str(seg_dir).rstrip("/"), LIST_NAME),
            "-segment_list_type", "csv",
            "-segment_list_size", str(int(buffer_seconds) + LIST_EXTRA)]


def preview_args(settings: dict, shm_dir) -> list:
    """A second ffmpeg output: the latest frame as <shm_dir>/preview.jpg, for the
    camera setup page.  USB cameras already deliver JPEG packets, so they are
    stream-copied (no CPU, no frame dropping, hence no -r).  The test source
    and RTSP have no JPEG packets: decode and encode 5 fps instead.  Written
    atomically, so the page never reads half a JPEG."""
    out = "%s/preview.jpg" % str(shm_dir).rstrip("/")
    tail = ["-f", "image2", "-update", "1", "-atomic_writing", "1", out]
    if settings["source"].get("kind", "usb") == "usb":
        return ["-map", "0:v", "-c:v", "copy"] + tail
    return ["-map", "0:v", "-r", "5", "-c:v", "mjpeg", "-q:v", "5"] + tail


def ffmpeg_args(settings: dict, seg_dir, duration=None, preview_dir=None) -> list:
    """Arguments (without the leading 'ffmpeg') for the capture+encode process.

    duration, if given, stops after that many seconds of a "test" source
    (otherwise the test source is paced in real time with -re).  preview_dir,
    if given, adds the preview output (right after the input, before the
    segment output's own options)."""
    src = settings["source"]
    kind = src.get("kind", "usb")
    enc = settings.get("encoder", "vaapi")
    w, h, fps = int(settings["width"]), int(settings["height"]), int(settings["fps"])
    a = ["-hide_banner", "-loglevel", "warning"]
    preview = preview_args(settings, preview_dir) if preview_dir else []

    if kind == "rtsp":
        a += ["-rtsp_transport", "tcp", "-i", src["url"]]
        a += preview + ["-an", "-c:v", "copy"]
    else:
        if kind == "test":
            if duration is None:
                a += ["-re"]
            a += ["-f", "lavfi", "-i", "testsrc2=size=%dx%d:rate=%d" % (w, h, fps)]
            a += preview
            if duration is not None:
                a += ["-t", str(duration)]
        else:
            if enc == "vaapi":
                a += ["-hwaccel", "vaapi", "-hwaccel_output_format", "vaapi"]
            a += ["-f", "v4l2", "-input_format", "mjpeg", "-video_size", "%dx%d" % (w, h),
                  "-framerate", str(fps), "-i", src["device"]]
            a += preview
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
    return (a + SEGMENT_TAIL
            + segment_list_args(seg_dir, settings.get("buffer_seconds", 30))
            + ["%s/seg%%06d.ts" % str(seg_dir).rstrip("/")])
