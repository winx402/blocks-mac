function recognitionStatus(context, key) {
  "use strict";
  var labels;
  switch (context && context.uiLanguage) {
    case "zh-Hans":
      labels = { missingImage: "无法读取截图", queued: "等待识别", empty: "未识别到文字", complete: "识别完成", failed: "无法识别截图文字" };
      break;
    case "ja":
      labels = { missingImage: "スクリーンショットを読み取れませんでした", queued: "認識待ち", empty: "テキストは見つかりませんでした", complete: "認識完了", failed: "スクリーンショット内のテキストを認識できませんでした" };
      break;
    default:
      labels = { missingImage: "Screenshot unavailable", queued: "Waiting to recognize text", empty: "No text found", complete: "Text recognized", failed: "Couldn’t recognize text" };
  }
  return { component_id: "ocr-status", property: "value", operation: "replace", value: labels[key] };
}
function afterScreenshot(event, context) {
  "use strict";
  var resource = event.resources && event.resources[0];
  if (!resource) return { disposition: "allow", ui_state_patches: [recognitionStatus(context, "missingImage")] };
  return { disposition: "allow", actions: [{ action_id: "screenshot.ocr", input: { resource_id: resource.id }, idempotency_key: event.event_id + ":ocr" }], ui_state_patches: [recognitionStatus(context, "queued")] };
}
function handleOCRCompletion(event, context) {
  "use strict";
  var payload = event.payload || {};
  if (payload.action_id !== "screenshot.ocr") return { disposition: "allow" };
  var output = payload.output || {};
  var text = String(output.text || "");
  if (!text) return { disposition: "allow", ui_state_patches: [recognitionStatus(context, "empty")] };
  blocks.storage.put("ocr", "latest", text, null);
  return { disposition: "allow", ui_state_patches: [recognitionStatus(context, "complete"), { component_id: "ocr-preview", property: "value", operation: "replace", value: text }] };
}
function handleOCRFailure(event, context) {
  "use strict";
  var payload = event.payload || {};
  if (payload.action_id !== "screenshot.ocr") return { disposition: "allow" };
  return { disposition: "allow", ui_state_patches: [recognitionStatus(context, "failed")] };
}
function copyLatestOCR() {
  "use strict";
  var stored = blocks.storage.get("ocr", "latest");
  var text = stored && stored.value;
  if (!text) return { output: { copied: false } };
  return { output: { copied: true }, actions: [{ action_id: "clipboard.copy_text", input: { text: text } }] };
}
