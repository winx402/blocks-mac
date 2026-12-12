function reviewCopy(context) {
  "use strict";
  switch (context && context.uiLanguage) {
    case "zh-Hans":
      return { title: "单词卡", favorite: "翻译收藏", missingTranslation: "没有译文", added: "已添加卡片", reviewed: "已标记为复习完成", empty: "没有待复习卡片", reminder: "该复习单词卡了。" };
    case "ja":
      return { title: "単語カード", favorite: "お気に入りの翻訳", missingTranslation: "翻訳文なし", added: "カードを追加しました", reviewed: "復習済みにしました", empty: "復習するカードはありません", reminder: "単語カードを復習する時間です。" };
    default:
      return { title: "Word Cards", favorite: "Translation favorite", missingTranslation: "No translation", added: "Card added", reviewed: "Marked as reviewed", empty: "No cards to review", reminder: "Time to review your word cards." };
  }
}
function captureFavorite(event, context) {
  "use strict";
  if ((event.payload || {}).is_favorite === false) return { disposition: "allow" };
  var payload = event.payload || {};
  var translations = Array.isArray(payload.translations) ? payload.translations : [];
  var first = translations[0] || {};
  var item = {
    title: String(payload.source_text || "Translation favorite"),
    detail: String(first.translated_text || "Ready for review"),
    source_language: payload.source_language || null,
    target_language: payload.target_language || null,
    favorite_id: payload.favorite_id || null
  };
  blocks.storage.queue.enqueue("reviews", "cards", item);
  var copy = reviewCopy(context);
  var displayItem = Object.assign({}, item, {
    title: payload.source_text ? item.title : copy.favorite,
    detail: first.translated_text ? item.detail : copy.missingTranslation
  });
  return { disposition: "allow", ui_state_patches: [{ component_id: "queue", property: "items", operation: "append", value: displayItem }, { component_id: "queue-status", property: "value", operation: "replace", value: copy.added }] };
}
function markReviewed(event, context) {
  "use strict";
  var item = blocks.storage.queue.dequeue("reviews", "cards");
  var copy = reviewCopy(context);
  return { output: { reviewed: item }, ui_state_patches: [{ component_id: "queue-status", property: "value", operation: "replace", value: item ? copy.reviewed : copy.empty }] };
}
function dailyReview(event, context) {
  "use strict";
  var hour = Number(((context && context.configuration) || {}).review_hour);
  if (Number.isFinite(hour) && new Date().getHours() !== Math.max(0, Math.min(23, Math.round(hour)))) return {};
  var copy = reviewCopy(context);
  return { actions: [{ action_id: "system.notification", input: { level: "info", title: copy.title, detail: copy.reminder, deduplication_key: "word-cards-daily" } }] };
}
