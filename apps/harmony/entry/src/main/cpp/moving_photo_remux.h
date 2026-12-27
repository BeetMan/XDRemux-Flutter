#pragma once

#include <string>

struct MovingPhotoVideoProbe {
    int durationMs = 0;
    int width = 0;
    int height = 0;
    bool hasAudio = false;
    bool remuxed = false;
    std::string mime;
    std::string warning;
};

MovingPhotoVideoProbe prepare_moving_photo_video(const std::string &input, const std::string &output);
