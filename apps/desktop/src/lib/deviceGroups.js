// 设备页主列表分组：仅明确为 "removed" 时不渲染，其余未知/缺失值 fail-open 留在「已断开」组以确保仍可移除。

export const DEVICE_GROUPS = [
  { key: "paired", title: "ui.devices_group_paired" },
  { key: "disconnected", title: "ui.disconnected" },
];

/** 一行该进哪一组；"removed" 表示不渲染。 */
export function deviceGroupKey(d) {
  if (d?.removal === "none") return "paired";
  if (d?.removal === "removed") return "removed";
  return "disconnected";
}

/** 按 deviceGroupKey 分组，组内按 byActivity 倒序，空组不返回。 */
export function deviceGroups(devices, byActivity) {
  const groups = DEVICE_GROUPS.map((g) => ({ ...g, items: [] }));
  for (const d of devices ?? []) {
    const key = deviceGroupKey(d);
    if (key === "removed") continue;
    groups.find((g) => g.key === key).items.push(d);
  }
  for (const g of groups) g.items.sort(byActivity);
  return groups.filter((g) => g.items.length > 0);
}
