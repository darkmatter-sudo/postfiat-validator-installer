#!/bin/sh
# /usr/local/bin/pft-fswatch: run the installed collector isolated from the caller's PYTHONPATH and working directory.
exec /usr/bin/python3 -I /usr/local/lib/pft-fswatch/fswatch.py "$@"
