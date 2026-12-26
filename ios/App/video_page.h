#pragma once
// Caller owns the returned string (free). NULL if no static video source exists.
char *smooth_video_source(const char *html, int length);
