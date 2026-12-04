// Resolve the selected graphic against the latest state on every display.
window.christmasOnAir = function (christmas) {
  var selection = christmas.onair;
  if (!selection) return null;
  var results = christmas.results || [];
  if (selection.kind === "table") {
    var activity = selection.activity || "all";
    var rows = results.filter(function (r) { return activity === "all" || r.activity === activity; });
    var lastPage = Math.max(0, Math.ceil(rows.length / 10) - 1);
    return {kind:"table", activity:activity, page:Math.max(0, Math.min(selection.page || 0, lastPage)),
      data:rows, cue:selection.cue};
  }
  var list = selection.kind === "winner" ? results : (christmas.items || []);
  var id = (selection.data || {}).id;
  var data = list.find(function (item) { return item.id === id; });
  if (data && selection.kind === "winner") {
    var prize = data.prize || {};
    if (!prize.image && data.prizeId) {
      var activityPrizes = ((christmas.activities || {})[data.activity] || {}).prizes || [];
      var currentPrize = activityPrizes.find(function (item) { return item.id === data.prizeId; });
      if (currentPrize) {
        var mergedPrize = {}, mergedData = {};
        Object.keys(prize).forEach(function (key) { mergedPrize[key] = prize[key]; });
        Object.keys(currentPrize).forEach(function (key) { mergedPrize[key] = currentPrize[key]; });
        Object.keys(data).forEach(function (key) { mergedData[key] = data[key]; });
        mergedData.prize = mergedPrize;
        data = mergedData;
      }
    }
  }
  return data ? {kind:selection.kind, data:data, cue:selection.cue} : null;
};
