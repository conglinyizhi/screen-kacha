// 检查 Linux DRM 输出状态，供 screen-kacha-portal 在熄屏/无显示器时延后建会话，
// 避免 xdg-desktop-portal 在没有物理输出时弹出无屏幕可选的空白授权框。
#include <dirent.h>
#include <moonbit.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

MOONBIT_FFI_EXPORT
int32_t moonbit_portal_has_active_output(void) {
  DIR *d = opendir("/sys/class/drm");
  if (!d) {
    // 读不到 sysfs（如容器或特殊驱动）时不拦截，放行建会话
    return 1;
  }
  int seen_connector = 0;
  int active = 0;
  struct dirent *ent;
  while ((ent = readdir(d)) != NULL) {
    if (ent->d_name[0] == '.') continue;
    // 只看具体输出口（如 card1-HDMI-A-2、card0-DP-1），跳过 card1 自身与 renderD*
    if (strncmp(ent->d_name, "card", 4) != 0) continue;
    if (strchr(ent->d_name, '-') == NULL) continue;

    char path[512];
    char buf[64];
    snprintf(path, sizeof(path), "/sys/class/drm/%s/enabled", ent->d_name);
    FILE *f = fopen(path, "r");
    if (!f) continue;
    seen_connector = 1;
    if (fgets(buf, sizeof(buf), f) != NULL && strncmp(buf, "enabled", 7) == 0) {
      fclose(f);
      // 有 enabled 输出时再检查 dpms；若 dpms 文件不存在则视为激活
      snprintf(path, sizeof(path), "/sys/class/drm/%s/dpms", ent->d_name);
      FILE *df = fopen(path, "r");
      if (!df) {
        active = 1;
        break;
      }
      if (fgets(buf, sizeof(buf), df) != NULL && strncmp(buf, "On", 2) == 0) {
        fclose(df);
        active = 1;
        break;
      }
      fclose(df);
      continue;
    }
    fclose(f);
  }
  closedir(d);
  // 若目录里压根没有带 enabled 属性的 connector（虚拟环境），也不拦截
  if (!seen_connector) return 1;
  return active ? 1 : 0;
}

MOONBIT_FFI_EXPORT
void moonbit_portal_sleep_ms(int32_t ms) {
  if (ms > 0) usleep((useconds_t)ms * 1000u);
}
