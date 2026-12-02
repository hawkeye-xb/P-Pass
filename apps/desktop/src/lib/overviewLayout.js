export const OVERVIEW_WIDE_MIN_WIDTH = 760;
export const OVERVIEW_CONTENT_PAD_X = 76;
export const OVERVIEW_CONTENT_PAD_Y = 82;

const OVERVIEW_GRID_GAP = 22;
const BACKUP_CARD_BASE_CHROME_H = 74;
const BACKUP_CARD_CHROME_H = 104;
const BACKUP_ROW_H = 68;
const ACTIVITY_CARD_CHROME_H = 36;
const ACTIVITY_ROW_H = 40;
const FALLBACK_HEADER_OVERHEAD = 232;
const FALLBACK_ACTIVITY_SAFETY = 36;

/**
 * 计算总览页「备份状态」与「最近活动」的动态条目上限。
 * 当传入实测 gridAvailHeight（来自真实布局下 grid 到容器底边距的剩余高度）时，
 * 直接按剩余可用高度与单行预算扣除卡片壳体，确保总览容器不出现纵向滚动条；
 * 否则回退到按 contentHeight 扣除页头与安全余量的估算口径。
 * 宽栏下若传入左栏已展示设备数 deviceCount，右栏活动上限同步按左栏估算高度收紧，
 * 确保右栏视觉体量不超过左栏主卡。
 */
export function overviewRowLimits({
  contentWidth = 0,
  contentHeight = 0,
  gridAvailHeight = null,
  deviceCount = null,
  hasMoreDevices = false,
} = {}) {
  const wide = contentWidth >= OVERVIEW_WIDE_MIN_WIDTH;
  const maxAudit = wide ? 6 : 4;

  let backupListAvail = 0;
  let activityListAvail = 0;

  if (gridAvailHeight !== null && Number.isFinite(gridAvailHeight)) {
    const slotAvail = wide
      ? Math.max(0, gridAvailHeight)
      : Math.max(0, gridAvailHeight - OVERVIEW_GRID_GAP) / 2;
    backupListAvail = Math.max(0, slotAvail - BACKUP_CARD_CHROME_H);
    activityListAvail = Math.max(0, slotAvail - ACTIVITY_CARD_CHROME_H);
  } else if (wide) {
    backupListAvail = Math.max(
      0,
      contentHeight - FALLBACK_HEADER_OVERHEAD - BACKUP_CARD_CHROME_H,
    );
    activityListAvail = Math.max(
      0,
      contentHeight - FALLBACK_HEADER_OVERHEAD - ACTIVITY_CARD_CHROME_H - FALLBACK_ACTIVITY_SAFETY,
    );
  } else {
    const slotAvail =
      Math.max(0, contentHeight - FALLBACK_HEADER_OVERHEAD - OVERVIEW_GRID_GAP) / 2;
    backupListAvail = Math.max(0, slotAvail - BACKUP_CARD_CHROME_H);
    activityListAvail = Math.max(0, slotAvail - ACTIVITY_CARD_CHROME_H);
  }

  let auditCap = maxAudit;
  if (wide && deviceCount !== null && Number.isFinite(deviceCount)) {
    const chrome = hasMoreDevices ? BACKUP_CARD_CHROME_H : BACKUP_CARD_BASE_CHROME_H;
    const estBackupH = chrome + Math.max(0, deviceCount) * BACKUP_ROW_H;
    const byBackup = Math.floor(Math.max(0, estBackupH - ACTIVITY_CARD_CHROME_H) / ACTIVITY_ROW_H);
    auditCap = Math.min(auditCap, Math.max(1, byBackup));
  }

  return {
    wide,
    deviceLimit: Math.max(1, Math.floor(backupListAvail / BACKUP_ROW_H)),
    auditLimit: Math.max(1, Math.min(auditCap, Math.floor(activityListAvail / ACTIVITY_ROW_H))),
  };
}
