"""Standalone companion runtime. Workers must dispatch before importing SciPy."""

if __name__ == "__main__":
    from multiprocessing import freeze_support
    freeze_support()
    import sys
    from hdr_calibration.desktop import run

    if sys.argv[1:2] == ["--offline-rebuild"]:
        from hdr_calibration.__main__ import main
        main(["rebuild", *sys.argv[2:]])
    else:
        sys.exit(run())
