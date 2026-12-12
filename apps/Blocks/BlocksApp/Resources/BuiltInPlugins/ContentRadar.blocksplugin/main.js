function radarText(context, key) {
  "use strict";
  var labels;
  switch (context && context.uiLanguage) {
    case "zh-Hans":
      labels = { jwt: "JWT 格式（签名未经验证）", hash: "哈希值", color: "颜色", empty: "尚未识别到格式" };
      break;
    case "ja":
      labels = { jwt: "JWT 形式（署名は未検証）", hash: "ハッシュ値", color: "色", empty: "識別結果はまだありません" };
      break;
    default:
      labels = { jwt: "JWT format (signature not verified)", hash: "Hash", color: "Color", empty: "No formats detected" };
  }
  return labels[key] || key;
}
function inspectCapture(event, context) {
  "use strict";
  var text = String((event.payload || {}).text || (event.payload || {}).summary || "").trim();
  var config = (context && context.configuration) || {};
  var type = null;
  if (/^[0-9a-f]{8}-[0-9a-f-]{27}$/i.test(text)) type = "UUID";
  else if (/^eyJ[\w-]+\.[\w-]+\.[\w-]+$/.test(text)) type = "jwt";
  else if (/^[0-9a-f]{32,128}$/i.test(text)) type = "hash";
  else if (/^(#(?:[0-9a-f]{3,8})|rgba?\(|hsla?\()/i.test(text)) type = "color";
  else if (config.detect_base64 !== false && text.length >= 8 && text.length % 4 === 0 && /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(text)) {
    type = "Base64";
  }
  else { try { JSON.parse(text); type = "JSON"; } catch (_) {} }
  if (!type) return { disposition: "allow" };
  var title = radarText(context, type);
  return { disposition: "allow", ui_state_patches: [{ component_id: "status", property: "value", operation: "replace", value: title }, { component_id: "history", property: "items", operation: "append", value: { title: title } }] };
}
function clearFindings(event, context) {
  "use strict";
  return { ui_state_patches: [{ component_id: "history", property: "items", operation: "replace", value: [] }, { component_id: "status", property: "value", operation: "replace", value: radarText(context, "empty") }] };
}
