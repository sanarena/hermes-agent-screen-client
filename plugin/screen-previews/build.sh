#!/bin/sh
set -eu
cd "$(dirname "$0")"
cc -std=c11 -O2 -Wall -Wextra thumbnail.c -o thumbnail.new $(pkg-config --cflags --libs xrender x11 gdk-pixbuf-2.0)
mv thumbnail.new thumbnail
