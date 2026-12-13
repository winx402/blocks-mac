function performAction() {
  "use strict";
  // The host refreshes its own volume inventory after a manual action.
  return { output: { requestedRefresh: true } };
}
