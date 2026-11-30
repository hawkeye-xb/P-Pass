// 打开照片库由壳直接解析路径并揭示（不依赖后台服务），失败统一归一为 keyed 错误不泄露路径。
export async function openLibraryDir({ reveal }) {
  try {
    await reveal();
  } catch (e) {
    throw keyedOrUnknown(e);
  }
}

const UNKNOWN = () => ({ key: "ui.library_dir_unknown", params: {} });

function keyedOrUnknown(e) {
  if (e && typeof e === "object" && typeof e.key === "string") return e;
  if (typeof e === "string" && e.startsWith("{")) {
    try {
      const o = JSON.parse(e);
      if (o && typeof o.key === "string") return o;
    } catch (_) {}
  }
  return UNKNOWN();
}
