// 验证码输入框就地过滤（只留数字并保持光标）：不能靠 bind:value（过滤后值不变时框架不重写 DOM，
// 非法字符会残留）或 maxlength（浏览器会先按长度截断混合文本导致有效数字丢失）。

/** 只留数字，最多 `max` 位。 */
export function digitsOnly(raw, max) {
  return String(raw ?? "").replace(/[^0-9]/g, "").slice(0, max);
}

function rewrite(el, raw, caret, max) {
  const next = digitsOnly(raw, max);
  const pos = Math.min(digitsOnly(raw.slice(0, caret), max).length, next.length);
  el.value = next;
  el.setSelectionRange(pos, pos);
  return next;
}

/** input 事件：就地过滤，返回过滤后的值。 */
export function onDigitsInput(el, max = 6) {
  return rewrite(el, el.value, el.selectionStart ?? el.value.length, max);
}

/** paste 事件：只把剪贴板里的数字插到选区处，返回过滤后的值。调用方先 preventDefault。 */
export function onDigitsPaste(el, text, max = 6) {
  const start = el.selectionStart ?? el.value.length;
  const end = el.selectionEnd ?? start;
  const ins = digitsOnly(text, max);
  const raw = el.value.slice(0, start) + ins + el.value.slice(end);
  return rewrite(el, raw, start + ins.length, max);
}
