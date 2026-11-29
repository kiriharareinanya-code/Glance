#ifndef RUNNER_DESKTOP_ICONS_H_
#define RUNNER_DESKTOP_ICONS_H_

#include <vector>

struct DesktopIconRect {
  int x = 0;
  int y = 0;
  int w = 0;
  int h = 0;
};

struct DesktopLayoutInfo {
  int grid_w = 0;
  int grid_h = 0;
  int origin_x = 0;
  int origin_y = 0;
  std::vector<DesktopIconRect> icons;
};

// 查询 Windows 桌面图标矩形列表及桌面图标网格尺寸/原点（虚拟屏物理像素）。
DesktopLayoutInfo QueryDesktopLayout();

#endif  // RUNNER_DESKTOP_ICONS_H_
