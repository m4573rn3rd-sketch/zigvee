#pragma once
// Only headers and constants Swift cannot import by itself. The AI engine is loaded when it is needed, not linked.
#include <linux/videodev2.h>
#include <onnxruntime/onnxruntime_c_api.h>

static const unsigned long zv_VIDIOC_QUERYCAP = VIDIOC_QUERYCAP;
static const unsigned long zv_VIDIOC_ENUM_FMT = VIDIOC_ENUM_FMT;
static const unsigned long zv_VIDIOC_S_FMT = VIDIOC_S_FMT;
static const unsigned long zv_VIDIOC_S_PARM = VIDIOC_S_PARM;
static const unsigned long zv_VIDIOC_REQBUFS = VIDIOC_REQBUFS;
static const unsigned long zv_VIDIOC_QUERYBUF = VIDIOC_QUERYBUF;
static const unsigned long zv_VIDIOC_QBUF = VIDIOC_QBUF;
static const unsigned long zv_VIDIOC_DQBUF = VIDIOC_DQBUF;
static const unsigned long zv_VIDIOC_STREAMON = VIDIOC_STREAMON;
static const unsigned long zv_VIDIOC_STREAMOFF = VIDIOC_STREAMOFF;
static const unsigned int zv_MJPEG = V4L2_PIX_FMT_MJPEG;
static const unsigned int zv_YUYV = V4L2_PIX_FMT_YUYV;
